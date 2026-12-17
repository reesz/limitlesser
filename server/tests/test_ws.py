"""WebSocket protocol tests: session (mac + on-device) and global events."""

import asyncio
import io
import json
from datetime import datetime

import pytest
from starlette.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from conftest import as_user
from fakes import write_test_wav


def recv_until(ws, frame_type: str, limit: int = 50) -> dict:
    """Next frame of the given type, skipping interleaved job/progress frames."""
    for _ in range(limit):
        frame = ws.receive_json()
        if frame["type"] == frame_type:
            return frame
    raise AssertionError(f"no {frame_type} frame within {limit} frames")


def test_session_mac_stream_flow(client: TestClient) -> None:
    rec_id = client.post("/v1/recordings", json={"live_engine": "mac_stream"}).json()["id"]

    with client.websocket_connect(f"/v1/recordings/{rec_id}/session") as ws:
        ws.send_json({"type": "start", "live_engine": "mac_stream", "language_hint": "de"})
        ws.send_bytes(b"\x00\x00" * 8000)
        frame = ws.receive_json()
        assert frame["type"] == "live_segment"
        assert frame["segment"]["final"] is False

        ws.send_bytes(b"\x00\x00" * 8000)
        assert ws.receive_json()["segment"]["final"] is False

        ws.send_json({"type": "stop"})
        final = recv_until(ws, "live_segment")
        assert final["segment"]["final"] is True
        recv_until(ws, "stopped")

    live_dir = client.data_dir / "recordings" / rec_id / "live"
    files = list(live_dir.glob("*.jsonl"))
    assert files
    lines = [json.loads(line) for line in files[0].read_text().splitlines()]
    assert all(s["final"] for s in lines)


def test_pause_flushes_mac_text_and_resume_continues_the_audio_timeline(
    client: TestClient, monkeypatch
) -> None:
    from unittest.mock import AsyncMock

    rec_id = client.post("/v1/recordings", json={"live_engine": "mac_batch"}).json()["id"]
    finalize = AsyncMock()
    monkeypatch.setattr(client.app.state.pipeline, "live_finalized", finalize)
    with client.websocket_connect(f"/v1/recordings/{rec_id}/session") as ws:
        ws.send_json({"type": "start", "live_engine": "mac_batch"})
        ws.send_bytes(b"\x00\x00" * 32000)
        first = recv_until(ws, "live_segment")["segment"]
        ws.send_json({"type": "pause"})
        frame = ws.receive_json()
        assert frame["type"] == "live_segment"
        assert frame["segment"]["final"]
        recv_until(ws, "stopped")
    finalize.assert_not_awaited()

    with client.websocket_connect(f"/v1/recordings/{rec_id}/session") as ws:
        ws.send_json({"type": "start", "live_engine": "mac_batch", "part": 1, "offset_s": 2.0})
        ws.send_bytes(b"\x00\x00" * 32000)
        second = recv_until(ws, "live_segment")["segment"]
        assert second["id"] != first["id"]
        assert second["t0"] == 2.0
        ws.send_json({"type": "stop"})
        final = recv_until(ws, "live_segment")["segment"]
        assert final["id"] == second["id"]
        assert final["t1"] == 3.8
        recv_until(ws, "stopped")
    finalize.assert_awaited_once_with(rec_id)
    saved = client.data_dir / "recordings" / rec_id / "live" / "mac_batch.jsonl"
    segments = [json.loads(line) for line in saved.read_text().splitlines()]
    assert [s["t0"] for s in segments] == [0, 2]
    assert [s["id"] for s in segments] == [first["id"], second["id"]]


def test_session_on_device_flow(client: TestClient) -> None:
    rec_id = client.post("/v1/recordings", json={"live_engine": "on_device"}).json()["id"]

    def seg(i: int, final: bool = True) -> dict:
        return {
            "id": f"ls-{i:04d}",
            "t0": i * 2.0,
            "t1": i * 2.0 + 1.5,
            "text": f"satz {i}",
            "final": final,
            "engine": "on_device:de-DE",
            "ts": datetime.now().isoformat(timespec="seconds"),
        }

    with client.websocket_connect(f"/v1/recordings/{rec_id}/session") as ws:
        ws.send_json({"type": "start", "live_engine": "on_device", "language_hint": "de"})
        ws.send_json({"type": "live_segment", "segment": seg(0)})
        ws.send_json({"type": "live_segment", "segment": seg(1)})
        ws.send_json(
            {"type": "live_segment", "segment": seg(2, final=False)}
        )  # volatile: not stored
        ws.send_json({"type": "stop"})
        recv_until(ws, "stopped")

    live_file = client.data_dir / "recordings" / rec_id / "live" / "on_device.jsonl"
    lines = [json.loads(line) for line in live_file.read_text().splitlines()]
    assert [s["id"] for s in lines] == ["ls-0000", "ls-0001"]


