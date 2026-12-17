"""REST API tests (sync, via Starlette TestClient with fake engines)."""

import asyncio
import io
import json
import subprocess
import threading
import time
from datetime import datetime
from pathlib import Path
from types import SimpleNamespace

import pytest
from starlette.testclient import TestClient

from conftest import as_user
from fakes import write_test_wav
from limitlesser.api.auth import UserCtx
from limitlesser.api.recordings import (
    HighlightIn,
    HighlightUpdateIn,
    add_highlight,
    delete_highlight,
    update_highlight,
)
from limitlesser.audio import probe_duration
from limitlesser.highlights import HighlightStore
from limitlesser.paths import RecordingPaths


def wav_bytes(seconds: float = 2.0) -> bytes:
    import tempfile
    from pathlib import Path

    with tempfile.TemporaryDirectory() as d:
        p = Path(d) / "x.wav"
        write_test_wav(p, seconds)
        return p.read_bytes()


def ogg_bytes(tmp_path: Path) -> bytes:
    target = tmp_path / "upload.ogg"
    subprocess.run(
        [
            "ffmpeg",
            "-y",
            "-loglevel",
            "error",
            "-i",
            str(Path(__file__).parent / "fixtures" / "de-10s.m4a"),
            "-c:a",
            "libopus",
            str(target),
        ],
        check=True,
    )
    return target.read_bytes()


def wait_done(client: TestClient, rec_id: str, timeout: float = 15.0) -> dict:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        r = client.get(f"/v1/recordings/{rec_id}").json()
        states = {s["stage"]: s["state"] for s in r["stages"]}
        if states and all(s in ("done", "failed", "blocked") for s in states.values()):
            assert all(s == "done" for s in states.values()), states
            return r
        time.sleep(0.1)
    raise TimeoutError(f"recording {rec_id} did not finish processing")


def test_recording_upload_process_edit_delete(client: TestClient) -> None:
    r = client.post("/v1/recordings", json={"language_hint": "de", "live_engine": "mac_batch"})
    assert r.status_code == 200
    rec_id = r.json()["id"]
    assert r.json()["status"] == "recording"

    data = wav_bytes()
    r = client.put(f"/v1/recordings/{rec_id}/audio", content=data[:1000])
    assert r.json()["received"] == 1000
    r = client.put(
        f"/v1/recordings/{rec_id}/audio?offset=1000",
        content=data[1000:],
        headers={"X-Upload-Complete": "true"},
    )
    assert r.json()["received"] == len(data)

    wait_done(client, rec_id)

    tl = client.get(f"/v1/recordings/{rec_id}/timeline").json()
    assert tl["summary_kind"] == "final"
    assert tl["topics"][0]["title"] == "Testthema"
    assert tl["merged_segments"]

    assert client.get(f"/v1/recordings/{rec_id}/artifacts/merged").status_code == 200
    assert client.get(f"/v1/recordings/{rec_id}/artifacts/meta").status_code == 200
    assert client.get(f"/v1/recordings/{rec_id}/artifacts/bogus").status_code == 422

    chapter_id = tl["topics"][0]["chapters"][0]["id"]
    r = client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={"target_type": "chapter", "target_id": chapter_id, "field": "title", "value": "Neu"},
    )
    assert r.status_code == 200
    tl2 = client.get(f"/v1/recordings/{rec_id}/timeline").json()
    ch = tl2["topics"][0]["chapters"][0]
    assert ch["title"] == "Neu" and ch["original_title"] == "Kapitel"

    assert client.delete(f"/v1/recordings/{rec_id}").status_code == 200
    assert client.get(f"/v1/recordings/{rec_id}").status_code == 404


def test_client_recording_id_is_owner_scoped_idempotent_and_path_safe(
    client: TestClient,
) -> None:
    recording_id = "local-123e4567-e89b-12d3-a456-426614174000"
    body = {
        "client_recording_id": recording_id,
        "title": "Pendant recording",
        "language_hint": "mixed",
        "live_engine": "none",
        "device": "Limitless Pendant",
    }

    first = client.post("/v1/recordings", json=body)
    repeated = client.post("/v1/recordings", json={**body, "title": "Ignored retry"})

    assert first.status_code == 200
    assert repeated.status_code == 200
    assert first.json() == repeated.json()
    assert first.json()["id"] == recording_id
    assert first.json()["title"] == "Pendant recording"
    assert [r["id"] for r in client.get("/v1/recordings").json()["recordings"]] == [recording_id]
    assert [p.name for p in (client.data_dir / "recordings").iterdir()] == [recording_id]

    conflict = client.post("/v1/recordings", json=body, headers=as_user("bbb"))
    assert conflict.status_code == 409
    assert conflict.json() == {"detail": "recording identifier unavailable"}

    for invalid_id in ("../escape", "nested/path", ".", "", "has a space"):
        invalid = client.post("/v1/recordings", json={**body, "client_recording_id": invalid_id})
        assert invalid.status_code == 422

    ordinary = client.post("/v1/recordings", json={"live_engine": "none"})
    assert ordinary.status_code == 200
    assert ordinary.json()["id"] != recording_id


@pytest.mark.parametrize("output_language", ["en", "de"])
def test_recording_output_language_round_trips_through_api(
    client: TestClient, output_language: str
) -> None:
    created = client.post(
        "/v1/recordings",
        json={"live_engine": "none", "output_language": output_language},
    )

    assert created.status_code == 200
    assert created.json()["output_language"] == output_language
    recording_id = created.json()["id"]
    listed = client.get("/v1/recordings").json()["recordings"]
    assert (
        next(row for row in listed if row["id"] == recording_id)["output_language"]
        == output_language
    )
    assert client.get(f"/v1/recordings/{recording_id}").json()["output_language"] == output_language
    timeline = client.get(f"/v1/recordings/{recording_id}/timeline").json()
    assert timeline["recording"]["output_language"] == output_language
    assert (
        client.get(f"/v1/recordings/{recording_id}/artifacts/meta").json()["output_language"]
        == output_language
    )


def test_recording_output_language_is_optional_and_rejects_unsupported_codes(
    client: TestClient,
) -> None:
    created = client.post("/v1/recordings", json={"live_engine": "none"})
    assert created.status_code == 200
    assert created.json()["output_language"] is None

    unsupported = client.post(
        "/v1/recordings", json={"live_engine": "none", "output_language": "fr"}
    )
    assert unsupported.status_code == 422


def test_recording_create_preserves_offset_timestamp_and_rejects_unzoned_values(
    client: TestClient,
) -> None:
    recorded_at = "2025-12-11T12:34:56+01:00"
    created = client.post(
        "/v1/recordings",
        json={"live_engine": "none", "recorded_at": recorded_at},
    )

    assert created.status_code == 200
    assert created.json()["created_at"] == recorded_at
    recording_id = created.json()["id"]
    assert client.get(f"/v1/recordings/{recording_id}").json()["created_at"] == recorded_at

    for invalid in ("2025-12-11T12:34:56", "not-a-date"):
        response = client.post(
            "/v1/recordings",
            json={"live_engine": "none", "recorded_at": invalid},
        )
        assert response.status_code == 422

    before = datetime.now()
    ordinary = client.post("/v1/recordings", json={"live_engine": "none"})
    after = datetime.now()
    assert ordinary.status_code == 200
    ordinary_created_at = datetime.fromisoformat(ordinary.json()["created_at"])
    assert before.replace(microsecond=0) <= ordinary_created_at <= after.replace(microsecond=0)


