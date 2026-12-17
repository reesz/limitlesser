from pathlib import Path

import pytest

from limitlesser.config import PipelineConfig
from limitlesser.db import Database, RecordingRow
from limitlesser.queue import BlockedError, JobContext, JobQueue

REC = "20260808-120000-abc123"


@pytest.fixture()
async def db(data_dir: Path):
    d = await Database.open(data_dir / "test.db")
    await d.create_recording(
        RecordingRow(
            id=REC,
            created_at="2026-08-08T12:00:00",
            title="t",
            status="processing",
            language_hint="de",
            live_engine="mac_stream",
            duration_s=100.0,
            device=None,
        )
    )
    yield d
    await d.close()


def make_queue(db, data_dir, handlers, events=None, stage_deps=None):
    return JobQueue(
        db=db,
        handlers=handlers,
        data_dir=data_dir,
        config_provider=lambda: PipelineConfig(),
        on_event=(events.append if events is not None else None),
        retry_backoff=[0, 0],
        stage_deps=stage_deps,
    )


async def test_config_for_recording_null_owner_is_global(db: Database, data_dir: Path) -> None:
    q = make_queue(db, data_dir, {})
    cfg = await q.config_for_recording(REC)  # REC has no owner (legacy/admin-context row)
    assert cfg == q.config_provider()  # unmodified global config, no user overlay


async def test_config_for_recording_applies_owners_steps_overlay(
    db: Database, data_dir: Path
) -> None:
    import json

    user = await db.get_or_create_user("hash-owner")
    await db.set_user_fields(user["id"], steps_json=json.dumps({"polish": {"enabled": False}}))
    await db.create_recording(
        RecordingRow(
            "rec-owned",
            "2026-08-09T10:00:00",
            "t",
            "processing",
            None,
            None,
            None,
            None,
            user_id=user["id"],
        )
    )
    q = make_queue(db, data_dir, {})
    cfg = await q.config_for_recording("rec-owned")
    assert cfg.steps.polish.enabled is False
    # steps not covered by the overlay still resolve to server defaults
    assert cfg.steps.diarization.link_threshold == 0.85

    # end-to-end-ish: a job's execution context carries the resolved config
    seen: dict = {}

    async def handler(ctx: JobContext) -> None:
        seen["cfg"] = ctx.config

    q2 = make_queue(db, data_dir, {"transcode": handler})
    await q2.enqueue("rec-owned", "transcode")
    await q2.drain()
    assert seen["cfg"].steps.polish.enabled is False


async def test_dag_order(db: Database, data_dir: Path) -> None:
    order: list[str] = []

    async def handler(ctx: JobContext) -> None:
        order.append(ctx.stage)

    stages = ["transcode", "final_asr", "diarize", "merge", "summarize_final"]
    q = make_queue(db, data_dir, dict.fromkeys(stages, handler))
    for s in reversed(stages):  # enqueue in worst-case order
        await q.enqueue(REC, s)
    await q.drain()

    assert order[0] == "transcode"
    assert set(order[1:3]) == {"final_asr", "diarize"}
    assert order[3:] == ["merge", "summarize_final"]
    assert all(j.state == "done" for j in await db.jobs_for_recording(REC))


async def test_retry_then_fail(db: Database, data_dir: Path) -> None:
    calls = {"n": 0}

    async def bad(ctx: JobContext) -> None:
        calls["n"] += 1
        raise RuntimeError("boom")

    q = make_queue(db, data_dir, {"transcode": bad})
    await q.enqueue(REC, "transcode")
    await q.drain()

    assert calls["n"] == 3
    job = (await db.jobs_for_recording(REC))[0]
    assert job.state == "failed"
    assert "boom" in job.error


async def test_blocked_then_resume(db: Database, data_dir: Path) -> None:
    ok = {"ready": False}

    async def gated(ctx: JobContext) -> None:
        if not ok["ready"]:
            raise BlockedError("model missing")

    q = make_queue(db, data_dir, {"polish": gated})
    await q.enqueue(REC, "polish")
    await q.drain()
    job = (await db.jobs_for_recording(REC))[0]
    assert job.state == "blocked"
    assert job.blocked_reason == "model missing"

    ok["ready"] = True
    await q.recheck_blocked()
    await q.drain()
    assert (await db.jobs_for_recording(REC))[0].state == "done"


async def test_eta_from_engine_stats(db: Database, data_dir: Path) -> None:
    cfg = PipelineConfig()
    await db.update_engine_stat(
        "final_asr", cfg.steps.final_asr.engine, cfg.steps.final_asr.model, 0.05
    )

    async def noop(ctx: JobContext) -> None:
        pass

    q = make_queue(db, data_dir, {"final_asr": noop, "transcode": noop})
    await q.enqueue(REC, "transcode")
    await q.enqueue(REC, "final_asr")
    etas = await q.eta(REC)
    assert etas["final_asr"] == pytest.approx(5.0)  # 100 s audio * 0.05 RTF
    assert etas["transcode"] is None  # no stats yet


async def test_events_emitted(db: Database, data_dir: Path) -> None:
    events: list[dict] = []

    async def handler(ctx: JobContext) -> None:
        pass

    q = make_queue(db, data_dir, {"transcode": handler}, events=events)
    await q.enqueue(REC, "transcode")
    await q.drain()
    states = [e["state"] for e in events if e["type"] == "job"]
    assert states[0] == "pending"
    assert states[-1] == "done"


