"""Final ASR stage: high-quality full-file re-transcription with word timestamps."""

import asyncio
from datetime import datetime

from limitlesser.engines.registry import get_asr_engine
from limitlesser.paths import atomic_write_json, slugify
from limitlesser.queue import JobContext


def artifact_slug(engine_name: str, model: str) -> str:
    return slugify(f"{engine_name}-{model}")


async def run(ctx: JobContext) -> None:
    cfg = ctx.config.steps.final_asr
    engine_name = ctx.params.get("engine", cfg.engine)
    model = ctx.params.get("model", cfg.model)
    engine = get_asr_engine(engine_name)

    start = datetime.now()
    transcript = await asyncio.to_thread(engine.transcribe_file, ctx.paths.audio_wav16k, model)
    wall = (datetime.now() - start).total_seconds()

    audio_s = max((s.t1 for s in transcript.segments), default=0.0)
    rec = await ctx.db.get_recording(ctx.recording_id)
    if rec and rec.duration_s:
        audio_s = rec.duration_s

    transcript.provenance.wall_s = round(wall, 3)
    transcript.provenance.audio_s = round(audio_s, 3)
    transcript.provenance.rtf = round(wall / audio_s, 5) if audio_s else None
    transcript.provenance.finished_at = datetime.now().isoformat(timespec="seconds")

    atomic_write_json(ctx.paths.final(artifact_slug(engine_name, model)), transcript.model_dump())
    if audio_s:
        await ctx.queue.record_rtf(
            ctx, engine=engine_name, model=model, wall_s=wall, audio_s=audio_s
        )
