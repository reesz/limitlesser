"""Debug web UI tests."""

import asyncio
import io
import shutil
import threading
import time

from starlette.testclient import TestClient

from conftest import local
from fakes import write_test_wav


def wav_bytes() -> bytes:
    import tempfile
    from pathlib import Path

    with tempfile.TemporaryDirectory() as d:
        p = Path(d) / "x.wav"
        write_test_wav(p)
        return p.read_bytes()


def ingest_done(client: TestClient) -> str:
    r = client.post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"simulate_live": "true", "live_engine": "mac_batch"},
    )
    rec_id = r.json()["recording_id"]
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        rec = client.get(f"/v1/recordings/{rec_id}").json()
        if rec["stages"] and all(s["state"] == "done" for s in rec["stages"]):
            return rec_id
        time.sleep(0.1)
    raise TimeoutError


def test_dashboard_renders(client: TestClient) -> None:
    dbg = local(client)
    r = dbg.get("/debug")
    assert r.status_code == 200
    assert "Job queue" in r.text
    assert "Engine health" in r.text
    assert dbg.get("/debug/static/htmx.min.js").status_code == 200


def test_recording_page_and_artifacts(client: TestClient) -> None:
    rec_id = ingest_done(client)
    dbg = local(client)
    r = dbg.get(f"/debug/recordings/{rec_id}")
    assert r.status_code == 200
    assert "merged/final.diarized.json" in r.text

    r = dbg.get(f"/debug/recordings/{rec_id}/artifact/merged/final.diarized.json")
    assert r.status_code == 200
    assert "SPEAKER_00" in r.text

    raw = dbg.get(f"/debug/recordings/{rec_id}/artifact/merged/final.diarized.json?raw=1")
    on_disk = (
        client.data_dir / "recordings" / rec_id / "merged" / "final.diarized.json"
    ).read_text()
    assert raw.text == on_disk

    assert dbg.get(f"/debug/recordings/{rec_id}/artifact/../../etc/passwd").status_code == 404


def test_compare_shows_variants(client: TestClient) -> None:
    rec_id = ingest_done(client)
    final_dir = client.data_dir / "recordings" / rec_id / "final"
    existing = next(final_dir.glob("*.json"))
    shutil.copyfile(existing, final_dir / "other-model.json")

    dbg = local(client)
    r = dbg.get(f"/debug/recordings/{rec_id}/compare?stage=final")
    assert r.status_code == 200
    assert existing.name in r.text
    assert "other-model.json" in r.text
    assert dbg.get(f"/debug/recordings/{rec_id}/compare?stage=bogus").status_code == 422


def test_rerun_stage_with_model_override(client: TestClient) -> None:
    rec_id = ingest_done(client)
    r = local(client).post(
        f"/debug/recordings/{rec_id}/rerun/final_asr", data={"model": "other/model"}
    )
    assert r.status_code == 204
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        rec = client.get(f"/v1/recordings/{rec_id}").json()
        state = {s["stage"]: s["state"] for s in rec["stages"]}["final_asr"]
        if state == "done":
            break
        time.sleep(0.1)
    assert state == "done"


def test_job_retry_endpoint(client: TestClient) -> None:
    rec_id = ingest_done(client)
    dbg = local(client)
    dbg.post(f"/debug/recordings/{rec_id}/rerun/nonexistent_stage")  # fails: no handler
    time.sleep(0.3)
    jobs = dbg.get("/debug/partial/jobs").text
    assert "nonexistent_stage" in jobs
    # find its id via the API-side jobs table markup
    r = dbg.post("/debug/jobs/1/retry")
    assert r.status_code == 200