async def test_enqueue_missing_preserves_existing_jobs_and_emits_only_new_stages(
    db: Database, data_dir: Path
) -> None:
    events: list[dict] = []
    queue = make_queue(db, data_dir, {}, events=events)
    existing_id = await db.upsert_job(REC, "transcode")
    await db.finish_job(existing_id, "done")

    inserted = await queue.enqueue_missing(REC, ["transcode", "final_asr", "diarize"])

    assert inserted == ["final_asr", "diarize"]
    jobs = {job.stage: job for job in await db.jobs_for_recording(REC)}
    assert jobs["transcode"].state == "done"
    assert jobs["final_asr"].state == "pending"
    assert jobs["diarize"].state == "pending"
    assert [event["stage"] for event in events] == ["final_asr", "diarize"]


async def test_reconcile_partial_processing_jobs_corrects_stale_ready_status(
    db: Database, data_dir: Path
) -> None:
    queue = make_queue(db, data_dir, {})
    done_id = await db.upsert_job(REC, "transcode")
    await db.finish_job(done_id, "done")
    await db.upsert_job(REC, "final_asr")
    await db.set_recording_status(REC, "ready")

    await queue.reconcile_recording_status(REC)

    assert (await db.get_recording(REC)).status == "processing"


async def test_reconcile_failed_job_with_pending_dependents_sets_error_status(
    db: Database, data_dir: Path
) -> None:
    queue = make_queue(db, data_dir, {})
    failed_id = await db.upsert_job(REC, "diarize")
    await db.finish_job(failed_id, "failed", error="no speech")
    await db.upsert_job(REC, "merge")

    await queue.reconcile_recording_status(REC)

    assert (await db.get_recording(REC)).status == "error"


@pytest.mark.parametrize("retry_method", ["enqueue", "retry_job"])
async def test_retry_failed_job_publishes_processing_before_work_starts(
    db: Database, data_dir: Path, retry_method: str
) -> None:
    events: list[dict] = []
    queue = make_queue(db, data_dir, {}, events=events)
    failed_id = await db.upsert_job(REC, "summarize_final")
    await db.finish_job(failed_id, "failed", error="ReadTimeout")
    await db.upsert_job(REC, "overview")
    await db.set_recording_status(REC, "error")

    if retry_method == "enqueue":
        await queue.enqueue(REC, "summarize_final")
    else:
        await queue.retry_job(failed_id)

    assert (await db.get_job(failed_id)).state == "pending"
    assert (await db.get_recording(REC)).status == "processing"
    assert {"type": "recording", "recording_id": REC, "status": "processing"} in events


async def test_retry_keeps_error_until_all_failed_jobs_are_requeued(
    db: Database, data_dir: Path
) -> None:
    queue = make_queue(db, data_dir, {})
    for stage in ("polish", "summarize_final"):
        job_id = await db.upsert_job(REC, stage)
        await db.finish_job(job_id, "failed", error="ReadTimeout")
    await db.set_recording_status(REC, "error")

    await queue.enqueue(REC, "polish")
    assert (await db.get_recording(REC)).status == "error"

    await queue.enqueue(REC, "summarize_final")
    assert (await db.get_recording(REC)).status == "processing"


async def test_record_rtf_writes_timings(db: Database, data_dir: Path) -> None:
    async def handler(ctx: JobContext) -> None:
        await ctx.queue.record_rtf(
            ctx, engine="parakeet_mlx", model="v3", wall_s=5.0, audio_s=100.0
        )

    q = make_queue(db, data_dir, {"final_asr": handler}, stage_deps={"final_asr": []})
    await q.enqueue(REC, "final_asr")
    await q.drain()
    import json

    timings = json.loads((data_dir / "recordings" / REC / "timings.json").read_text())
    assert timings["stages"]["final_asr"]["rtf"] == pytest.approx(0.05)
    assert await db.get_engine_stat("final_asr", "parakeet_mlx", "v3") == pytest.approx(0.05)


async def test_abort_running_job_cancels_handler(db: Database, data_dir: Path) -> None:
    import asyncio

    started = asyncio.Event()
    cancelled = asyncio.Event()

    async def slow_handler(ctx) -> None:
        started.set()
        try:
            await asyncio.sleep(60)
        except asyncio.CancelledError:
            cancelled.set()
            raise

    q = make_queue(db, data_dir, {"transcode": slow_handler}, stage_deps={"transcode": []})
    await q.enqueue(REC, "transcode")
    await q.start()
    try:
        await asyncio.wait_for(started.wait(), timeout=5)
        job = (await db.jobs_for_recording(REC))[0]
        assert await q.abort_job(job.id) is True
        await asyncio.wait_for(cancelled.wait(), timeout=5)
        # the worker loop survives and marks the job cancelled
        for _ in range(50):
            job = (await db.jobs_for_recording(REC))[0]
            if job.state == "failed":
                break
            await asyncio.sleep(0.05)
        assert job.state == "failed" and job.error == "cancelled by user"
        # aborting a job that is not running is a no-op
        assert await q.abort_job(job.id) is False
    finally:
        await q.stop()


def test_tree_stage_deps_and_engine_model() -> None:
    from limitlesser.config import PipelineConfig
    from limitlesser.queue import STAGE_DEPS, stage_engine_model

    assert STAGE_DEPS["tree_final"] == ["summarize_final"]
    assert STAGE_DEPS["tree_prelim"] == ["summarize_prelim"]
    cfg = PipelineConfig()
    assert stage_engine_model(cfg, "tree_final") == ("llm", cfg.steps.tree.model)
    assert stage_engine_model(cfg, "tree_prelim") == ("llm", cfg.steps.tree.model)
