"""One-shot backfill: re-enqueue diarize+merge for recordings whose
diarization predates speaker identity v2 (no per-window artifact
`senko.windows.npz`, so they can neither be identified nor relabelled).

The running server picks the jobs up; the diarize stage then stores
fingerprints and enrolls the voices in the recurring-speaker registry.

Run: uv run python -m limitlesser.tools.backfill_speakers
"""

import asyncio

from limitlesser.config import Settings
from limitlesser.db import Database


async def main() -> None:
    settings = Settings()
    db = await Database.open(settings.data_dir / "limitlesser.db")
    try:
        enqueued = 0
        for rec in await db.list_recordings(limit=1000, all_users=True):
            base = settings.data_dir / "recordings" / rec.id
            windows = base / "diarization" / "senko.windows.npz"
            wav = base / "audio" / "recording.16k.wav"
            if not wav.exists() or windows.exists():
                continue
            await db.upsert_job(rec.id, "diarize")
            await db.upsert_job(rec.id, "merge")
            enqueued += 1
            print(f"re-enqueued diarize+merge: {rec.id} ({rec.title})")
        print(f"done: {enqueued} recording(s) queued for fingerprinting")
    finally:
        await db.close()


if __name__ == "__main__":
    asyncio.run(main())
