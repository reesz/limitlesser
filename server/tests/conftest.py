import contextlib
from pathlib import Path

import pytest

import limitlesser.db as dbmod

AUTH_A = {"Authorization": "Bearer llk_test-user-aaaaaaaaaaaa"}


def as_user(name: str) -> dict:
    return {"Authorization": f"Bearer llk_test-user-{name * 12}"}


def local(client):
    """Same app, requests arriving from 127.0.0.1 without a bearer key."""
    from starlette.testclient import TestClient

    lc = TestClient(client.app, client=("127.0.0.1", 50000))
    lc.headers["Authorization"] = ""
    return lc


@pytest.fixture()
def data_dir(tmp_path: Path) -> Path:
    d = tmp_path / "data"
    d.mkdir()
    return d


@pytest.fixture()
def client(tmp_path, monkeypatch):
    """App TestClient with fake engines/LLM and Bonjour disabled."""
    from starlette.testclient import TestClient

    from fakes import TEST_PIPELINE_YAML, FakeAsr, FakeDiarEngine, FakeLiveSession, FakeLlm
    from limitlesser.api.app import create_app
    from limitlesser.config import Settings

    monkeypatch.setattr("limitlesser.stages.final_asr.get_asr_engine", lambda n: FakeAsr())
    monkeypatch.setattr(
        "limitlesser.stages.diarize.get_diarization_engine", lambda n, **kw: FakeDiarEngine()
    )
    monkeypatch.setattr("limitlesser.live.open_live_session", lambda cfg, e: FakeLiveSession())
    monkeypatch.setattr(
        "limitlesser.engines.registry.open_live_session", lambda cfg, e: FakeLiveSession()
    )
    monkeypatch.setattr("limitlesser.api.app.LlmClient", lambda cfg: FakeLlm())
    (tmp_path / "data").mkdir(exist_ok=True)
    (tmp_path / "data" / "pipeline.yaml").write_text(TEST_PIPELINE_YAML)
    app = create_app(Settings(data_dir=tmp_path / "data", bonjour=False))
    with TestClient(app) as c:
        c.headers.update(AUTH_A)
        c.data_dir = tmp_path / "data"
        yield c


@pytest.fixture(autouse=True)
async def _close_leaked_dbs(monkeypatch):
    """Close any Database opened during a test so aiosqlite threads don't
    outlive the event loop (avoids 'Event loop is closed' teardown noise)."""
    opened: list[dbmod.Database] = []
    orig_open = dbmod.Database.open.__func__

    async def tracking_open(cls, path):
        d = await orig_open(cls, path)
        opened.append(d)
        return d

    monkeypatch.setattr(dbmod.Database, "open", classmethod(tracking_open))
    yield
    for d in opened:
        with contextlib.suppress(Exception):
            await d.close()