def test_ogg_upload_keeps_source_normalizes_m4a_and_runs_normal_pipeline(
    client: TestClient, tmp_path: Path
) -> None:
    rec_id = client.post("/v1/recordings", json={"live_engine": "none"}).json()["id"]
    data = ogg_bytes(tmp_path)
    split = 1_337

    first = client.put(
        f"/v1/recordings/{rec_id}/audio",
        content=data[:split],
        headers={"Content-Type": "audio/ogg; codecs=opus"},
    )
    assert first.json()["received"] == split
    final = client.put(
        f"/v1/recordings/{rec_id}/audio?offset={split}",
        content=data[split:],
        headers={"Content-Type": "audio/ogg; codecs=opus", "X-Upload-Complete": "true"},
    )
    assert final.json()["received"] == len(data)

    base = client.data_dir / "recordings" / rec_id / "audio"
    assert (base / "recording.ogg").read_bytes() == data
    assert (base / "recording.m4a").exists()
    assert (base / "recording.m4a").read_bytes() != data
    wait_done(client, rec_id)

    retry = client.put(
        f"/v1/recordings/{rec_id}/audio?offset={split}",
        content=data[split:],
        headers={"Content-Type": "audio/ogg; codecs=opus", "X-Upload-Complete": "true"},
    )
    assert retry.json()["received"] == len(data)
    assert (base / "recording.ogg").read_bytes() == data
    assert 8.0 < probe_duration(base / "recording.m4a") < 12.0
    repeated = client.get(f"/v1/recordings/{rec_id}").json()
    assert repeated["status"] == "ready"
    assert len(repeated["stages"]) == 7  # processing stages incl. tree_final
    assert {stage["state"] for stage in repeated["stages"]} == {"done"}


def test_non_ogg_media_type_keeps_existing_m4a_upload_path(client: TestClient) -> None:
    rec_id = client.post("/v1/recordings", json={"live_engine": "none"}).json()["id"]
    data = b"ordinary m4a bytes"

    response = client.put(
        f"/v1/recordings/{rec_id}/audio",
        content=data,
        headers={"Content-Type": "audio/oggish"},
    )

    assert response.json()["received"] == len(data)
    base = client.data_dir / "recordings" / rec_id / "audio"
    assert (base / "recording.m4a").read_bytes() == data
    assert not (base / "recording.ogg").exists()


def test_live_transcript_upload(client: TestClient) -> None:
    rec_id = client.post("/v1/recordings", json={"live_engine": "on_device"}).json()["id"]
    segs = [
        {
            "id": f"ls-{i:04d}",
            "t0": i * 2.0,
            "t1": i * 2.0 + 1.5,
            "text": f"satz {i}",
            "final": True,
            "engine": "on_device:de-DE",
            "ts": datetime.now().isoformat(timespec="seconds"),
        }
        for i in range(2)
    ]
    body = "\n".join(json.dumps(s) for s in segs)
    r = client.post(f"/v1/recordings/{rec_id}/live", content=body)
    assert r.json()["stored"] == 2
    r = client.get(f"/v1/recordings/{rec_id}/artifacts/live")
    assert "satz 0" in r.text

    r = client.post(f"/v1/recordings/{rec_id}/live", content="not json")
    assert r.status_code == 422


def test_config_roundtrip_and_validation(client: TestClient) -> None:
    cfg = client.get("/v1/config").json()
    assert cfg["steps"]["final_asr"]["engine"] == "parakeet_mlx"

    cfg["steps"]["polish"]["model"] = "mistral-small3.2:24b"
    r = client.put("/v1/config", json=cfg)
    assert r.status_code == 200
    assert client.get("/v1/config").json()["steps"]["polish"]["model"] == "mistral-small3.2:24b"

    bad = json.loads(json.dumps(cfg))
    bad["steps"]["final_asr"]["engine"] = "bogus"
    assert client.put("/v1/config", json=bad).status_code == 422
    assert client.get("/v1/config").json()["steps"]["final_asr"]["engine"] == "parakeet_mlx"


def test_engines_and_health(client: TestClient) -> None:
    e = client.get("/v1/engines").json()
    assert e["live"] == ["on_device", "mac_stream", "mac_batch"]
    assert "parakeet_mlx" in e["asr"]
    assert e["llm"]["ok"] is True

    h = client.get("/v1/health").json()
    assert h["ok"] is True


def test_ingest_endpoint(client: TestClient) -> None:
    r = client.post(
        "/v1/ingest",
        files={"file": ("test.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={
            "language_hint": "de",
            "output_language": "de",
            "simulate_live": "true",
            "live_engine": "mac_batch",
        },
    )
    assert r.status_code == 200
    rec_id = r.json()["recording_id"]
    wait_done(client, rec_id)
    tl = client.get(f"/v1/recordings/{rec_id}/timeline").json()
    assert tl["topics"]
    assert tl["blocks"]  # polish ran over the simulated live transcript
    assert tl["recording"]["title"] == "Testtitel"  # auto-title replaces the filename
    assert tl["recording"]["status"] == "ready"
    assert tl["recording"]["output_language"] == "de"


def test_auto_title_user_override_and_regenerate(client: TestClient) -> None:
    r = client.post(
        "/v1/ingest",
        files={"file": ("talk.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"simulate_live": "true", "live_engine": "mac_batch"},
    )
    rec_id = r.json()["recording_id"]
    wait_done(client, rec_id)

    # auto-generated title (working title from polish, final from full summary)
    rec = client.get(f"/v1/recordings/{rec_id}").json()
    assert rec["title"] == "Testtitel"

    # a user rename is authoritative: shows in the library and survives regeneration
    client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "recording",
            "target_id": rec_id,
            "field": "title",
            "value": "Mein Name",
        },
    )
    assert client.get(f"/v1/recordings/{rec_id}").json()["title"] == "Mein Name"

    # correct a transcript segment, then regenerate chapters from the corrected text
    tl = client.get(f"/v1/recordings/{rec_id}/timeline").json()
    seg_id = tl["merged_segments"][0]["id"]
    client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "segment",
            "target_id": seg_id,
            "field": "text",
            "value": "korrigierter Text",
        },
    )
    r = client.post(f"/v1/recordings/{rec_id}/regenerate")
    assert r.json()["stages"] == ["summarize_final", "overview", "tree_final"]
    wait_done(client, rec_id)

    # tree_only re-derives just the tree from the existing chapters
    r = client.post(f"/v1/recordings/{rec_id}/regenerate", json={"tree_only": True})
    assert r.json()["stages"] == ["tree_final"]
    wait_done(client, rec_id)

    # output_language persists onto the recording before regenerating
    r = client.post(f"/v1/recordings/{rec_id}/regenerate", json={"output_language": "de"})
    assert r.json()["stages"] == ["summarize_final", "overview", "tree_final"]
    assert (
        client.get(f"/v1/recordings/{rec_id}/timeline").json()["recording"]["output_language"]
        == "de"
    )
    wait_done(client, rec_id)

    # cancelling with nothing in flight is a clean no-op
    r = client.post(f"/v1/recordings/{rec_id}/regenerate/cancel")
    assert r.status_code == 200
    assert r.json() == {"cancelled": []}

    # cancel right after triggering: queued/running generation stages drop
    # out of the timeline (fast fakes may legitimately win the race), and
    # the previously generated content survives either way
    client.post(f"/v1/recordings/{rec_id}/regenerate")
    r = client.post(f"/v1/recordings/{rec_id}/regenerate/cancel")
    assert r.status_code == 200
    remaining = {
        s["stage"]: s["state"] for s in client.get(f"/v1/recordings/{rec_id}").json()["stages"]
    }
    for stage, state in remaining.items():
        if stage in ("summarize_final", "overview", "tree_final"):
            assert state in ("done", "running")
    assert client.get(f"/v1/recordings/{rec_id}/timeline").json()["topics"]
    wait_done(client, rec_id)

    assert client.get(f"/v1/recordings/{rec_id}").json()["title"] == "Mein Name"
    tl2 = client.get(f"/v1/recordings/{rec_id}/timeline").json()
    assert tl2["merged_segments"][0]["text"] == "korrigierter Text"
    assert tl2["topics"]


