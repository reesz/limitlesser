import asyncio
import json
from pathlib import Path

import pytest

from fakes import (
    FakeAsr,
    FakeDiarEngine,
    FakeLiveSession,
    FakeLlm,
    pipeline_config_for_fakes,
    write_test_wav,
)
from limitlesser.config import PipelineConfig, Settings
from limitlesser.db import Database
from limitlesser.pipeline import LIVE_STAGES, PROCESSING_STAGES, Pipeline, build_handlers
from limitlesser.queue import JobQueue

FIXTURES = Path(__file__).parent / "fixtures"


@pytest.fixture()
async def pipeline(data_dir: Path, monkeypatch):
    monkeypatch.setattr("limitlesser.stages.final_asr.get_asr_engine", lambda name: FakeAsr())
    monkeypatch.setattr(
        "limitlesser.stages.diarize.get_diarization_engine", lambda name, **kw: FakeDiarEngine()
    )
    monkeypatch.setattr(
        "limitlesser.engines.registry.open_live_session", lambda cfg, eng: FakeLiveSession()
    )
    db = await Database.open(data_dir / "db.sqlite")
    config = pipeline_config_for_fakes()
    queue = JobQueue(db, build_handlers(), data_dir, lambda: config, retry_backoff=[0, 0])
    queue.llm = FakeLlm()
    settings = Settings(data_dir=data_dir)
    p = Pipeline(db, queue, settings)
    yield p
    await db.close()


async def test_ingest_full_pipeline_artifacts(pipeline: Pipeline, data_dir: Path) -> None:
    src = data_dir / "input.wav"
    write_test_wav(src)
    rec_id = await pipeline.ingest(src, simulate_live=True, live_engine="mac_batch")
    await pipeline.queue.drain()

    paths = pipeline.paths(rec_id)
    jobs = await pipeline.db.jobs_for_recording(rec_id)
    assert {j.stage: j.state for j in jobs} == {
        "transcode": "done",
        "final_asr": "done",
        "diarize": "done",
        "merge": "done",
        "summarize_final": "done",
        "tree_final": "done",
        "overview": "done",
        "polish": "done",
        "summarize_prelim": "done",
        "tree_prelim": "done",
    }

    assert paths.audio_wav16k.exists()
    assert list((paths.base / "live").glob("*.jsonl"))
    assert list((paths.base / "polish").glob("*.jsonl"))
    assert list((paths.base / "final").glob("*.json"))
    assert list((paths.base / "diarization").glob("*.json"))
    assert paths.merged.exists()
    assert list((paths.base / "summary").glob("preliminary.*.json"))
    assert list((paths.base / "summary").glob("final.*.json"))
    timings = json.loads(paths.timings.read_text())
    assert "final_asr" in timings["stages"]

    merged = json.loads(paths.merged.read_text())
    speakers = {s["speaker"] for s in merged["segments"]}
    assert speakers == {"SPEAKER_00", "SPEAKER_01"}

    rec = await pipeline.db.get_recording(rec_id)
    assert rec.status == "ready"


async def test_timeline_shape_and_edit_overlay(pipeline: Pipeline, data_dir: Path) -> None:
    src = data_dir / "input.wav"
    write_test_wav(src)
    rec_id = await pipeline.ingest(src, simulate_live=True)
    await pipeline.queue.drain()

    timeline = await pipeline.timeline(rec_id)
    assert timeline["summary_kind"] == "final"
    assert timeline["topics"][0]["title"] == "Testthema"
    chapter_id = timeline["topics"][0]["chapters"][0]["id"]
    assert timeline["merged_segments"]
    assert all(j["state"] == "done" for j in timeline["stages"])

    await pipeline.db.add_edit(
        "e1", rec_id, "2026-08-08T13:00:00", "chapter", chapter_id, "title", "Mein Titel"
    )
    timeline2 = await pipeline.timeline(rec_id)
    ch = timeline2["topics"][0]["chapters"][0]
    assert ch["title"] == "Mein Titel"
    assert ch["original_title"] == "Kapitel"


