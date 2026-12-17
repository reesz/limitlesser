import asyncio
import threading
from pathlib import Path
from types import SimpleNamespace

import pytest

from limitlesser.api.auth import UserCtx
from limitlesser.api.recordings import upload_audio
from limitlesser.paths import RecordingPaths


class _FakeDatabase:
    async def get_recording(self, _recording_id: str):
        return object()


class _FakePipeline:
    def __init__(self, data_dir: Path):
        self.data_dir = data_dir
        self.completed: list[str] = []

    def paths(self, recording_id: str) -> RecordingPaths:
        return RecordingPaths(self.data_dir, recording_id)

    async def audio_uploaded(self, recording_id: str) -> None:
        self.completed.append(recording_id)


class _FakeRequest:
    def __init__(self, state, body: bytes):
        self.app = SimpleNamespace(state=state)
        self.headers = {"content-type": "audio/ogg", "X-Upload-Complete": "true"}
        self._body = body

    async def stream(self):
        yield self._body


async def _wait(event: threading.Event, timeout: float = 1.0) -> bool:
    return await asyncio.to_thread(event.wait, timeout)


async def test_cancelled_final_ogg_upload_keeps_exact_retry_serialized_by_recording(
    tmp_path: Path, monkeypatch
) -> None:
    body = b"OggS deterministic retry body"
    pipeline = _FakePipeline(tmp_path)
    state = SimpleNamespace(
        db=_FakeDatabase(),
        pipeline=pipeline,
        audio_upload_locks={},
    )
    first_started = threading.Event()
    release_first = threading.Event()
    retry_started = threading.Event()
    unrelated_started = threading.Event()
    calls_lock = threading.Lock()
    recording_a_calls = 0

    def blocking_normalizer(source: Path, destination: Path) -> None:
        nonlocal recording_a_calls
        recording_id = source.parents[1].name
        if recording_id == "recording-b":
            unrelated_started.set()
            destination.write_bytes(b"canonical-b")
            return
        with calls_lock:
            recording_a_calls += 1
            call = recording_a_calls
        if call == 1:
            first_started.set()
            release_first.wait(timeout=2)
        else:
            retry_started.set()
        destination.write_bytes(f"canonical-a-{call}".encode())

    monkeypatch.setattr("limitlesser.api.recordings.normalize_to_m4a", blocking_normalizer)
    user = UserCtx(user_id=None, is_admin=True)
    first = asyncio.create_task(upload_audio(_FakeRequest(state, body), "recording-a", user=user))
    assert await _wait(first_started)

    unrelated = asyncio.create_task(
        upload_audio(_FakeRequest(state, body), "recording-b", user=user)
    )
    assert await _wait(unrelated_started), "a different recording must not share the lock"
    assert await unrelated == {"received": len(body)}

    first.cancel()
    await asyncio.sleep(0)
    retry = asyncio.create_task(upload_audio(_FakeRequest(state, body), "recording-a", user=user))
    retry_entered_while_first_running = await _wait(retry_started, timeout=0.2)
    release_first.set()

    with pytest.raises(asyncio.CancelledError):
        await first
    assert await retry == {"received": len(body)}

    assert not retry_entered_while_first_running
    assert retry_started.is_set()
    paths = pipeline.paths("recording-a")
    assert paths.audio_ogg.read_bytes() == body
    assert paths.audio_m4a.read_bytes() == b"canonical-a-2"
    assert pipeline.completed.count("recording-a") == 1