def test_cancel_never_touches_initial_pipeline(client: TestClient) -> None:
    r = client.post(
        "/v1/ingest",
        files={"file": ("talk.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"simulate_live": "true", "live_engine": "mac_batch"},
    )
    rec_id = r.json()["recording_id"]
    # Fire the cancel immediately, while initial stages may still be pending
    # or running: none of them are force-jobs, so nothing may drop — a cancel
    # here must never strand the recording mid-processing.
    r = client.post(f"/v1/recordings/{rec_id}/regenerate/cancel")
    assert r.status_code == 200
    assert r.json() == {"cancelled": []}
    wait_done(client, rec_id)
    tl = client.get(f"/v1/recordings/{rec_id}/timeline").json()
    assert tl["topics"]
    assert all(s["forced"] is False for s in tl["stages"])

    # A user-triggered regeneration marks its jobs, so the app can tell the
    # difference and the cancel endpoint knows what it may drop.
    client.post(f"/v1/recordings/{rec_id}/regenerate")
    tl = client.get(f"/v1/recordings/{rec_id}/timeline").json()
    forced = {s["stage"]: s["forced"] for s in tl["stages"]}
    assert forced["overview"] is True


def test_regenerate_refreshes_generated_title_and_overview(client: TestClient, monkeypatch) -> None:
    r = client.post(
        "/v1/ingest",
        files={"file": ("talk.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"simulate_live": "true", "live_engine": "mac_batch", "output_language": "de"},
    )
    rec_id = r.json()["recording_id"]
    wait_done(client, rec_id)
    assert client.get(f"/v1/recordings/{rec_id}").json()["title"] == "Testtitel"
    assert (
        client.get(f"/v1/recordings/{rec_id}/timeline")
        .json()["overview"]["summary"]
        .startswith("Gespräch über Kosten")
    )

    async def regenerated_chat_json(
        model,
        system,
        user,
        schema,
        num_ctx,
        temperature=0.1,
        max_output_tokens=None,
    ):
        if "highlights" in schema.get("properties", {}):
            return {"summary": "Neue Übersicht.", "highlights": ["Neuer Punkt"]}
        if "title" in schema.get("properties", {}):
            return {"title": "Neuer Titel"}
        if "topics" in schema.get("properties", {}):
            import re

            ids = re.findall(r"\[([a-z]+-[0-9-]+)\]", user)
            return {
                "topics": [
                    {
                        "title": "Neues Thema",
                        "one_liner": "Neu erzeugt",
                        "chapters": [
                            {
                                "title": "Neues Kapitel",
                                "summary": "Neue Zusammenfassung",
                                "unit_ids": ids,
                            }
                        ],
                    }
                ]
            }
        return {"text": "Sauberer Text."}

    monkeypatch.setattr(client.app.state.queue.llm, "chat_json", regenerated_chat_json)
    assert client.post(f"/v1/recordings/{rec_id}/regenerate").status_code == 200
    wait_done(client, rec_id)

    assert client.get(f"/v1/recordings/{rec_id}").json()["title"] == "Neuer Titel"
    timeline = client.get(f"/v1/recordings/{rec_id}/timeline").json()
    assert timeline["overview"] == {
        "summary": "Neue Übersicht.",
        "highlights": ["Neuer Punkt"],
        "highlight_items": [{"id": "kp-1", "text": "Neuer Punkt"}],
    }


def test_audio_streaming_supports_range(client: TestClient) -> None:
    r = client.post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"simulate_live": "false"},
    )
    rec_id = r.json()["recording_id"]
    wait_done(client, rec_id)

    full = client.get(f"/v1/recordings/{rec_id}/audio")
    assert full.status_code == 200
    assert len(full.content) > 1000

    part = client.get(f"/v1/recordings/{rec_id}/audio", headers={"Range": "bytes=100-199"})
    assert part.status_code == 206, "range requests must be honored for streaming playback"
    assert len(part.content) == 100
    assert part.headers["content-range"].startswith("bytes 100-199/")


def test_title_suggestion_endpoint(client: TestClient, monkeypatch) -> None:
    r = client.post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"simulate_live": "true", "output_language": "en"},
    )
    rec_id = r.json()["recording_id"]

    # before any artifacts: 409 with a clear reason
    fresh = client.post("/v1/recordings", json={"live_engine": "on_device"}).json()["id"]
    assert client.post(f"/v1/recordings/{fresh}/title/generate").status_code == 409

    wait_done(client, rec_id)
    captured_systems: list[str] = []
    llm = client.app.state.queue.llm
    original_chat_json = llm.chat_json

    async def capture_chat_json(
        model,
        system,
        user,
        schema,
        num_ctx,
        temperature=0.1,
        max_output_tokens=None,
    ):
        captured_systems.append(system)
        return await original_chat_json(
            model,
            system,
            user,
            schema,
            num_ctx=num_ctx,
            temperature=temperature,
            max_output_tokens=max_output_tokens,
        )

    monkeypatch.setattr(llm, "chat_json", capture_chat_json)
    r = client.post(f"/v1/recordings/{rec_id}/title/generate")
    assert r.status_code == 200
    assert r.json()["title"] == "Testtitel"
    assert "write every generated text field in English" in captured_systems[-1]
    # suggestion is not persisted — the stored title is unchanged until saved
    assert client.get(f"/v1/recordings/{rec_id}").json()["title"] == "Testtitel"  # from auto pass


def test_search_grouped_by_recording(client: TestClient) -> None:
    r = client.post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"simulate_live": "true"},
    )
    rec_id = r.json()["recording_id"]
    wait_done(client, rec_id)

    # transcript match: grouped under its chapter, one entry per chapter
    results = client.get("/v1/search", params={"q": "hallo"}).json()["results"]
    group = next(g for g in results if g["recording"]["id"] == rec_id)
    assert group["recording"]["title"] == "Testtitel"
    chapter_ids = [c["id"] for c in group["chapters"]]
    assert len(chapter_ids) == len(set(chapter_ids)), "chapters must be deduped"
    assert any(c["segments"] for c in group["chapters"])
    seg = next(c for c in group["chapters"] if c["segments"])["segments"][0]
    assert "hallo" in seg["snippet"].lower()

    # chapter match: matched flag set, still one entry even though title AND
    # summary could both hit
    results = client.get("/v1/search", params={"q": "kapitel"}).json()["results"]
    group = next(g for g in results if g["recording"]["id"] == rec_id)
    matched = [c for c in group["chapters"] if c["matched"]]
    assert len(matched) >= 1
    assert all(c["snippet"] for c in matched)

    # title match: group returned with title_match even without chapter hits
    results = client.get("/v1/search", params={"q": "testtitel"}).json()["results"]
    group = next(g for g in results if g["recording"]["id"] == rec_id)
    assert group["title_match"] is True

    assert client.get("/v1/search", params={"q": "a"}).json()["results"] == []


def test_search_merges_same_titled_topic_and_chapter(client: TestClient) -> None:
    r = client.post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"simulate_live": "true"},
    )
    rec_id = r.json()["recording_id"]
    wait_done(client, rec_id)

    # Craft a summary where the topic and its chapter share a title (the
    # pattern behind duplicate search rows) plus a distinct same-titled
    # chapter far away, which must stay separate.
    summary_dir = client.data_dir / "recordings" / rec_id / "summary"
    target = next(summary_dir.glob("final.*.json"))
    target.write_text(
        json.dumps(
            {
                "kind": "final",
                "topics": [
                    {
                        "id": "tp-1",
                        "title": "Duplikat-Thema",
                        "one_liner": "Über Duplikate",
                        "t0": 0.0,
                        "t1": 10.0,
                        "chapters": [
                            {
                                "id": "ch-1-1",
                                "title": "Duplikat-Thema",
                                "summary": "Duplikate im Detail.",
                                "t0": 0.0,
                                "t1": 10.0,
                                "block_ids": ["ms-0000"],
                            },
                        ],
                    },
                    {
                        "id": "tp-2",
                        "title": "Anderes",
                        "one_liner": "x",
                        "t0": 60.0,
                        "t1": 70.0,
                        "chapters": [
                            {
                                "id": "ch-2-1",
                                "title": "Duplikat-Thema",
                                "summary": "Gleicher Titel, anderes Kapitel.",
                                "t0": 60.0,
                                "t1": 70.0,
                                "block_ids": [],
                            },
                        ],
                    },
                ],
                "provenance": {"engine": "llm", "model": "m", "params": {}},
            }
        )
    )

    groups = client.get("/v1/search", params={"q": "duplikat"}).json()["results"]
    group = next(g for g in groups if g["recording"]["id"] == rec_id)
    titles = [(c["title"], c["t0"]) for c in group["chapters"]]
    # overlapping topic+chapter twins collapse to one; the distant same-titled
    # chapter survives as its own entry
    assert titles.count(("Duplikat-Thema", 0.0)) == 1
    assert ("Duplikat-Thema", 60.0) in titles
    assert len([t for t, _ in titles if t == "Duplikat-Thema"]) == 2


