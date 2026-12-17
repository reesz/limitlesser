"""MCP server tests: tools in-process via fastmcp Client, plus mount regression."""

import json
from pathlib import Path

import pytest
from fastmcp import Client

from conftest import local
from fakes import FakeLlm, write_test_wav
from limitlesser.config import Settings
from limitlesser.db import Database
from limitlesser.mcp.server import StateRef, build_mcp
from limitlesser.models import MergedSegment, MergedTranscript, Provenance
from limitlesser.paths import atomic_write_json
from limitlesser.pipeline import Pipeline, build_handlers
from limitlesser.queue import JobQueue

EXPECTED_TOOLS = {
    "list_recordings",
    "get_recording",
    "get_transcript",
    "list_jobs",
    "get_job",
    "cancel_job",
    "rerun_stage",
    "tail_logs",
    "get_config",
    "set_config",
}


class FakeConfigHolder:
    def __init__(self):
        from fakes import pipeline_config_for_fakes

        self.value = pipeline_config_for_fakes()

    def get(self):
        return self.value

    def put(self, cfg):
        self.value = cfg


@pytest.fixture()
async def state(data_dir: Path):
    db = await Database.open(data_dir / "db.sqlite")
    config = FakeConfigHolder()
    queue = JobQueue(db, build_handlers(), data_dir, config.get, retry_backoff=[0, 0])
    queue.llm = FakeLlm()
    settings = Settings(data_dir=data_dir, bonjour=False)
    pipeline = Pipeline(db, queue, settings)
    ref = StateRef(db=db, queue=queue, pipeline=pipeline, settings=settings, config=config)
    yield ref
    await db.close()


async def test_tools_listed(state: StateRef) -> None:
    async with Client(build_mcp(state)) as c:
        tools = {t.name for t in await c.list_tools()}
    assert tools >= EXPECTED_TOOLS


async def test_recording_tools_roundtrip(state: StateRef, data_dir: Path, monkeypatch) -> None:
    from fakes import FakeAsr, FakeDiarEngine, FakeLiveSession

    monkeypatch.setattr("limitlesser.stages.final_asr.get_asr_engine", lambda n: FakeAsr())
    monkeypatch.setattr(
        "limitlesser.stages.diarize.get_diarization_engine", lambda n, **kw: FakeDiarEngine()
    )
    monkeypatch.setattr(
        "limitlesser.engines.registry.open_live_session", lambda cfg, e: FakeLiveSession()
    )
    src = data_dir / "in.wav"
    write_test_wav(src)
    rec_id = await state.pipeline.ingest(src, simulate_live=True)
    await state.queue.drain()

    async with Client(build_mcp(state)) as c:
        listed = (await c.call_tool("list_recordings", {})).data
        assert listed["recordings"][0]["id"] == rec_id

        rec = (await c.call_tool("get_recording", {"recording_id": rec_id})).data
        assert all(s["state"] == "done" for s in rec["stages"])

        tr = (await c.call_tool("get_transcript", {"recording_id": rec_id, "stage": "merged"})).data
        assert "SPEAKER_00" in tr["text"]

        cfg = (await c.call_tool("get_config", {})).data
        assert cfg["steps"]["diarization"]["engine"] == "senko"

        newcfg = (
            await c.call_tool("set_config", {"patch": {"steps": {"polish": {"enabled": False}}}})
        ).data
        assert newcfg["steps"]["polish"]["enabled"] is False
        assert newcfg["steps"]["diarization"]["engine"] == "senko"  # merge kept the rest

        jobs = (await c.call_tool("list_jobs", {})).data
        assert len(jobs["jobs"]) == 10  # 7 processing + 3 live stages

        rerun = (await c.call_tool("rerun_stage", {"recording_id": rec_id, "stage": "merge"})).data
        assert rerun["job_id"]


async def test_transcript_pagination(state: StateRef) -> None:
    rec_id = "20260808-140000-abcdef"
    from limitlesser.db import RecordingRow

    await state.db.create_recording(
        RecordingRow(rec_id, "2026-08-08T14:00:00", "t", "ready", "de", "none", 3600.0, None)
    )
    paths = state.pipeline.paths(rec_id).ensure()
    segments = [
        MergedSegment(
            id=f"ms-{i:04d}", t0=i * 10.0, t1=i * 10.0 + 9.0, speaker="SPEAKER_00", text="x" * 200
        )
        for i in range(400)  # 400 * ~220 chars ≫ one page
    ]
    atomic_write_json(
        paths.merged,
        MergedTranscript(segments=segments, provenance=Provenance(engine="builtin")).model_dump(),
    )

    async with Client(build_mcp(state)) as c:
        page1 = (
            await c.call_tool("get_transcript", {"recording_id": rec_id, "stage": "merged"})
        ).data
        assert page1["next_cursor"] is not None
        assert len(page1["text"]) <= 45_000
        page2 = (
            await c.call_tool(
                "get_transcript",
                {"recording_id": rec_id, "stage": "merged", "cursor": page1["next_cursor"]},
            )
        ).data
        assert page1["text"].splitlines()[0] != page2["text"].splitlines()[0]


async def test_tail_logs_cursor(state: StateRef, data_dir: Path) -> None:
    log_file = data_dir / "logs" / "server.log"
    log_file.parent.mkdir(parents=True, exist_ok=True)
    log_file.write_text("l1\nl2\n")
    async with Client(build_mcp(state)) as c:
        r1 = (await c.call_tool("tail_logs", {})).data
        assert "l2" in r1["text"]
        log_file.write_text("l1\nl2\nl3\n")
        r2 = (await c.call_tool("tail_logs", {"cursor": r1["cursor"]})).data
        assert r2["text"] == "l3"


def test_mcp_mounted_without_lifespan_error(client) -> None:
    """Regression for the task-group footgun: /mcp must not 500 on initialize."""
    r = local(client).post(
        "/mcp/",
        json={
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": "test", "version": "0"},
            },
        },
        headers={"Accept": "application/json, text/event-stream"},
    )
    assert r.status_code != 500, r.text
    if "data:" in r.text:  # SSE-framed JSON-RPC response
        payload = json.loads(r.text.split("data: ", 1)[-1])
        assert payload["result"]["serverInfo"]["name"] == "limitlesser"
    else:
        assert r.status_code in (200, 202)
