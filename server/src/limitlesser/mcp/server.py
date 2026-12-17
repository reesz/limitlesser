"""MCP server: agent access to recordings, transcripts, jobs, logs, config.

Mounted at /mcp (Streamable HTTP) on the same port as the REST API.
Connect from Claude Code:
    claude mcp add --transport http limitlesser http://127.0.0.1:8420/mcp
"""

import json
from dataclasses import dataclass, field
from typing import Any

from fastmcp import FastMCP

from limitlesser.config import PipelineConfig
from limitlesser.paths import RecordingPaths, read_jsonl

PAGE_CHARS = 40_000  # ≈ well under Claude Code's 25k-token MCP output cap


@dataclass
class StateRef:
    """Late-bound handles filled in by the app lifespan (MCP is built earlier)."""

    db: Any = None
    queue: Any = None
    pipeline: Any = None
    settings: Any = None
    config: Any = None
    extra: dict = field(default_factory=dict)


def _transcript_lines(paths: RecordingPaths, stage: str) -> list[str]:
    if stage in ("live", "polish"):
        lines = []
        for f in sorted((paths.base / stage).glob("*.jsonl")):
            for obj in read_jsonl(f):
                if stage == "live" and not obj.get("final"):
                    continue
                lines.append(f"[{obj['t0']:.1f}–{obj['t1']:.1f}] {obj['text']}")
        return lines
    if stage == "merged":
        if not paths.merged.exists():
            return []
        data = json.loads(paths.merged.read_text())
        return [
            f"[{s['t0']:.1f}–{s['t1']:.1f}] {s['speaker']}: {s['text']}" for s in data["segments"]
        ]
    if stage == "final":
        files = sorted((paths.base / "final").glob("*.json"))
        if not files:
            return []
        data = json.loads(files[0].read_text())
        return [f"[{s['t0']:.1f}–{s['t1']:.1f}] {s['text']}" for s in data["segments"]]
    if stage in ("summary_final", "summary_preliminary"):
        prefix = "final." if stage == "summary_final" else "preliminary."
        files = sorted((paths.base / "summary").glob(f"{prefix}*.json"))
        if not files:
            return []
        data = json.loads(files[0].read_text())
        lines = []
        for t in data["topics"]:
            lines.append(f"■ [{t['t0']:.0f}–{t['t1']:.0f}s] {t['title']} — {t['one_liner']}")
            for c in t["chapters"]:
                lines.append(f"  · [{c['t0']:.0f}–{c['t1']:.0f}s] {c['title']}: {c['summary']}")
        return lines
    raise ValueError(
        f"unknown stage '{stage}' — use live|polish|final|merged|summary_preliminary|summary_final"
    )


def _paginate(lines: list[str], cursor: str | None) -> dict:
    start = int(cursor) if cursor else 0
    out, size, i = [], 0, start
    while i < len(lines) and size < PAGE_CHARS:
        out.append(lines[i])
        size += len(lines[i]) + 1
        i += 1
    return {
        "text": "\n".join(out),
        "next_cursor": str(i) if i < len(lines) else None,
        "total_lines": len(lines),
    }


def _deep_merge(base: dict, patch: dict) -> dict:
    out = dict(base)
    for k, v in patch.items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = _deep_merge(out[k], v)
        else:
            out[k] = v
    return out