def test_recurring_speakers_flow(client: TestClient) -> None:
    """Name a voice in one recording; a second recording with the same voice
    (fake diar emits identical centroids) picks the name up automatically."""

    def record(title: str) -> str:
        r = client.post("/v1/recordings", json={"language_hint": "de", "live_engine": "mac_batch"})
        rec_id = r.json()["id"]
        client.put(
            f"/v1/recordings/{rec_id}/audio",
            content=wav_bytes(),
            headers={"X-Upload-Complete": "true"},
        )
        wait_done(client, rec_id)
        return rec_id

    first = record("a")
    tl = client.get(f"/v1/recordings/{first}/timeline").json()
    labels = {s["label"] for s in tl["speakers"]}
    assert labels == {"SPEAKER_00", "SPEAKER_01"}
    assert all(s["name"] is None for s in tl["speakers"])

    # Name one voice via the edits channel (same path the app uses).
    r = client.post(
        f"/v1/recordings/{first}/edits",
        json={
            "target_type": "speaker",
            "target_id": "SPEAKER_00",
            "field": "name",
            "value": "Alex",
        },
    )
    assert r.status_code == 200
    speakers = client.get("/v1/speakers").json()["speakers"]
    assert [(s["name"], s["recordings"]) for s in speakers] == [("Alex", 1)]
    alex = speakers[0]["id"]

    # Second recording: the same voice is recognized and named automatically.
    second = record("b")
    tl2 = client.get(f"/v1/recordings/{second}/timeline").json()
    by_label = {s["label"]: s for s in tl2["speakers"]}
    assert by_label["SPEAKER_00"]["name"] == "Alex"
    assert by_label["SPEAKER_01"]["name"] is None

    # Library list carries named speakers; filtering by speaker works.
    listed = client.get("/v1/recordings").json()["recordings"]
    assert all(any(s["name"] == "Alex" for s in row["speakers"]) for row in listed)
    filtered = client.get(f"/v1/recordings?speaker_id={alex}").json()["recordings"]
    assert {row["id"] for row in filtered} == {first, second}
    assert client.get("/v1/recordings?speaker_id=sp-nope").json()["recordings"] == []

    # Renaming propagates to both recordings.
    assert client.put(f"/v1/speakers/{alex}", json={"name": "Alex B."}).status_code == 200
    tl1 = client.get(f"/v1/recordings/{first}/timeline").json()
    assert {s["name"] for s in tl1["speakers"]} == {"Alex B.", None}

    # Deleting unlinks everywhere but keeps fingerprints for future matching.
    assert client.delete(f"/v1/speakers/{alex}").status_code == 200
    assert client.get("/v1/speakers").json()["speakers"] == []


def test_new_name_links_without_renaming(client: TestClient) -> None:
    """field=new_name means "this voice is someone else": link to (or create)
    a speaker with that name, but never rename the currently linked one."""
    r = client.post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"simulate_live": "true"},
    )
    rec_id = r.json()["recording_id"]
    wait_done(client, rec_id)

    def by_label() -> dict:
        tl = client.get(f"/v1/recordings/{rec_id}/timeline").json()
        return {s["label"]: s for s in tl["speakers"]}

    def edit(target_id: str, field: str, value: str, expect: int = 200) -> None:
        r = client.post(
            f"/v1/recordings/{rec_id}/edits",
            json={
                "target_type": "speaker",
                "target_id": target_id,
                "field": field,
                "value": value,
            },
        )
        assert r.status_code == expect, r.text

    labels = sorted(by_label())
    assert len(labels) >= 2
    a, b = labels[0], labels[1]

    # Link both voices to Alex (existing name/speaker_id semantics).
    edit(a, "name", "Alex")
    alex = next(s for s in client.get("/v1/speakers").json()["speakers"] if s["name"] == "Alex")
    edit(b, "speaker_id", alex["id"])

    # "Voice B is actually Ben" — Alex keeps her name and voice A.
    edit(b, "new_name", "Ben")
    assert by_label()[a]["name"] == "Alex"
    assert by_label()[b]["name"] == "Ben"

    # new_name onto an existing name links instead of duplicating; Ben loses
    # his only link and is pruned.
    edit(b, "new_name", "Alex")
    names = [s["name"] for s in client.get("/v1/speakers").json()["speakers"]]
    assert names.count("Alex") == 1
    assert "Ben" not in names

    # force_new never renames even when the voice's speaker has other links.
    edit(a, "new_name", "Cara")
    assert by_label()[a]["name"] == "Cara"
    assert by_label()[b]["name"] == "Alex"

    edit(a, "new_name", "  ", expect=422)


def test_segment_speaker_reassignment_overlay(client: TestClient) -> None:
    """One merged paragraph can be handed to another voice, to a minted
    manual label (speaker not detected in this recording), and reset."""
    r = client.post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"simulate_live": "true"},
    )
    rec_id = r.json()["recording_id"]
    wait_done(client, rec_id)

    def timeline() -> dict:
        return client.get(f"/v1/recordings/{rec_id}/timeline").json()

    def edit(target_type: str, target_id: str, field: str, value: str) -> None:
        r = client.post(
            f"/v1/recordings/{rec_id}/edits",
            json={
                "target_type": target_type,
                "target_id": target_id,
                "field": field,
                "value": value,
            },
        )
        assert r.status_code == 200, r.text

    tl = timeline()
    assert tl["merged_segments"], "expected a merged transcript"
    seg = tl["merged_segments"][0]
    original = seg["speaker"]
    other = next(s["label"] for s in tl["speakers"] if s["label"] != original)

    # Reassign to another voice in this recording.
    edit("segment", seg["id"], "speaker", other)
    got = next(s for s in timeline()["merged_segments"] if s["id"] == seg["id"])
    assert got["speaker"] == other
    assert got["original_speaker"] == original

    # Reassign to a person diarization never saw: mint a manual label first.
    edit("speaker", "manual-ab12cd34", "new_name", "Dana")
    edit("segment", seg["id"], "speaker", "manual-ab12cd34")
    tl = timeline()
    got = next(s for s in tl["merged_segments"] if s["id"] == seg["id"])
    assert got["speaker"] == "manual-ab12cd34"
    minted = next(s for s in tl["speakers"] if s["label"] == "manual-ab12cd34")
    assert minted["name"] == "Dana"

    # Reset = resubmit the original label.
    edit("segment", seg["id"], "speaker", original)
    got = next(s for s in timeline()["merged_segments"] if s["id"] == seg["id"])
    assert got["speaker"] == original


def test_overview_and_semantic_search(client: TestClient) -> None:
    """A finished recording gets a gist + highlights, and its embedding makes
    it findable by related wording that matches no literal text."""
    r = client.post("/v1/recordings", json={"language_hint": "de", "live_engine": "mac_batch"})
    rec_id = r.json()["id"]
    client.put(
        f"/v1/recordings/{rec_id}/audio",
        content=wav_bytes(),
        headers={"X-Upload-Complete": "true"},
    )
    wait_done(client, rec_id)

    tl = client.get(f"/v1/recordings/{rec_id}/timeline").json()
    assert tl["overview"]["summary"].startswith("Gespräch über Kosten")
    assert len(tl["overview"]["highlights"]) == 2

    # "kostenplanung" appears nowhere in transcript/chapters (text pass finds
    # nothing), but the fake embedder maps kosten* next to the stored overview.
    results = client.get("/v1/search?q=kostenplanung").json()["results"]
    semantic = [g for g in results if g.get("semantic")]
    assert [g["recording"]["id"] for g in semantic] == [rec_id]
    assert semantic[0]["snippet"].startswith("Gespräch über Kosten")
    assert semantic[0]["chapters"] == []

    # Unrelated wording stays away.
    results = client.get("/v1/search?q=zzunrelatedzz").json()["results"]
    assert all(not g.get("semantic") for g in results)

    # A text hit for the same recording is not duplicated by the semantic pass.
    results = client.get("/v1/search?q=kapitel").json()["results"]
    ids = [g["recording"]["id"] for g in results]
    assert ids.count(rec_id) <= 1


