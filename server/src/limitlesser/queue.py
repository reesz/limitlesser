"""Asyncio job queue over the SQLite jobs table: DAG, retries, blocked state, ETA."""

import asyncio
import contextlib
import json
import logging
import time
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path

from limitlesser.config import PipelineConfig
from limitlesser.db import Database, JobRow
from limitlesser.paths import RecordingPaths, atomic_write_json

log = logging.getLogger(__name__)

STAGE_DEPS: dict[str, list[str]] = {
    "transcode": [],
    "final_asr": ["transcode"],
    "diarize": ["transcode"],
    "merge": ["final_asr", "diarize"],
    "summarize_final": ["merge"],
    "overview": ["summarize_final"],
    "tree_final": ["summarize_final"],
    "polish": [],
    "summarize_prelim": ["polish"],
    "tree_prelim": ["summarize_prelim"],
    # On-demand: re-identify voices from stored windows (needs no model).
    "relabel": [],
}

MAX_ATTEMPTS = 3


class BlockedError(Exception):
    """Raised by a stage handler when an external precondition is missing."""

    def __init__(self, reason: str):
        super().__init__(reason)
        self.reason = reason


@dataclass
class JobContext:
    recording_id: str
    stage: str
    params: dict
    paths: RecordingPaths
    db: Database
    config: PipelineConfig
    queue: "JobQueue"


StageHandler = Callable[[JobContext], Awaitable[None]]
EventCallback = Callable[[dict], None]


def stage_engine_model(
    cfg: PipelineConfig, stage: str, params: dict | None = None
) -> tuple[str, str]:
    """Which (engine, model) will run a stage — used for ETA lookups and stats."""
    params = params or {}
    match stage:
        case "final_asr":
            return (
                params.get("engine", cfg.steps.final_asr.engine),
                params.get("model", cfg.steps.final_asr.model),
            )
        case "diarize":
            return (params.get("engine", cfg.steps.diarization.engine), "-")
        case "polish":
            return ("llm", params.get("model", cfg.steps.polish.model))
        case "summarize_prelim" | "summarize_final":
            return ("llm", params.get("model", cfg.steps.summarize.model))
        case "overview":
            return ("llm", params.get("model", cfg.steps.overview.model))
        case "tree_prelim" | "tree_final":
            return ("llm", params.get("model", cfg.steps.tree.model))
        case "transcode":
            return ("ffmpeg", "-")
        case "merge":
            return ("builtin", "-")
        case _:
            return ("unknown", "-")


