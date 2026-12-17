import time

import httpx
import pytest

from limitlesser.config import Settings


def registration():
    return {"activity_id": "test-activity", "token": "ab" * 32, "environment": "sandbox"}


def test_registration_is_owned_and_validated(client):
    rec = client.post("/v1/recordings", json={}).json()["id"]
    url = f"/v1/recordings/{rec}/live-activity"
    assert client.post(url, json=registration()).status_code == 200
    assert (
        client.post(
            url, json=registration(), headers={"Authorization": "Bearer llk_test-user-bbbbbbbbbbbb"}
        ).status_code
        == 404
    )
    assert client.post(url, json={**registration(), "token": "invalid"}).status_code == 422


def test_content_state_tracks_parallel_stages_and_terminal_states():
    from limitlesser.live_activity import content_state

    timeline = {
        "recording": {"title": "Example", "duration_s": 123, "status": "processing"},
        "topics": [{"chapters": [{"title": "Chapter"}]}],
        "stages": [
            {"stage": "transcode", "state": "done"},
            {"stage": "final_asr", "state": "running"},
            {"stage": "diarize", "state": "blocked"},
        ],
    }
    state = content_state(timeline)
    assert state["phase"] == "processing"
    assert state["durationSeconds"] == 123
    assert state["chapterCount"] == 1
    assert len(state["stages"]) == 3
    timeline["recording"]["status"] = "ready"
    assert content_state(timeline)["phase"] == "completed"
    timeline["recording"]["status"] = "failed"
    assert content_state(timeline)["phase"] == "failed"


@pytest.mark.asyncio
async def test_delivery_retries_deduplicates_and_ends(tmp_path):
    from limitlesser.db import Database
    from limitlesser.live_activity import LiveActivityService

    db = await Database.open(tmp_path / "test.db")
    timeline = {
        "recording": {"title": "Example", "status": "processing"},
        "topics": [],
        "stages": [{"stage": "transcode", "state": "running"}],
    }

    class Pipeline:
        async def timeline(self, rec_id):
            return timeline

    calls = []
    status = 503

    async def send(token, environment, payload, **kwargs):
        calls.append(payload)
        return httpx.Response(status)

    service = LiveActivityService(db, Pipeline(), Settings(data_dir=tmp_path))
    service.send = send
    await service.register("rec", **registration())
    await service.deliver()
    assert len(calls) == 1
    await service.deliver()
    assert len(calls) == 1  # backoff
    await db._conn.execute("UPDATE live_activities SET retry_at=0")
    await db._conn.commit()
    status = 200
    await service.deliver()
    assert len(calls) == 2
    await service.deliver()
    assert len(calls) == 2  # unchanged content
    timeline["recording"]["status"] = "ready"
    await service.deliver()
    assert calls[-1]["aps"]["event"] == "end"
    assert calls[-1]["aps"]["dismissal-date"] > time.time()
    assert not await service.subscriptions()
    await service.close()


@pytest.mark.asyncio
async def test_rotation_survives_restart_and_invalid_token_is_removed(tmp_path):
    from limitlesser.db import Database
    from limitlesser.live_activity import LiveActivityService

    db = await Database.open(tmp_path / "test.db")

    class Pipeline:
        async def timeline(self, rec_id):
            return {"recording": {"status": "processing"}, "topics": [], "stages": []}

    settings = Settings(data_dir=tmp_path)
    first = LiveActivityService(db, Pipeline(), settings)
    await first.register("rec", **registration())
    await first.register("rec", **{**registration(), "token": "cd" * 32})
    await first.close()
    second = LiveActivityService(db, Pipeline(), settings)
    rows = await second.subscriptions()
    assert len(rows) == 1 and rows[0]["token"] == "cd" * 32

    async def send(*args, **kwargs):
        return httpx.Response(410)

    second.send = send
    await second.deliver()
    assert not await second.subscriptions()
    await second.close()