def test_overview_and_key_point_edits_overlay(client: TestClient) -> None:
    """Overview summary and key-point edits overlay the generated artifact:
    empty value hides a key point (reversibly), highlights stays [str]."""
    r = client.post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"simulate_live": "true"},
    )
    rec_id = r.json()["recording_id"]
    wait_done(client, rec_id)

    tl = client.get(f"/v1/recordings/{rec_id}/timeline").json()
    assert tl["overview"]["summary"] == "Gespräch über Kosten und Budgetplanung."
    assert tl["overview"]["highlight_items"] == [
        {"id": "kp-1", "text": "Budget wurde besprochen"},
        {"id": "kp-2", "text": "Nächste Schritte definiert"},
    ]

    def edit(target_type: str, target_id: str, field: str, value: str) -> None:
        assert (
            client.post(
                f"/v1/recordings/{rec_id}/edits",
                json={
                    "target_type": target_type,
                    "target_id": target_id,
                    "field": field,
                    "value": value,
                },
            ).status_code
            == 200
        )

    edit("overview", rec_id, "summary", "Meine Zusammenfassung.")
    edit("key_point", "kp-1", "text", "Budget: 10k beschlossen")
    edit("key_point", "kp-2", "text", "")  # delete

    ov = client.get(f"/v1/recordings/{rec_id}/timeline").json()["overview"]
    assert ov["summary"] == "Meine Zusammenfassung."
    assert ov["original_summary"] == "Gespräch über Kosten und Budgetplanung."
    assert ov["highlights"] == ["Budget: 10k beschlossen"]
    assert ov["highlight_items"] == [
        {
            "id": "kp-1",
            "text": "Budget: 10k beschlossen",
            "original_text": "Budget wurde besprochen",
        },
        {
            "id": "kp-2",
            "text": "",
            "original_text": "Nächste Schritte definiert",
            "deleted": True,
        },
    ]

    # Restore = resubmitting the generated text.
    edit("key_point", "kp-2", "text", "Nächste Schritte definiert")
    ov = client.get(f"/v1/recordings/{rec_id}/timeline").json()["overview"]
    assert ov["highlights"] == ["Budget: 10k beschlossen", "Nächste Schritte definiert"]


def test_chapter_and_topic_edits_overlay(client: TestClient) -> None:
    """Chapter title/summary and topic title/one-liner edits overlay the
    generated values at read time, exposing original_* for reset."""
    r = client.post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"simulate_live": "true"},
    )
    rec_id = r.json()["recording_id"]
    wait_done(client, rec_id)

    topic = client.get(f"/v1/recordings/{rec_id}/timeline").json()["topics"][0]
    chapter = topic["chapters"][0]

    for target_type, target_id, field, value in [
        ("topic", topic["id"], "title", "Mein Thema"),
        ("topic", topic["id"], "one_liner", "Meine Kurzfassung"),
        ("chapter", chapter["id"], "title", "Mein Kapitel"),
        ("chapter", chapter["id"], "summary", "Meine Kapitelzusammenfassung"),
    ]:
        assert (
            client.post(
                f"/v1/recordings/{rec_id}/edits",
                json={
                    "target_type": target_type,
                    "target_id": target_id,
                    "field": field,
                    "value": value,
                },
            ).status_code
            == 200
        )

    got = client.get(f"/v1/recordings/{rec_id}/timeline").json()["topics"][0]
    assert got["title"] == "Mein Thema"
    assert got["original_title"] == topic["title"]
    assert got["one_liner"] == "Meine Kurzfassung"
    assert got["original_one_liner"] == topic["one_liner"]
    ch = got["chapters"][0]
    assert ch["title"] == "Mein Kapitel"
    assert ch["original_title"] == chapter["title"]
    assert ch["summary"] == "Meine Kapitelzusammenfassung"
    assert ch["original_summary"] == chapter["summary"]


def test_overview_edits_refresh_search_embedding(client: TestClient) -> None:
    """Editing the overview re-embeds the overlaid text (artifact untouched),
    so semantic search follows what the user sees."""
    r = client.post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"simulate_live": "true"},
    )
    rec_id = r.json()["recording_id"]
    wait_done(client, rec_id)

    semantic = [
        g for g in client.get("/v1/search?q=kostenplanung").json()["results"] if g.get("semantic")
    ]
    assert [g["recording"]["id"] for g in semantic] == [rec_id]

    assert (
        client.post(
            f"/v1/recordings/{rec_id}/edits",
            json={
                "target_type": "overview",
                "target_id": rec_id,
                "field": "summary",
                "value": "Planung des nächsten Urlaubs.",
            },
        ).status_code
        == 200
    )
    wait_done(client, rec_id)  # waits for the enqueued non-force overview job

    results = client.get("/v1/search?q=kostenplanung").json()["results"]
    assert all(not g.get("semantic") for g in results)

    # The published artifact stays purely generated — overlays never leak in.
    artifact = next((client.data_dir / "recordings" / rec_id / "summary").glob("overview.*.json"))
    assert json.loads(artifact.read_text())["summary"] == "Gespräch über Kosten und Budgetplanung."


def test_highlights_roundtrip(client: TestClient) -> None:
    rec_id = client.post("/v1/recordings", json={"live_engine": "mac_batch"}).json()["id"]

    r = client.post(f"/v1/recordings/{rec_id}/highlights", json={"t": 42.5})
    assert r.status_code == 200
    first = r.json()
    assert first["t"] == 42.5
    client.post(f"/v1/recordings/{rec_id}/highlights", json={"t": 7.25})
    assert client.post(f"/v1/recordings/{rec_id}/highlights", json={"t": -1}).status_code == 422

    tl = client.get(f"/v1/recordings/{rec_id}/timeline").json()
    assert [h["t"] for h in tl["highlights"]] == [7.25, 42.5]  # sorted by time

    r = client.delete(f"/v1/recordings/{rec_id}/highlights/{first['id']}")
    assert r.status_code == 200
    assert client.delete(f"/v1/recordings/{rec_id}/highlights/{first['id']}").status_code == 404
    tl = client.get(f"/v1/recordings/{rec_id}/timeline").json()
    assert [h["t"] for h in tl["highlights"]] == [7.25]


def test_imported_highlight_api_is_idempotent_and_propagates_client_id(
    client: TestClient,
) -> None:
    rec_id = client.post("/v1/recordings", json={"live_engine": "none"}).json()["id"]
    client_id = "ph-" + "a" * 64
    events = []
    queue = client.app.state.events.subscribe()
    try:
        first = client.post(
            f"/v1/recordings/{rec_id}/highlights",
            json={"t": 1.2345, "client_highlight_id": client_id},
        )
        retried = client.post(
            f"/v1/recordings/{rec_id}/highlights",
            json={"t": 1.235, "client_highlight_id": client_id},
        )
        while not queue.empty():
            events.append(queue.get_nowait())
    finally:
        client.app.state.events.unsubscribe(queue)

    assert first.status_code == retried.status_code == 200
    assert first.json() == retried.json()
    assert first.json()["t"] == 1.235
    assert first.json()["client_highlight_id"] == client_id
    timeline = client.get(f"/v1/recordings/{rec_id}/timeline").json()
    assert timeline["highlights"] == [
        {"id": first.json()["id"], "t": 1.235, "client_highlight_id": client_id}
    ]
    assert [event["type"] for event in events] == ["highlight"]

    conflict = client.post(
        f"/v1/recordings/{rec_id}/highlights",
        json={"t": 2, "client_highlight_id": client_id},
    )
    assert conflict.status_code == 409
    assert (
        client.get(f"/v1/recordings/{rec_id}/timeline").json()["highlights"]
        == timeline["highlights"]
    )


