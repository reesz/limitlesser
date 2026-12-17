"""Relabel stage: re-identify a recording's voices from stored window
embeddings after the owner's registry changed (a sample confirmed, a
rejection recorded). Never runs the diarization model; re-merges the
transcript only when windows actually moved between labels."""

import logging

from limitlesser.queue import JobContext

log = logging.getLogger(__name__)


async def run(ctx: JobContext) -> None:
    from limitlesser import speakers

    cfg = ctx.config.steps.diarization
    if not ctx.paths.diarization_windows(cfg.engine).exists():
        log.info("relabel %s: no windows artifact (diarized before v2), skipping", ctx.recording_id)
        return
    result = await speakers.identify_recording(
        ctx.db, ctx.recording_id, paths=ctx.paths, engine=cfg.engine, cfg=cfg
    )
    log.info("relabel %s: %s", ctx.recording_id, result.decisions)
    if result.changed_windows:
        await ctx.queue.enqueue(ctx.recording_id, "merge", {})