@pytest.mark.asyncio
async def test_long_stage_refreshes_staleness_and_recording_does_not_push(tmp_path):
    from limitlesser.db import Database
    from limitlesser.live_activity import LiveActivityService

    db = await Database.open(tmp_path / "test.db")
    timeline = {"recording": {"status": "recording"}, "topics": [], "stages": []}

    class Pipeline:
        async def timeline(self, rec_id):
            return timeline

    calls = []

    async def send(*args, **kwargs):
        calls.append(args[-1])
        return httpx.Response(200)

    service = LiveActivityService(db, Pipeline(), Settings(data_dir=tmp_path))
    service.send = send
    await service.register("rec", **registration())
    await service.deliver()
    assert calls == []
    timeline["recording"]["status"] = "processing"
    await service.deliver()
    await db._conn.execute("UPDATE live_activities SET last_timestamp=?", (int(time.time()) - 130,))
    await db._conn.commit()
    await service.deliver()
    assert len(calls) == 2
    assert calls[-1]["aps"]["stale-date"] > time.time()
    await service.close()


@pytest.mark.asyncio
async def test_apns_request_uses_signed_jwt_and_activity_topic(tmp_path):
    import jwt
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric import ec

    from limitlesser.db import Database
    from limitlesser.live_activity import LiveActivityService

    key = ec.generate_private_key(ec.SECP256R1())
    key_path = tmp_path / "test.p8"
    key_path.write_bytes(
        key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
    )
    settings = Settings(
        data_dir=tmp_path, apns_key_path=key_path, apns_key_id="TESTKEY", apns_team_id="TESTTEAM"
    )
    db = await Database.open(tmp_path / "db")
    service = LiveActivityService(db, None, settings)

    def handler(request):
        assert request.url.host == "api.sandbox.push.apple.com"
        assert request.headers["apns-topic"] == "org.example.limitlesser.push-type.liveactivity"
        assert request.headers["apns-push-type"] == "liveactivity"
        assert request.headers["apns-priority"] == "10"
        token = request.headers["authorization"].removeprefix("bearer ")
        assert jwt.decode(token, key.public_key(), algorithms=["ES256"])["iss"] == "TESTTEAM"
        assert jwt.get_unverified_header(token)["kid"] == "TESTKEY"
        return httpx.Response(200)

    service.client = httpx.AsyncClient(transport=httpx.MockTransport(handler))
    response = await service.send("ab" * 32, "sandbox", {"aps": {"event": "update"}})
    assert response.status_code == 200
    await service.close()


def test_unknown_duration_is_not_reported_as_zero():
    from limitlesser.live_activity import content_state

    state = content_state({"recording": {"status": "processing"}, "stages": []})
    assert state["durationSeconds"] is None


@pytest.mark.asyncio
async def test_stage_changes_and_completion_are_urgent_but_heartbeats_are_not(tmp_path):
    from limitlesser.db import Database
    from limitlesser.live_activity import LiveActivityService

    db = await Database.open(tmp_path / "priority.db")
    timeline = {
        "recording": {"status": "processing"},
        "topics": [],
        "stages": [{"stage": "transcode", "state": "running"}],
    }

    class Pipeline:
        async def timeline(self, rec_id):
            return timeline

    sent = []

    async def send(token, environment, payload, *, priority=5):
        sent.append((payload["aps"]["event"], priority))
        return httpx.Response(200)

    service = LiveActivityService(db, Pipeline(), Settings(data_dir=tmp_path))
    service.send = send
    await service.register("rec", **registration())
    await service.deliver()
    await db._conn.execute("UPDATE live_activities SET last_timestamp=?", (int(time.time()) - 130,))
    await db._conn.commit()
    await service.deliver()
    timeline["stages"][0]["state"] = "done"
    await service.deliver()
    timeline["recording"]["status"] = "ready"
    await service.deliver()
    assert sent == [("update", 10), ("update", 5), ("update", 10), ("end", 10)]
    await service.close()


def test_stage_estimates_are_optional_totals_and_do_not_tick_push_fingerprints():
    from limitlesser.live_activity import content_state

    timeline = {
        "recording": {"status": "processing"},
        "stages": [
            {"stage": "final_asr", "state": "running", "eta_s": 62.4, "running_s": 10},
            {"stage": "diarize", "state": "pending", "eta_s": None},
            {"stage": "merge", "state": "pending", "eta_s": -1},
            {"stage": "polish", "state": "done", "eta_s": 0},
        ],
    }
    before = content_state(timeline)
    assert before["stages"][0]["estimatedSeconds"] == 63
    assert all("estimatedSeconds" not in s for s in before["stages"][1:])
    timeline["stages"][0]["running_s"] = 30
    assert content_state(timeline) == before
