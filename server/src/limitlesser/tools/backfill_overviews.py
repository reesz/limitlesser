"""One-shot backfill: enqueue the overview stage (gist + highlights +
search embedding) for finished recordings that don't have one yet.

Run: uv run python -m limitlesser.tools.backfill_overviews
     (--re-embed also refreshes embeddings of existing overviews, e.g. after
      changing the embedding model or its prefixes; the LLM pass is skipped.)
"""

import asyncio
import sys

from limitlesser.config import Settings
from limitlesser.db import Database


async def main() -> None:
    re_embed = "--re-embed" in sys.argv
    settings = Settings()
    db = await Database.open(settings.data_dir / "limitlesser.db")
    try:
        enqueued = 0
        for rec in await db.list_recordings(limit=1000, all_users=True):
            base = settings.data_dir / "recordings" / rec.id
            if not sorted((base / "summary").glob("final.*.json")):
                continue  # no final summary yet — the normal pipeline handles it
            if sorted((base / "summary").glob("overview.*.json")) and not re_embed:
                continue
            await db.upsert_job(rec.id, "overview")
            enqueued += 1
            print(f"re-enqueued overview: {rec.id} ({rec.title})")
        print(f"done: {enqueued} recording(s) queued for overview + embedding")
    finally:
        await db.close()


if __name__ == "__main__":
    asyncio.run(main())