def test_imported_highlight_delete_and_update_api_are_idempotent(client: TestClient) -> None:
    rec_id = client.post("/v1/recordings", json={"live_engine": "none"}).json()["id"]
    client_id = "ph-" + "b" * 64
    created = client.post(
        f"/v1/recordings/{rec_id}/highlights",
        json={"t": 1, "client_highlight_id": client_id},
    ).json()

    updated = client.put(
        f"/v1/recordings/{rec_id}/highlights/{client_id}",
        json={"expected_t": 1, "t": 2.0004},
    )
    retried = client.put(
        f"/v1/recordings/{rec_id}/highlights/{client_id}",
        json={"expected_t": 1, "t": 2},
    )
    stale = client.put(
        f"/v1/recordings/{rec_id}/highlights/{client_id}",
        json={"expected_t": 1, "t": 3},
    )

    assert updated.status_code == retried.status_code == 200
    assert updated.json() == retried.json() == {**created, "t": 2.0}
    assert stale.status_code == 409
    assert client.delete(f"/v1/recordings/{rec_id}/highlights/{client_id}").status_code == 200
    repeated_delete = client.delete(f"/v1/recordings/{rec_id}/highlights/{client_id}")
    assert repeated_delete.status_code == 200
    assert repeated_delete.json() == {"deleted": client_id}


@pytest.mark.parametrize(
    "client_id",
    ["ph-short", "ph-" + "A" * 64, "x-" + "a" * 64, "ph-" + "g" * 64],
)
def test_highlight_api_rejects_invalid_client_ids(client: TestClient, client_id: str) -> None:
    rec_id = client.post("/v1/recordings", json={"live_engine": "none"}).json()["id"]

    assert (
        client.post(
            f"/v1/recordings/{rec_id}/highlights",
            json={"t": 1, "client_highlight_id": client_id},
        ).status_code
        == 422
    )
    assert (
        client.put(
            f"/v1/recordings/{rec_id}/highlights/{client_id}",
            json={"expected_t": 1, "t": 2},
        ).status_code
        == 422
    )
    assert client.delete(f"/v1/recordings/{rec_id}/highlights/{client_id}").status_code == 422


def test_highlight_mutations_hide_cross_user_recordings(client: TestClient) -> None:
    rec_id = client.post("/v1/recordings", json={"live_engine": "none"}).json()["id"]
    client_id = "ph-" + "c" * 64
    client.post(
        f"/v1/recordings/{rec_id}/highlights",
        json={"t": 1, "client_highlight_id": client_id},
    )
    other_user = as_user("bbb")

    assert (
        client.post(
            f"/v1/recordings/{rec_id}/highlights",
            json={"t": 2, "client_highlight_id": client_id},
            headers=other_user,
        ).status_code
        == 404
    )
    assert (
        client.put(
            f"/v1/recordings/{rec_id}/highlights/{client_id}",
            json={"expected_t": 1, "t": 2},
            headers=other_user,
        ).status_code
        == 404
    )
    assert (
        client.delete(
            f"/v1/recordings/{rec_id}/highlights/{client_id}", headers=other_user
        ).status_code
        == 404
    )


@pytest.mark.parametrize("operation", ["post", "put", "delete"])
async def test_cancelled_highlight_mutation_waits_for_commit_and_publishes_event(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, operation: str
) -> None:
    client_id = "ph-" + "d" * 64
    recording_id = "recording-a"
    paths = RecordingPaths(tmp_path, recording_id)
    store = HighlightStore(paths.highlights, paths.highlights_lock)
    if operation in {"put", "delete"}:
        store.create(1, client_highlight_id=client_id)

    class Database:
        async def get_recording(self, _recording_id: str):
            return SimpleNamespace(user_id=None)

    class Pipeline:
        def paths(self, _recording_id: str) -> RecordingPaths:
            return paths

    events = []
    state = SimpleNamespace(
        db=Database(),
        pipeline=Pipeline(),
        events=SimpleNamespace(publish=events.append),
    )
    request = SimpleNamespace(app=SimpleNamespace(state=state))
    user = UserCtx(user_id=None, is_admin=True)
    started = threading.Event()
    release = threading.Event()
    committed = threading.Event()
    method_name = {"post": "create", "put": "update", "delete": "delete"}[operation]
    original = getattr(HighlightStore, method_name)

    def blocking_mutation(self, *args, **kwargs):
        started.set()
        release.wait(timeout=2)
        result = original(self, *args, **kwargs)
        committed.set()
        return result

    monkeypatch.setattr(HighlightStore, method_name, blocking_mutation)
    if operation == "post":
        coroutine = add_highlight(
            request,
            recording_id,
            HighlightIn(t=1, client_highlight_id=client_id),
            user=user,
        )
    elif operation == "put":
        coroutine = update_highlight(
            request,
            recording_id,
            client_id,
            HighlightUpdateIn(expected_t=1, t=2),
            user=user,
        )
    else:
        coroutine = delete_highlight(request, recording_id, client_id, user=user)

    task = asyncio.create_task(coroutine)
    assert await asyncio.to_thread(started.wait, 1)
    task.cancel()
    await asyncio.sleep(0)
    returned_before_worker = task.done()
    release.set()
    with pytest.raises(asyncio.CancelledError):
        await task
    assert await asyncio.to_thread(committed.wait, 1)

    assert not returned_before_worker
    assert events == [{"type": "highlight", "recording_id": recording_id}]


def test_speaker_color_roundtrip(client: TestClient) -> None:
    rec_id = client.post("/v1/recordings", json={"live_engine": "mac_batch"}).json()["id"]
    client.put(
        f"/v1/recordings/{rec_id}/audio",
        content=wav_bytes(),
        headers={"X-Upload-Complete": "true"},
    )
    wait_done(client, rec_id)
    client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={"target_type": "speaker", "target_id": "SPEAKER_00", "field": "name", "value": "Ida"},
    )
    speaker = client.get("/v1/speakers").json()["speakers"][0]
    assert speaker["color"] is None

    r = client.put(f"/v1/speakers/{speaker['id']}", json={"color": "#3D9FE8"})
    assert r.status_code == 200 and r.json()["color"] == "#3D9FE8"
    assert client.put(f"/v1/speakers/{speaker['id']}", json={"color": "blue"}).status_code == 422

    # Color travels with every speaker payload the app reads.
    tl = client.get(f"/v1/recordings/{rec_id}/timeline").json()
    by_label = {s["label"]: s for s in tl["speakers"]}
    assert by_label["SPEAKER_00"]["color"] == "#3D9FE8"
    listed = client.get("/v1/recordings").json()["recordings"][0]
    assert listed["speakers"][0]["color"] == "#3D9FE8"

    # Color-only update must not touch the name.
    assert client.get("/v1/speakers").json()["speakers"][0]["name"] == "Ida"


def test_folders_roundtrip(client: TestClient) -> None:
    rec_id = client.post("/v1/recordings", json={"live_engine": "mac_batch"}).json()["id"]

    r = client.post("/v1/folders", json={"name": "Meetings"})
    assert r.status_code == 200
    folder = r.json()
    assert client.post("/v1/folders", json={"name": "  "}).status_code == 422

    # Assign via the edits channel (same path the app + outbox use).
    r = client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "recording",
            "target_id": rec_id,
            "field": "folder",
            "value": folder["id"],
        },
    )
    assert r.status_code == 200
    row = client.get("/v1/recordings").json()["recordings"][0]
    assert row["folder_id"] == folder["id"] and row["folder"] == "Meetings"
    assert client.get("/v1/folders").json()["folders"][0]["recordings"] == 1

    # Unknown folder rejected; empty value clears.
    r = client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "recording",
            "target_id": rec_id,
            "field": "folder",
            "value": "fo-nope",
        },
    )
    assert r.status_code == 404

    assert client.put(f"/v1/folders/{folder['id']}", json={"name": "Work"}).status_code == 200
    row = client.get("/v1/recordings").json()["recordings"][0]
    assert row["folder"] == "Work"

    # Deleting the folder unassigns the recording.
    assert client.delete(f"/v1/folders/{folder['id']}").status_code == 200
    row = client.get("/v1/recordings").json()["recordings"][0]
    assert row["folder_id"] is None and row["folder"] is None