async def test_finish_without_audio_awaits_upload(pipeline: Pipeline) -> None:
    meta = await pipeline.start_recording("de", "on_device", device="test")
    await pipeline.finish_recording(meta.id)
    rec = await pipeline.db.get_recording(meta.id)
    assert rec.status == "awaiting_audio"


async def test_start_recording_persists_output_language_in_db_meta_and_timeline(
    pipeline: Pipeline,
) -> None:
    meta = await pipeline.start_recording("mixed", "none", device="test", output_language="en")

    assert meta.output_language == "en"
    assert (await pipeline.db.get_recording(meta.id)).output_language == "en"
    stored_meta = json.loads(pipeline.paths(meta.id).meta.read_text())
    assert stored_meta["output_language"] == "en"
    timeline = await pipeline.timeline(meta.id)
    assert timeline["recording"]["output_language"] == "en"


async def test_finish_after_completed_audio_requeues_live_jobs_and_returns_processing(
    pipeline: Pipeline,
) -> None:
    meta = await pipeline.start_recording("de", "none", device="test")
    pipeline.paths(meta.id).audio_m4a.write_bytes(b"already uploaded")
    await pipeline.audio_uploaded(meta.id)
    jobs = await pipeline.db.jobs_for_recording(meta.id)
    for job in jobs:
        await pipeline.db.finish_job(job.id, "done")
    await pipeline.db.set_recording_status(meta.id, "ready")

    await pipeline.finish_recording(meta.id)

    repeated = {job.stage: job for job in await pipeline.db.jobs_for_recording(meta.id)}
    assert set(repeated) == set(PROCESSING_STAGES + LIVE_STAGES)
    assert {repeated[stage].state for stage in PROCESSING_STAGES} == {"done"}
    assert {repeated[stage].state for stage in LIVE_STAGES} == {"pending"}
    assert (await pipeline.db.get_recording(meta.id)).status == "processing"


@pytest.mark.slow
async def test_ingest_e2e_real_models(data_dir: Path) -> None:
    from limitlesser.engines.llm import LlmClient
    from limitlesser.models import MergedTranscript, Summary

    db = await Database.open(data_dir / "db.sqlite")
    config = PipelineConfig()
    queue = JobQueue(db, build_handlers(), data_dir, lambda: config)
    queue.llm = LlmClient(config.llm)
    pipeline = Pipeline(db, queue, Settings(data_dir=data_dir))

    rec_id = await pipeline.ingest(
        FIXTURES / "de-10s.mp3", language_hint="de", simulate_live=True, live_engine="mac_batch"
    )
    await pipeline.queue.drain(timeout=600)

    jobs = await db.jobs_for_recording(rec_id)
    states = {j.stage: j.state for j in jobs}
    assert all(s == "done" for s in states.values()), states

    paths = pipeline.paths(rec_id)
    merged = MergedTranscript.model_validate(json.loads(paths.merged.read_text()))
    assert merged.segments
    final_summary = sorted((paths.base / "summary").glob("final.*.json"))
    assert final_summary
    summary = Summary.model_validate(json.loads(final_summary[0].read_text()))
    assert summary.topics
    print("\nE2E topics:", [(t.title, t.one_liner) for t in summary.topics])
    print("E2E merged:", [(s.speaker, s.text[:40]) for s in merged.segments[:4]])


def test_running_seconds_only_for_running_jobs() -> None:
    from datetime import datetime, timedelta

    from limitlesser.db import JobRow
    from limitlesser.pipeline import _running_seconds

    def job(state: str, started_at: str | None) -> JobRow:
        return JobRow(1, "r", "summarize_final", state, 1, {}, None, None, "t", started_at, None)

    started = (datetime.now() - timedelta(seconds=90)).isoformat(timespec="seconds")
    running = _running_seconds(job("running", started))
    assert running is not None and 85 <= running <= 95
    assert _running_seconds(job("pending", None)) is None
    assert _running_seconds(job("done", started)) is None
    assert _running_seconds(job("running", "garbage")) is None