def test_config_page_roundtrip(client: TestClient) -> None:
    dbg = local(client)
    r = dbg.get("/debug/config")
    assert r.status_code == 200
    assert "pipeline.yaml" in r.text

    r = dbg.post("/debug/config", data={"yaml_text": "steps: {final_asr: {engine: bogus}}"})
    assert r.status_code == 422
    assert "error" in r.text.lower() or "validation" in r.text.lower()

    good = client.get("/v1/config").json()
    good["steps"]["polish"]["batch_seconds"] = 60
    import yaml as yaml_mod

    r = dbg.post("/debug/config", data={"yaml_text": yaml_mod.safe_dump(good)})
    assert r.status_code == 200
    assert client.get("/v1/config").json()["steps"]["polish"]["batch_seconds"] == 60


def test_logs_page_and_grep(client: TestClient) -> None:
    log_file = client.data_dir / "logs" / "server.log"
    log_file.parent.mkdir(parents=True, exist_ok=True)
    log_file.write_text("alpha line\nbeta line\ngamma line\n")

    dbg = local(client)
    r = dbg.get("/debug/logs")
    assert "beta line" in r.text
    r = dbg.get("/debug/partial/logs?grep=beta")
    assert "beta line" in r.text
    assert "alpha line" not in r.text


def test_debug_tree_page(client: TestClient) -> None:
    rec_id = ingest_done(client)  # FakeLlm tree stage wrote a tree artifact
    dbg = local(client)
    r = dbg.get(f"/debug/recordings/{rec_id}/tree")
    assert r.status_code == 200
    assert "<svg" in r.text and "tn-1" in r.text
    assert dbg.get("/debug/recordings/does-not-exist/tree").status_code == 404


async def test_stats_payload_counts(data_dir) -> None:
    from limitlesser.db import Database, RecordingRow
    from limitlesser.debugui.routes import _stats_payload

    db = await Database.open(data_dir / "stats.db")
    try:
        await db.get_or_create_user("hash-a")
        await db.get_or_create_user("hash-b")
        await db.create_recording(
            RecordingRow(
                id="20260812-100000-aaaaaa",
                created_at="2026-08-12T10:00:00",
                title="Morning sync",
                status="processing",
                language_hint="de",
                live_engine="mac_stream",
                duration_s=None,
                device="test-device",
                output_language="de",
            )
        )
        await db.upsert_job("20260812-100000-aaaaaa", "transcode")
        await db.upsert_job("20260812-100000-aaaaaa", "polish")
        claimed = await db.claim_next_job({"transcode": [], "polish": []})
        assert claimed is not None and claimed.stage == "transcode"
        orphan_id = await db.upsert_job("20260812-999999-gone42", "summarize")
        blocked_id = await db.upsert_job("20260812-100000-aaaaaa", "final_asr")
        await db.finish_job(blocked_id, "blocked", blocked_reason="asr busy")

        payload = await _stats_payload(db)

        assert payload["users"] == 2
        assert payload["recordings"] == 1
        running = payload["jobs"]["running"]
        assert [j["stage"] for j in running] == ["transcode"]
        assert running[0]["recording_title"] == "Morning sync"
        assert running[0]["started_at"] is not None
        queued = payload["jobs"]["queued"]
        assert {j["stage"] for j in queued} == {"polish", "summarize"}
        orphan = next(j for j in queued if j["id"] == orphan_id)
        assert orphan["recording_title"] == "20260812-999999-gone42"
        assert payload["jobs"]["blocked"] == 1
        assert payload["jobs"]["failed"] == 0
    finally:
        await db.close()


def test_stats_json_route(client: TestClient) -> None:
    dbg = local(client)
    r = dbg.get("/debug/stats.json")
    assert r.status_code == 200
    body = r.json()
    assert set(body) == {"users", "recordings", "jobs"}
    assert set(body["jobs"]) == {"running", "queued", "blocked", "failed"}
    # non-localhost clients are rejected by the admin-surface middleware
    assert client.get("/debug/stats.json").status_code == 403