def test_folder_icons(client: TestClient) -> None:
    rec_id = client.post("/v1/recordings", json={"live_engine": "mac_batch"}).json()["id"]
    folder = client.post("/v1/folders", json={"name": "Ideen", "icon": "lightbulb"}).json()
    assert folder["icon"] == "lightbulb"

    r = client.put(f"/v1/folders/{folder['id']}", json={"icon": "briefcase"})
    assert r.status_code == 200 and r.json()["icon"] == "briefcase"
    assert r.json()["name"] == "Ideen"  # icon-only update keeps the name
    assert client.put(f"/v1/folders/{folder['id']}", json={"icon": "  "}).status_code == 422

    client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "recording",
            "target_id": rec_id,
            "field": "folder",
            "value": folder["id"],
        },
    )
    row = client.get("/v1/recordings").json()["recordings"][0]
    assert row["folder_icon"] == "briefcase"
    assert client.get("/v1/folders").json()["folders"][0]["icon"] == "briefcase"


def mp3_bytes(tmp_path: Path) -> bytes:
    target = tmp_path / "upload.mp3"
    wav = tmp_path / "source.wav"
    write_test_wav(wav, 2.0)
    subprocess.run(
        ["ffmpeg", "-y", "-loglevel", "error", "-i", str(wav), str(target)],
        check=True,
    )
    return target.read_bytes()


def test_foreign_bytes_uploaded_as_m4a_are_normalized(client: TestClient, tmp_path: Path) -> None:
    """MP3 (or any non-MP4) bytes landing in the m4a slot played as silence on
    the device — the server must normalize them into a real container."""
    from limitlesser.audio import is_mp4_container

    rec_id = client.post("/v1/recordings", json={"live_engine": "none"}).json()["id"]
    r = client.put(
        f"/v1/recordings/{rec_id}/audio",
        content=mp3_bytes(tmp_path),
        headers={"Content-Type": "audio/mpeg", "X-Upload-Complete": "true"},
    )
    assert r.status_code == 200
    stored = client.data_dir / "recordings" / rec_id / "audio" / "recording.m4a"
    assert is_mp4_container(stored)
    assert 1.0 < probe_duration(stored) < 3.0
    wait_done(client, rec_id)


def test_undecodable_upload_is_refused(client: TestClient) -> None:
    rec_id = client.post("/v1/recordings", json={"live_engine": "none"}).json()["id"]
    r = client.put(
        f"/v1/recordings/{rec_id}/audio",
        content=b"definitely not audio",
        headers={"Content-Type": "application/octet-stream", "X-Upload-Complete": "true"},
    )
    assert r.status_code == 422
    # nothing was enqueued: the recording still awaits a usable upload
    assert client.get(f"/v1/recordings/{rec_id}").json()["stages"] == []


def test_upload_offset_beyond_size_is_refused(client: TestClient) -> None:
    """A gap before the write would be zero-filled — silently corrupt audio."""
    rec_id = client.post("/v1/recordings", json={"live_engine": "none"}).json()["id"]
    r = client.put(f"/v1/recordings/{rec_id}/audio?offset=100", content=b"abc")
    assert r.status_code == 416


def test_ingest_normalizes_to_real_m4a(client: TestClient, tmp_path: Path) -> None:
    from limitlesser.audio import is_mp4_container

    r = client.post(
        "/v1/ingest",
        files={"file": ("t.mp3", io.BytesIO(mp3_bytes(tmp_path)), "audio/mpeg")},
        data={"simulate_live": "false"},
    )
    rec_id = r.json()["recording_id"]
    stored = client.data_dir / "recordings" / rec_id / "audio" / "recording.m4a"
    # The response must not wait for a full transcode: the raw upload is
    # stored as-is and the transcode job normalizes it.
    assert stored.exists()
    wait_done(client, rec_id)
    assert is_mp4_container(stored)


def test_ingest_refuses_undecodable_audio(client: TestClient) -> None:
    before = len(client.get("/v1/recordings").json()["recordings"])
    r = client.post(
        "/v1/ingest",
        files={"file": ("t.bin", io.BytesIO(b"junk"), "application/octet-stream")},
        data={"simulate_live": "false"},
    )
    assert r.status_code == 422
    # no ghost recording row survives the failed ingest
    assert len(client.get("/v1/recordings").json()["recordings"]) == before


def _record(client: TestClient, headers: dict | None = None) -> str:
    h = headers or {}
    r = client.post(
        "/v1/recordings", json={"language_hint": "de", "live_engine": "mac_batch"}, headers=h
    )
    rec_id = r.json()["id"]
    client.put(
        f"/v1/recordings/{rec_id}/audio",
        content=wav_bytes(),
        headers={"X-Upload-Complete": "true", **h},
    )
    deadline = time.monotonic() + 15.0
    while time.monotonic() < deadline:
        states = {
            s["stage"]: s["state"]
            for s in client.get(f"/v1/recordings/{rec_id}", headers=h).json()["stages"]
        }
        if states and all(v == "done" for v in states.values()):
            return rec_id
        time.sleep(0.1)
    raise TimeoutError(f"recording {rec_id} did not finish processing")


def _voices(client: TestClient, rec_id: str) -> dict:
    return {
        s["label"]: s for s in client.get(f"/v1/recordings/{rec_id}/speakers").json()["speakers"]
    }


def test_segment_speaker_overlay_survives_regenerated_merge(client: TestClient) -> None:
    rec_id = _record(client)
    segs = client.get(f"/v1/recordings/{rec_id}/timeline").json()["merged_segments"]
    target = segs[-1]
    r = client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "segment",
            "target_id": target["id"],
            "field": "speaker",
            "value": "SPEAKER_99",
        },
    )
    assert r.status_code == 200 and r.json()["anchor_t0"] == target["t0"]
    # Regenerate the merged artifact with an extra paragraph in front: ids shift.
    merged_path = client.data_dir / "recordings" / rec_id / "merged" / "final.diarized.json"
    merged = json.loads(merged_path.read_text())
    first = dict(merged["segments"][0])
    first["t0"], first["t1"] = 0.0, 0.01
    merged["segments"] = [first] + merged["segments"]
    for i, s in enumerate(merged["segments"]):
        s["id"] = f"ms-{i:04d}"
    merged_path.write_text(json.dumps(merged))
    segs = client.get(f"/v1/recordings/{rec_id}/timeline").json()["merged_segments"]
    assert sum(s["speaker"] == "SPEAKER_99" for s in segs) == 1
    assert next(s for s in segs if s["speaker"] == "SPEAKER_99")["t0"] == target["t0"]


def test_reject_suggestion_and_propagation(client: TestClient) -> None:
    first = _record(client)
    r = client.post(
        f"/v1/recordings/{first}/edits",
        json={
            "target_type": "speaker",
            "target_id": "SPEAKER_00",
            "field": "name",
            "value": "Alex",
        },
    )
    assert r.status_code == 200
    alex = client.get("/v1/speakers").json()["speakers"][0]
    assert alex["name"] == "Alex" and alex["samples"] == 1
    second = _record(client)
    row = _voices(client, second)["SPEAKER_00"]
    assert row["state"] == "linked" and row["name"] == "Alex" and row["origin"] == "auto"
    r = client.post(
        f"/v1/recordings/{second}/edits",
        json={
            "target_type": "speaker",
            "target_id": "SPEAKER_00",
            "field": "reject",
            "value": alex["id"],
        },
    )
    assert r.status_code == 200
    wait_done(client, second)  # the relabel job queued by the rejection
    row = _voices(client, second)["SPEAKER_00"]
    assert row["state"] == "unassigned" and row["suggested_speaker_id"] is None
    r = client.post(
        f"/v1/recordings/{second}/edits",
        json={
            "target_type": "speaker",
            "target_id": "SPEAKER_00",
            "field": "reject",
            "value": "sp-nope",
        },
    )
    assert r.status_code == 404