def test_tree_stages_wired() -> None:
    from limitlesser.pipeline import LIVE_STAGES, PROCESSING_STAGES

    assert "tree_final" in PROCESSING_STAGES
    assert "tree_prelim" in LIVE_STAGES
    handlers = build_handlers()
    assert "tree_final" in handlers and "tree_prelim" in handlers


async def test_timeline_includes_tree_prefers_final(pipeline: Pipeline) -> None:
    from limitlesser.paths import atomic_write_json

    meta = await pipeline.start_recording(language_hint=None, live_engine="none")
    paths = pipeline.paths(meta.id)
    tree = {
        "kind": "preliminary",
        "degraded": False,
        "nodes": [
            {
                "id": "tn-root",
                "kind": "root",
                "ref_chapter_ids": [],
                "title": "R",
                "one_liner": "",
                "spans": [],
                "block_ids": [],
            }
        ],
        "edges": [],
        "provenance": {"engine": "llm", "model": "m"},
    }
    atomic_write_json(paths.tree("preliminary", "m"), tree)
    out = await pipeline.timeline(meta.id)
    assert out["tree"]["kind"] == "preliminary"

    atomic_write_json(paths.tree("final", "m"), {**tree, "kind": "final"})
    out = await pipeline.timeline(meta.id)
    assert out["tree"]["kind"] == "final"
    assert "provenance" not in out["tree"]


async def _ingest(pipeline: Pipeline, data_dir: Path) -> str:
    src = data_dir / "input.wav"
    write_test_wav(src)
    rec_id = await pipeline.ingest(src, simulate_live=True, live_engine="mac_batch")
    await pipeline.queue.drain()
    return rec_id


async def _job(pipeline: Pipeline, rec_id: str, stage: str):
    return next(j for j in await pipeline.db.jobs_for_recording(rec_id) if j.stage == stage)


async def test_diarize_writes_windows_artifact_and_relabel_is_wired(
    pipeline: Pipeline, data_dir: Path
) -> None:
    rec_id = await _ingest(pipeline, data_dir)
    paths = pipeline.paths(rec_id)
    assert paths.diarization_windows("senko").exists()
    assert "relabel" in build_handlers()
    from limitlesser.queue import STAGE_DEPS

    assert STAGE_DEPS["relabel"] == []
    diar = json.loads(paths.diarization("senko").read_text())
    assert diar["provenance"]["params"]["generation"] == 1


async def test_relabel_without_windows_is_a_noop_and_with_change_enqueues_merge(
    pipeline: Pipeline, data_dir: Path, monkeypatch
) -> None:
    rec_id = await _ingest(pipeline, data_dir)
    paths = pipeline.paths(rec_id)
    paths.diarization_windows("senko").unlink()
    await pipeline.queue.enqueue(rec_id, "relabel", {})
    await pipeline.queue.drain()
    assert (await _job(pipeline, rec_id, "relabel")).state == "done"

    from limitlesser import speakers
    from limitlesser.speakers import IdentifyResult

    calls = []

    async def fake_identify(*args, **kwargs):
        calls.append(1)
        return IdentifyResult(changed_windows=True)

    monkeypatch.setattr(speakers, "identify_recording", fake_identify)
    paths.diarization_windows("senko").write_bytes(b"x")  # presence is all the stage checks
    merge_before = (await _job(pipeline, rec_id, "merge")).finished_at
    await asyncio.sleep(1.1)  # finished_at has second resolution
    await pipeline.queue.enqueue(rec_id, "relabel", {})
    await pipeline.queue.drain()
    assert calls == [1]
    assert (await _job(pipeline, rec_id, "merge")).finished_at != merge_before