def test_debug_recordings_json(client: TestClient) -> None:
    rec_id = ingest_done(client)  # owned by user A (bearer key)
    client.get("/v1/me", headers={"Authorization": "Bearer llk_test-user-bbbbbbbbbbbb"})
    dbg = local(client)
    body = dbg.get("/debug/recordings.json").json()
    recs = body["recordings"]
    mine = next(r for r in recs if r["id"] == rec_id)
    assert set(mine) >= {
        "id",
        "title",
        "created_at",
        "status",
        "duration_s",
        "user_id",
        "user_name",
    }
    assert mine["user_id"] is not None
    assert mine["status"] == "ready"
    # display_name is empty for key-materialized users — sent as null, the
    # client decides the fallback label.
    assert mine["user_name"] is None
    # newest first, like the app's library
    assert [r["id"] for r in recs] == sorted((r["id"] for r in recs), reverse=True)
    # admin surface: localhost only
    assert client.get("/debug/recordings.json").status_code == 403


def test_debug_timeline_page(client: TestClient) -> None:
    rec_id = ingest_done(client)
    dbg = local(client)
    r = dbg.get(f"/debug/recordings/{rec_id}/timeline")
    assert r.status_code == 200
    # chapters from the summary artifact
    assert "Testthema" in r.text and "Kapitel" in r.text and "Zusammenfassung" in r.text
    # paragraph transcript with speaker labels
    assert "hallo welt" in r.text
    assert "SPEAKER_00" in r.text
    # named voices show their name: name SPEAKER_00 and re-render
    client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "speaker",
            "target_id": "SPEAKER_00",
            "field": "new_name",
            "value": "Alex",
        },
    )
    assert "Alex" in dbg.get(f"/debug/recordings/{rec_id}/timeline").text
    assert dbg.get("/debug/recordings/does-not-exist/timeline").status_code == 404


def test_debug_reassign_recording_owner(client: TestClient) -> None:
    rec_id = ingest_done(client)  # owned by user A
    client.get("/v1/me", headers={"Authorization": "Bearer llk_test-user-bbbbbbbbbbbb"})
    dbg = local(client)
    users = {u["id"] for u in dbg.get("/debug/users.json").json()["users"]}
    a_id = next(
        r["user_id"]
        for r in dbg.get("/debug/recordings.json").json()["recordings"]
        if r["id"] == rec_id
    )
    b_id = next(u for u in users if u != a_id)
    # name a voice first so the old owner's registry has a sample from it
    client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "speaker",
            "target_id": "SPEAKER_00",
            "field": "new_name",
            "value": "Alex",
        },
    )
    r = dbg.post(f"/debug/recordings/{rec_id}/owner", data={"user_id": b_id})
    assert r.status_code == 200
    rec = next(
        r for r in dbg.get("/debug/recordings.json").json()["recordings"] if r["id"] == rec_id
    )
    assert rec["user_id"] == b_id
    # the old owner's registry links and samples must not follow the move
    voices = dbg.get(f"/debug/recordings/{rec_id}/timeline")
    assert voices.status_code == 200
    speakers = client.get(
        f"/v1/recordings/{rec_id}/speakers",
        headers={"Authorization": "Bearer llk_test-user-bbbbbbbbbbbb"},
    ).json()["speakers"]
    assert all(s["speaker_id"] is None for s in speakers)
    # unknown user or recording
    assert dbg.post(f"/debug/recordings/{rec_id}/owner", data={"user_id": 9999}).status_code == 404
    assert dbg.post("/debug/recordings/nope/owner", data={"user_id": b_id}).status_code == 404