def test_events_ws_streams_job_updates(client: TestClient) -> None:
    with client.websocket_connect("/v1/events") as ws:
        r = client.post(
            "/v1/ingest",
            files={"file": ("t.wav", io.BytesIO(_wav_bytes()), "audio/wav")},
            data={"simulate_live": "false"},
        )
        rec_id = r.json()["recording_id"]

        seen_done = set()
        for _ in range(100):
            event = ws.receive_json()
            if event.get("type") == "job" and event.get("recording_id") == rec_id:
                if event["state"] == "done":
                    seen_done.add(event["stage"])
                if "summarize_final" in seen_done:
                    break
        assert {"transcode", "final_asr", "diarize", "merge", "summarize_final"} <= seen_done


def test_events_ws_requires_auth_and_filters(client: TestClient) -> None:
    # unauthenticated remote upgrade is refused (server closes before accept)
    with (
        pytest.raises(WebSocketDisconnect) as exc_info,
        client.websocket_connect("/v1/events", headers={"Authorization": ""}),
    ):
        pass
    assert exc_info.value.code == 4401

    r = client.post("/v1/recordings", json={"language_hint": "de", "live_engine": "mac_batch"})
    rec_id = r.json()["id"]

    with (
        client.websocket_connect("/v1/events") as ws_a,
        client.websocket_connect("/v1/events", headers=as_user("bbb")) as ws_b,
    ):
        client.post(
            f"/v1/recordings/{rec_id}/edits",
            json={"target_type": "recording", "target_id": rec_id, "field": "title", "value": "T"},
        )
        event = ws_a.receive_json()
        assert event["recording_id"] == rec_id
        # B must not receive it: send a folder ping B *does* get, and assert
        # it's the first thing B sees (the edit event never arrived).
        client.post("/v1/folders", json={"name": "ping"}, headers=as_user("bbb"))
        assert ws_b.receive_json()["type"] == "folders"


def test_session_ws_foreign_recording_refused(client: TestClient) -> None:
    r = client.post("/v1/recordings", json={"language_hint": "de", "live_engine": "mac_batch"})
    rec_id = r.json()["id"]
    with (
        pytest.raises(WebSocketDisconnect) as exc_info,
        client.websocket_connect(f"/v1/recordings/{rec_id}/session", headers=as_user("bbb")),
    ):
        pass
    assert exc_info.value.code == 4404


async def test_events_ws_unsubscribes_after_broken_send(client: TestClient) -> None:
    """forward() can die on its own (send_json raising RuntimeError when the
    client vanished mid-delivery) before the receive loop ever notices —
    reproduce that ordering directly against the handler and assert the
    subscriber count still returns to baseline (no leaked queue)."""
    from limitlesser.api.session_ws import events_ws

    app = client.app
    events = app.state.events
    baseline = len(events._subs)

    class BrokenWebSocket:
        def __init__(self) -> None:
            self.app = app
            self.headers = {"authorization": "Bearer llk_test-user-broken0000000"}
            self.client = None
            self._published = False

        async def accept(self) -> None:
            pass

        async def send_json(self, data) -> None:
            raise RuntimeError("client vanished mid-delivery")

        async def receive_text(self) -> str:
            if not self._published:
                self._published = True
                # publish a global event so forward() has something to
                # deliver, then yield long enough for it to run send_json
                # (and die) before we raise the disconnect below.
                events.publish({"type": "folders"})
                await asyncio.sleep(0.05)
            raise WebSocketDisconnect(code=1000)

    await events_ws(BrokenWebSocket())

    assert len(events._subs) == baseline


def _wav_bytes() -> bytes:
    import tempfile
    from pathlib import Path

    with tempfile.TemporaryDirectory() as d:
        p = Path(d) / "x.wav"
        write_test_wav(p)
        return p.read_bytes()