class JobQueue:
    def __init__(
        self,
        db: Database,
        handlers: dict[str, StageHandler],
        data_dir: Path,
        config_provider: Callable[[], PipelineConfig],
        on_event: EventCallback | None = None,
        retry_backoff: list[float] | None = None,
        blocked_recheck_s: float = 30.0,
        stage_deps: dict[str, list[str]] | None = None,
    ):
        self.db = db
        self.handlers = handlers
        self.data_dir = data_dir
        self.config_provider = config_provider
        self.on_event = on_event
        self.retry_backoff = retry_backoff if retry_backoff is not None else [5.0, 30.0]
        self.blocked_recheck_s = blocked_recheck_s
        self.stage_deps = stage_deps if stage_deps is not None else STAGE_DEPS
        self._tasks: list[asyncio.Task] = []
        self._wake = asyncio.Event()
        self._stopping = False
        # Live handler task per running job id — the hook for abort_job.
        self._running_handlers: dict[int, asyncio.Task] = {}
        # Shared LLM client, set by the pipeline at startup; stages fall back to
        # ctx.params["llm"] (tests) when unset.
        self.llm = None

    # -- lifecycle ----------------------------------------------------------

    async def start(self) -> None:
        await self.db.reset_running_jobs()
        self._tasks.append(asyncio.create_task(self._worker_loop()))
        self._tasks.append(asyncio.create_task(self._blocked_loop()))

    async def stop(self) -> None:
        self._stopping = True
        self._wake.set()
        for t in self._tasks:
            t.cancel()
        for t in self._tasks:
            with contextlib.suppress(asyncio.CancelledError):
                await t
        self._tasks.clear()

    # -- public API ---------------------------------------------------------

    async def enqueue(self, recording_id: str, stage: str, params: dict | None = None) -> int:
        job_id = await self.db.upsert_job(recording_id, stage, params)
        self._emit(recording_id, stage, "pending", None)
        await self.reconcile_recording_status(recording_id)
        self._wake.set()
        return job_id

    async def enqueue_missing(self, recording_id: str, stages: list[str]) -> list[str]:
        inserted = await self.db.insert_jobs_if_missing(recording_id, stages)
        for stage in inserted:
            self._emit(recording_id, stage, "pending", None)
        if inserted:
            self._wake.set()
        return inserted

    async def recheck_blocked(self) -> None:
        await self.db.unblock_jobs()
        self._wake.set()

    async def retry_job(self, job_id: int) -> None:
        await self.db.retry_job(job_id)
        job = await self.db.get_job(job_id)
        if job:
            self._emit(job.recording_id, job.stage, "pending", None)
            await self.reconcile_recording_status(job.recording_id)
        self._wake.set()

    async def abort_job(self, job_id: int) -> bool:
        """Cancel a RUNNING job's handler mid-flight. Safe on content: stage
        artifacts are written atomically at handler completion, so an aborted
        run leaves the previous artifact untouched."""
        task = self._running_handlers.get(job_id)
        if task is None:
            return False
        task.cancel()
        with contextlib.suppress(BaseException):
            await task
        return True

    async def cancel_job(self, job_id: int) -> bool:
        """Cancel a pending/blocked/failed job. Running jobs cannot be interrupted."""
        job = await self.db.get_job(job_id)
        if job is None or job.state == "running":
            return False
        await self.db.finish_job(job_id, "failed", error="cancelled by user")
        self._emit(job.recording_id, job.stage, "failed", "cancelled by user")
        return True

    async def quiesce_stage(self, recording_id: str, stage: str) -> bool:
        """Cancel one queued/running stage and wait until its worker has stopped.

        A caller can safely mutate state the stage reads after this returns;
        the stage cannot subsequently commit a result from its old snapshot.
        """
        stopped = False
        while True:
            job = next(
                (j for j in await self.db.jobs_for_recording(recording_id) if j.stage == stage),
                None,
            )
            if job is None or job.state not in ("pending", "running"):
                return stopped
            if job.state == "running":
                stopped = await self.abort_job(job.id) or stopped
            else:
                stopped = await self.cancel_job(job.id) or stopped
            # abort_job waits for the handler, while _execute records its
            # terminal state in the worker task. Let that cleanup finish
            # before checking the row again or allowing a replacement job.
            await asyncio.sleep(0)

    async def drain(self, timeout: float = 30.0) -> None:
        """Process jobs inline until nothing is pending/runnable (tests, ingest)."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            job = await self.db.claim_next_job(self.stage_deps)
            if job is None:
                pending = await self.db.list_jobs(state="pending")
                if not pending:
                    return
                # pending jobs whose deps can never complete (failed/blocked deps) → stop
                completable = [j for j in pending if await self._deps_can_complete(j)]
                if not completable:
                    return
                await asyncio.sleep(0.02)
                continue
            await self._execute(job)
        raise TimeoutError("queue drain timed out")

    async def config_for_recording(self, recording_id: str) -> PipelineConfig:
        from limitlesser.config import merge_user_steps

        base = self.config_provider()
        rec = await self.db.get_recording(recording_id)
        if rec is None or rec.user_id is None:
            return base
        user = await self.db.get_user(rec.user_id)
        return merge_user_steps(base, user["steps_json"] if user else None)

    async def eta(self, recording_id: str) -> dict[str, float | None]:
        cfg = self.config_provider()
        rec = await self.db.get_recording(recording_id)
        duration = rec.duration_s if rec else None
        out: dict[str, float | None] = {}
        for job in await self.db.jobs_for_recording(recording_id):
            if job.state == "done":
                out[job.stage] = 0.0
                continue
            engine, model = stage_engine_model(cfg, job.stage, job.params)
            ema = await self.db.get_engine_stat(job.stage, engine, model)
            out[job.stage] = (duration * ema) if (ema is not None and duration) else None
        return out

    async def record_rtf(
        self, ctx: JobContext, engine: str, model: str, wall_s: float, audio_s: float
    ) -> None:
        rtf = wall_s / audio_s if audio_s > 0 else 0.0
        await self.db.update_engine_stat(ctx.stage, engine, model, rtf)
        timings_path = ctx.paths.timings
        current = json.loads(timings_path.read_text()) if timings_path.exists() else {"stages": {}}
        current["stages"][ctx.stage] = {
            "engine": engine,
            "model": model,
            "wall_s": round(wall_s, 3),
            "audio_s": round(audio_s, 3),
            "rtf": round(rtf, 5),
            "finished_at": datetime.now().isoformat(timespec="seconds"),
        }
        atomic_write_json(timings_path, current)

    # -- internals ----------------------------------------------------------

    async def _deps_can_complete(self, job: JobRow) -> bool:
        deps = self.stage_deps.get(job.stage, [])
        if not deps:
            return True
        rows = await self.db.jobs_for_recording(job.recording_id)
        by_stage = {r.stage: r for r in rows}
        for dep in deps:
            row = by_stage.get(dep)
            if row is None or row.state in ("failed", "blocked"):
                return False
        return True

    async def _worker_loop(self) -> None:
        while not self._stopping:
            job = await self.db.claim_next_job(self.stage_deps)
            if job is None:
                with contextlib.suppress(TimeoutError):
                    await asyncio.wait_for(self._wake.wait(), timeout=1.0)
                self._wake.clear()
                continue
            await self._execute(job)

    async def _blocked_loop(self) -> None:
        while not self._stopping:
            await asyncio.sleep(self.blocked_recheck_s)
            blocked = await self.db.list_jobs(state="blocked")
            if blocked:
                await self.db.unblock_jobs()
                self._wake.set()

    async def _execute(self, job: JobRow) -> None:
        handler = self.handlers.get(job.stage)
        self._emit(job.recording_id, job.stage, "running", None)
        if handler is None:
            await self.db.finish_job(job.id, "failed", error=f"no handler for {job.stage}")
            self._emit(job.recording_id, job.stage, "failed", f"no handler for {job.stage}")
            return
        ctx = JobContext(
            recording_id=job.recording_id,
            stage=job.stage,
            params=job.params,
            paths=RecordingPaths(self.data_dir, job.recording_id).ensure(),
            db=self.db,
            config=await self.config_for_recording(job.recording_id),
            queue=self,
        )
        handler_task = asyncio.create_task(handler(ctx))
        self._running_handlers[job.id] = handler_task
        try:
            await handler_task
        except asyncio.CancelledError:
            if self._stopping:
                handler_task.cancel()
                raise
            # abort_job cancelled the handler mid-flight. Stage artifacts are
            # written atomically at handler completion, so the previous
            # content is untouched.
            await self.db.finish_job(job.id, "failed", error="cancelled by user")
            self._emit(job.recording_id, job.stage, "failed", "cancelled by user")
        except BlockedError as e:
            await self.db.finish_job(job.id, "blocked", blocked_reason=e.reason)
            self._emit(job.recording_id, job.stage, "blocked", e.reason)
        except Exception as e:
            log.exception(
                "job %s/%s failed (attempt %d)", job.recording_id, job.stage, job.attempts
            )
            if job.attempts >= MAX_ATTEMPTS:
                await self.db.finish_job(job.id, "failed", error=f"{type(e).__name__}: {e}")
                self._emit(job.recording_id, job.stage, "failed", str(e))
                await self.reconcile_recording_status(job.recording_id)
            else:
                backoff_idx = min(job.attempts - 1, len(self.retry_backoff) - 1)
                await asyncio.sleep(self.retry_backoff[backoff_idx])
                await self.db.retry_job(job.id)
                self._emit(job.recording_id, job.stage, "pending", None)
                self._wake.set()
        else:
            await self.db.finish_job(job.id, "done")
            self._emit(job.recording_id, job.stage, "done", None)
            await self.reconcile_recording_status(job.recording_id)
            self._wake.set()
        finally:
            self._running_handlers.pop(job.id, None)

    async def reconcile_recording_status(self, recording_id: str) -> None:
        """Flip the recording to ready/error once its jobs reach a terminal state."""
        rec = await self.db.get_recording(recording_id)
        if rec is None or rec.status in ("recording", "awaiting_audio"):
            return
        jobs = await self.db.jobs_for_recording(recording_id)
        if not jobs:
            return
        states = {j.state for j in jobs}
        new_status = None
        if "failed" in states:
            new_status = "error"
        elif states == {"done"}:
            new_status = "ready"
        elif "pending" in states or "running" in states:
            new_status = "processing"
        if new_status and new_status != rec.status:
            await self.db.set_recording_status(recording_id, new_status)
            if self.on_event:
                self.on_event(
                    {"type": "recording", "recording_id": recording_id, "status": new_status}
                )

    def _emit(self, recording_id: str, stage: str, state: str, detail: str | None) -> None:
        if self.on_event is None:
            return
        try:
            self.on_event(
                {
                    "type": "job",
                    "recording_id": recording_id,
                    "stage": stage,
                    "state": state,
                    "detail": detail,
                }
            )
        except Exception:  # noqa: BLE001 — events must never break the queue
            log.exception("event callback failed")