def test_debug_reassign_owner_discards_running_relabel(client: TestClient) -> None:
    rec_id = ingest_done(client)
    client.get("/v1/me", headers={"Authorization": "Bearer llk_test-user-bbbbbbbbbbbb"})
    dbg = local(client)
    users = {u["id"] for u in dbg.get("/debug/users.json").json()["users"]}
    a_id = next(
        r["user_id"]
        for r in dbg.get("/debug/recordings.json").json()["recordings"]
        if r["id"] == rec_id
    )
    b_id = next(u for u in users if u != a_id)

    relabel_started = threading.Event()
    release_relabel = threading.Event()
    relabel_finished = threading.Event()

    async def stale_relabel(ctx) -> None:
        row = await ctx.db.get_recording_speaker(rec_id, "SPEAKER_00")
        old_speaker_id = row["speaker_id"]
        relabel_started.set()
        try:
            await asyncio.to_thread(release_relabel.wait, 5)
            await ctx.db.set_voice_state(
                rec_id,
                "SPEAKER_00",
                speaker_id=old_speaker_id,
                similarity=1.0,
                agreement=1.0,
                origin="auto",
                suggested_speaker_id=None,
                suggested_similarity=None,
                only_automatic=True,
            )
        finally:
            relabel_finished.set()

    client.app.state.queue.handlers["relabel"] = stale_relabel
    client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "speaker",
            "target_id": "SPEAKER_00",
            "field": "new_name",
            "value": "Alex",
        },
    )
    assert relabel_started.wait(2)

    r = dbg.post(f"/debug/recordings/{rec_id}/owner", data={"user_id": b_id})
    assert r.status_code == 200
    release_relabel.set()
    assert relabel_finished.wait(2)

    speakers = client.get(
        f"/v1/recordings/{rec_id}/speakers",
        headers={"Authorization": "Bearer llk_test-user-bbbbbbbbbbbb"},
    ).json()["speakers"]
    assert [s["speaker_id"] for s in speakers] == [None, None]


def test_debug_user_rename_and_delete(client: TestClient) -> None:
    rec_id = ingest_done(client)
    client.get("/v1/me", headers={"Authorization": "Bearer llk_test-user-cccccccccccc"})
    dbg = local(client)
    users = dbg.get("/debug/users.json").json()["users"]
    owner_id = next(
        r["user_id"]
        for r in dbg.get("/debug/recordings.json").json()["recordings"]
        if r["id"] == rec_id
    )
    other_id = next(u["id"] for u in users if u["id"] != owner_id)

    r = dbg.post(f"/debug/users/{other_id}/rename", data={"name": "Carol"})
    assert r.status_code == 200
    assert any(
        u["id"] == other_id and u["display_name"] == "Carol"
        for u in dbg.get("/debug/users.json").json()["users"]
    )
    assert dbg.post(f"/debug/users/{other_id}/rename", data={"name": "  "}).status_code == 422
    assert dbg.post("/debug/users/9999/rename", data={"name": "X"}).status_code == 404

    # a user still owning recordings must not be deletable
    assert dbg.post(f"/debug/users/{owner_id}/delete").status_code == 409
    assert dbg.post(f"/debug/users/{other_id}/delete").status_code == 200
    assert all(u["id"] != other_id for u in dbg.get("/debug/users.json").json()["users"])
    assert dbg.post("/debug/users/9999/delete").status_code == 404


def test_debug_delete_empty_users(client: TestClient) -> None:
    rec_id = ingest_done(client)  # user A (admin) owns a recording
    assert rec_id
    # materialize three keyless-name users: two stay empty, one gets a name
    client.get("/v1/me", headers={"Authorization": "Bearer llk_test-user-dddddddddddd"})
    client.get("/v1/me", headers={"Authorization": "Bearer llk_test-user-eeeeeeeeeeee"})
    client.get("/v1/me", headers={"Authorization": "Bearer llk_test-user-ffffffffffff"})
    dbg = local(client)
    users = dbg.get("/debug/users.json").json()["users"]
    empty = [u["id"] for u in users if not u["display_name"] and not u["is_admin"]]
    named_id = empty.pop()
    dbg.post(f"/debug/users/{named_id}/rename", data={"name": "Keeper"})

    r = dbg.post("/debug/users/delete_empty")
    assert r.status_code == 200
    assert sorted(r.json()["deleted"]) == sorted(empty)

    remaining = {u["id"]: u for u in dbg.get("/debug/users.json").json()["users"]}
    assert named_id in remaining  # renamed users are kept
    assert all(uid not in remaining for uid in empty)
    # admin and recording owners are kept
    assert any(u["is_admin"] for u in remaining.values())
    # idempotent: nothing left to delete
    assert dbg.post("/debug/users/delete_empty").json()["deleted"] == []