def test_other_users_speaker_cannot_be_rejected(client: TestClient) -> None:
    mine_rec = _record(client)
    client.post(
        f"/v1/recordings/{mine_rec}/edits",
        json={
            "target_type": "speaker",
            "target_id": "SPEAKER_00",
            "field": "name",
            "value": "Mine",
        },
    )
    mine = client.get("/v1/speakers").json()["speakers"][0]["id"]
    other = _record(client, as_user("b"))
    r = client.post(
        f"/v1/recordings/{other}/edits",
        headers=as_user("b"),
        json={
            "target_type": "speaker",
            "target_id": "SPEAKER_00",
            "field": "reject",
            "value": mine,
        },
    )
    assert r.status_code == 404


def test_paragraph_reassignment_teaches_the_voice(client: TestClient) -> None:
    """Handing a paragraph to a new person creates a sample from that span,
    and the relabel it triggers recognises the paragraph's voice."""
    rec_id = _record(client)
    segs = client.get(f"/v1/recordings/{rec_id}/timeline").json()["merged_segments"]
    seg = segs[0]
    assert seg["speaker"] == "SPEAKER_00"
    client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "speaker",
            "target_id": "manual-dana1234",
            "field": "new_name",
            "value": "Dana",
        },
    )
    r = client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "segment",
            "target_id": seg["id"],
            "field": "speaker",
            "value": "manual-dana1234",
        },
    )
    assert r.status_code == 200
    dana = next(s for s in client.get("/v1/speakers").json()["speakers"] if s["name"] == "Dana")
    assert dana["samples"] == 1
    # The voice's only paragraph now belongs to Dana's manual label: nothing
    # of SPEAKER_00 is left to show, so it is hidden rather than relinked —
    # already when the edit returns, and still once the relabel the new
    # sample queued has run (that relabel must not bring it back).
    assert _voices(client, rec_id)["SPEAKER_00"]["state"] == "empty"
    wait_done(client, rec_id)
    voices = _voices(client, rec_id)
    assert voices["SPEAKER_00"]["state"] == "empty"
    assert voices["manual-dana1234"]["name"] == "Dana"
    assert voices["SPEAKER_01"]["name"] is None and voices["SPEAKER_01"]["state"] == "unassigned"


def test_noise_voice_and_noise_snippet_edits(client: TestClient) -> None:
    rec_id = _record(client)
    voices = _voices(client, rec_id)
    assert voices["SPEAKER_00"]["state"] == "unassigned" and voices["SPEAKER_00"]["paragraphs"] == 1
    assert voices["SPEAKER_00"]["suspect_noise"] is False
    r = client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={"target_type": "speaker", "target_id": "SPEAKER_00", "field": "noise", "value": "1"},
    )
    assert r.status_code == 200
    assert _voices(client, rec_id)["SPEAKER_00"]["state"] == "noise"
    r = client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={"target_type": "speaker", "target_id": "SPEAKER_00", "field": "noise", "value": "0"},
    )
    assert r.status_code == 200
    wait_done(client, rec_id)
    assert _voices(client, rec_id)["SPEAKER_00"]["state"] == "unassigned"
    r = client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "speaker",
            "target_id": "SPEAKER_00",
            "field": "noise_kept",
            "value": "1",
        },
    )
    assert r.status_code == 200 and _voices(client, rec_id)["SPEAKER_00"]["noise_kept"] == 1

    segs = client.get(f"/v1/recordings/{rec_id}/timeline").json()["merged_segments"]
    seg = next(s for s in segs if s["speaker"] == "SPEAKER_01")
    before = _voices(client, rec_id)["SPEAKER_01"]["duration_s"]
    r = client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "segment",
            "target_id": seg["id"],
            "field": "speaker",
            "value": "noise",
        },
    )
    assert r.status_code == 200
    segs = client.get(f"/v1/recordings/{rec_id}/timeline").json()["merged_segments"]
    got = next(s for s in segs if s["id"] == seg["id"])
    assert got["speaker"] == "noise" and got["original_speaker"] == "SPEAKER_01"
    assert _voices(client, rec_id)["SPEAKER_01"]["duration_s"] < before
    # Giving the paragraph back to its voice restores the windows.
    r = client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "segment",
            "target_id": seg["id"],
            "field": "speaker",
            "value": "SPEAKER_01",
        },
    )
    assert r.status_code == 200
    assert _voices(client, rec_id)["SPEAKER_01"]["duration_s"] == before


def test_silencing_the_last_paragraph_hides_the_voice_and_reset_revives_it(
    client: TestClient,
) -> None:
    rec_id = _record(client)
    segs = client.get(f"/v1/recordings/{rec_id}/timeline").json()["merged_segments"]
    only = [s for s in segs if s["speaker"] == "SPEAKER_01"]
    assert len(only) == 1
    r = client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "segment",
            "target_id": only[0]["id"],
            "field": "speaker",
            "value": "noise",
        },
    )
    assert r.status_code == 200
    voices = _voices(client, rec_id)
    assert (
        voices["SPEAKER_01"]["state"] == "empty" and voices["SPEAKER_00"]["state"] == "unassigned"
    )
    r = client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "segment",
            "target_id": only[0]["id"],
            "field": "speaker",
            "value": "SPEAKER_01",
        },
    )
    assert r.status_code == 200
    wait_done(client, rec_id)
    assert _voices(client, rec_id)["SPEAKER_01"]["state"] == "unassigned"


def test_retry_processing_requeues_only_failed_jobs(client: TestClient, monkeypatch) -> None:
    rec_id = client.post("/v1/recordings", json={}).json()["id"]
    calls = []

    async def jobs(_rec_id):
        return [
            SimpleNamespace(id=1, stage="final_asr", state="done", params={}),
            SimpleNamespace(id=2, stage="polish", state="failed", params={}),
            SimpleNamespace(id=3, stage="summarize_final", state="failed", params={"force": True}),
        ]

    async def retry(recording_id, stage, params):
        calls.append((recording_id, stage, params))

    monkeypatch.setattr(client.app.state.db, "jobs_for_recording", jobs)
    monkeypatch.setattr(client.app.state.queue, "enqueue", retry)
    response = client.post(f"/v1/recordings/{rec_id}/retry")
    assert response.status_code == 200
    assert response.json()["stages"] == ["polish", "summarize_final"]
    assert calls == [(rec_id, "polish", {}), (rec_id, "summarize_final", {"force": True})]


def test_retry_processing_clears_recording_error_before_returning(client: TestClient) -> None:
    rec_id = client.post("/v1/recordings", json={}).json()["id"]

    async def prepare_failed_recording():
        # Keep the worker stopped so the API must publish processing itself,
        # before a retried handler can finish and reconcile the status.
        await client.app.state.queue.stop()
        db = client.app.state.db
        done_id = await db.upsert_job(rec_id, "merge")
        await db.finish_job(done_id, "done")
        failed_id = await db.upsert_job(rec_id, "summarize_final", {"force": True})
        await db.finish_job(failed_id, "failed", error="ReadTimeout")
        await db.upsert_job(rec_id, "overview")
        await db.set_recording_status(rec_id, "error")

    client.portal.call(prepare_failed_recording)

    response = client.post(f"/v1/recordings/{rec_id}/retry")

    assert response.status_code == 200
    assert response.json()["stages"] == ["summarize_final"]
    assert client.get(f"/v1/recordings/{rec_id}").json()["status"] == "processing"
    jobs = client.portal.call(client.app.state.db.jobs_for_recording, rec_id)
    jobs = {job.stage: job for job in jobs}
    assert jobs["merge"].state == "done"
    assert jobs["summarize_final"].state == "pending"
    assert jobs["summarize_final"].params == {"force": True}
