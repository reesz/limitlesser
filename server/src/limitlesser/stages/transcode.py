"""Transcode stage: normalize uploaded audio to 16 kHz mono WAV, record duration."""

import asyncio
import json
from datetime import datetime

from limitlesser.audio import (
    is_mp4_container,
    normalize_to_m4a,
    probe_duration,
    transcode_to_wav16k,
)
from limitlesser.paths import atomic_write_json
from limitlesser.queue import JobContext


async def run(ctx: JobContext) -> None:
    src = ctx.paths.audio_m4a
    if not src.exists():
        raise FileNotFoundError(f"no uploaded audio at {src}")

    start = datetime.now()
    if not await asyncio.to_thread(is_mp4_container, src):
        # Raw ingested bytes (mp3, wav, ogg …) in the m4a slot — normalize in
        # place so device playback gets a real AAC m4a.
        await asyncio.to_thread(normalize_to_m4a, src, src)
    await asyncio.to_thread(transcode_to_wav16k, src, ctx.paths.audio_wav16k)
    duration = await asyncio.to_thread(probe_duration, ctx.paths.audio_wav16k)

    await ctx.db.set_recording_fields(ctx.recording_id, duration_s=duration)
    if ctx.paths.meta.exists():
        meta = json.loads(ctx.paths.meta.read_text())
        meta["duration_s"] = duration
        atomic_write_json(ctx.paths.meta, meta)

    wall = (datetime.now() - start).total_seconds()
    await ctx.queue.record_rtf(ctx, engine="ffmpeg", model="-", wall_s=wall, audio_s=duration)
