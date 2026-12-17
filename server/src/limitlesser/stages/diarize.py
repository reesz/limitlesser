"""Diarization stage: who spoke when.

Writes `senko.json` (segments, centroids) and `senko.windows.npz` (every
window's embedding and label), then registers the voices with the
recurring-speaker registry, which identifies them from those windows.
"""

import asyncio
from datetime import datetime

from limitlesser.diar_windows import load_windows, save_windows
from limitlesser.engines.senko_engine import get_diarization_engine
from limitlesser.paths import atomic_write_json
from limitlesser.queue import JobContext


async def run(ctx: JobContext) -> None:
    cfg = ctx.config.steps.diarization
    engine_name = ctx.params.get("engine", cfg.engine)
    engine = get_diarization_engine(engine_name, seed=cfg.seed, merge_cos=cfg.merge_cos)

    start = datetime.now()
    output = await asyncio.to_thread(engine.diarize, ctx.paths.audio_wav16k)
    wall = (datetime.now() - start).total_seconds()
    diarization = output.diarization

    rec = await ctx.db.get_recording(ctx.recording_id)
    audio_s = rec.duration_s if rec and rec.duration_s else 0.0
    windows_path = ctx.paths.diarization_windows(engine_name)
    previous = load_windows(windows_path)
    generation = (previous.generation + 1) if previous else 1

    diarization.provenance.wall_s = round(wall, 3)
    diarization.provenance.audio_s = round(audio_s, 3)
    diarization.provenance.rtf = round(wall / audio_s, 5) if audio_s else None
    diarization.provenance.finished_at = datetime.now().isoformat(timespec="seconds")
    diarization.provenance.params = {**diarization.provenance.params, "generation": generation}

    atomic_write_json(ctx.paths.diarization(engine_name), diarization.model_dump())
    if output.windows is not None:
        output.windows.generation = generation
        save_windows(windows_path, output.windows)
    elif windows_path.exists():
        windows_path.unlink()

    # Enroll the detected voices in the recurring-speaker registry and
    # identify the ones the owner has confirmed before.
    from limitlesser import speakers as speaker_registry

    await speaker_registry.register_recording(
        ctx.db, ctx.recording_id, output, paths=ctx.paths, engine=engine_name, cfg=cfg
    )

    if audio_s:
        await ctx.queue.record_rtf(ctx, engine=engine_name, model="-", wall_s=wall, audio_s=audio_s)