def build_mcp(state: StateRef) -> FastMCP:
    mcp = FastMCP("limitlesser")

    @mcp.tool
    async def list_recordings(
        status: str | None = None, since: str | None = None, cursor: str | None = None
    ) -> dict:
        """List recordings with processing progress (newest first)."""
        offset = int(cursor) if cursor else 0
        rows = await state.db.list_recordings(status=status, since=since, limit=200, all_users=True)
        page = rows[offset : offset + 25]
        out = []
        for r in page:
            jobs = await state.db.jobs_for_recording(r.id)
            out.append(
                {
                    "id": r.id,
                    "title": r.title,
                    "created_at": r.created_at,
                    "status": r.status,
                    "duration_s": r.duration_s,
                    "live_engine": r.live_engine,
                    "jobs_done": sum(1 for j in jobs if j.state == "done"),
                    "jobs_total": len(jobs),
                }
            )
        next_cursor = str(offset + 25) if offset + 25 < len(rows) else None
        return {"recordings": out, "next_cursor": next_cursor}

    @mcp.tool
    async def get_recording(recording_id: str) -> dict:
        """Recording metadata, per-stage status and ETAs."""
        rec = await state.db.get_recording(recording_id)
        if rec is None:
            raise ValueError(f"recording {recording_id} not found")
        jobs = await state.db.jobs_for_recording(recording_id)
        etas = await state.queue.eta(recording_id)
        return {
            "id": rec.id,
            "title": rec.title,
            "created_at": rec.created_at,
            "status": rec.status,
            "duration_s": rec.duration_s,
            "language_hint": rec.language_hint,
            "live_engine": rec.live_engine,
            "stages": [
                {
                    "stage": j.stage,
                    "state": j.state,
                    "eta_s": etas.get(j.stage),
                    "error": j.error,
                    "blocked_reason": j.blocked_reason,
                }
                for j in jobs
            ],
        }

    @mcp.tool
    async def get_transcript(recording_id: str, stage: str, cursor: str | None = None) -> dict:
        """Paginated transcript text for a stage:
        live|polish|final|merged|summary_preliminary|summary_final."""
        paths = state.pipeline.paths(recording_id)
        return _paginate(_transcript_lines(paths, stage), cursor)

    @mcp.tool
    async def list_jobs(status: str | None = None) -> dict:
        """Job queue state, newest first."""
        jobs = await state.db.list_jobs(state=status, limit=100)
        return {
            "jobs": [
                {
                    "id": j.id,
                    "recording_id": j.recording_id,
                    "stage": j.stage,
                    "state": j.state,
                    "attempts": j.attempts,
                    "error": j.error,
                    "blocked_reason": j.blocked_reason,
                }
                for j in jobs
            ]
        }

    @mcp.tool
    async def get_job(job_id: int) -> dict:
        """A single job's full state."""
        j = await state.db.get_job(job_id)
        if j is None:
            raise ValueError(f"job {job_id} not found")
        return j.__dict__

    @mcp.tool
    async def cancel_job(job_id: int) -> dict:
        """Cancel a pending/blocked/failed job (running jobs cannot be interrupted)."""
        ok = await state.queue.cancel_job(job_id)
        return {"cancelled": ok}

    @mcp.tool
    async def rerun_stage(recording_id: str, stage: str, model: str | None = None) -> dict:
        """Re-enqueue a pipeline stage, optionally with a different model."""
        params = {"model": model} if model else None
        job_id = await state.queue.enqueue(recording_id, stage, params)
        return {"job_id": job_id, "stage": stage, "model": model}

    @mcp.tool
    async def tail_logs(lines: int = 200, cursor: str | None = None) -> dict:
        """Tail the server log; pass the returned cursor to read only new lines."""
        log_file = state.settings.data_dir / "logs" / "server.log"
        if not log_file.exists():
            return {"text": "", "cursor": "0"}
        all_lines = log_file.read_text(errors="replace").splitlines()
        start = int(cursor) if cursor else max(0, len(all_lines) - lines)
        return {"text": "\n".join(all_lines[start:]), "cursor": str(len(all_lines))}

    @mcp.tool
    async def get_config() -> dict:
        """Current pipeline.yaml (per-step engine/model registry)."""
        return state.config.get().model_dump()

    @mcp.tool
    async def set_config(patch: dict) -> dict:
        """Deep-merge a patch into the pipeline config (validated before saving)."""
        merged = _deep_merge(state.config.get().model_dump(), patch)
        cfg = PipelineConfig.model_validate(merged)
        state.config.put(cfg)
        state.queue.llm.cfg = cfg.llm
        return cfg.model_dump()

    @mcp.resource("transcript://{recording_id}/{stage}")
    async def transcript_resource(recording_id: str, stage: str) -> str:
        paths = state.pipeline.paths(recording_id)
        return _paginate(_transcript_lines(paths, stage), None)["text"]

    return mcp
