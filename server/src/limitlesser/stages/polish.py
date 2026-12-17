"""Polish stage: LLM cleanup of finalized live-transcript segments, in batches.

Idempotent and incremental: segments already covered by an existing polish
block are skipped, so the stage can run repeatedly during a recording (every
batch_seconds of finalized audio) and once more at stop.
"""

import logging
from datetime import datetime

from limitlesser.config import PolishStep
from limitlesser.engines.llm import LlmClient, ModelMissingError
from limitlesser.models import LiveSegment, PolishBlock
from limitlesser.paths import RecordingPaths, append_jsonl, read_jsonl, slugify
from limitlesser.queue import BlockedError, JobContext

log = logging.getLogger(__name__)

PROMPT_VERSION = 1

SYSTEM_PROMPT = (
    "You clean up fragments of a live speech transcription. Fix duplicated "
    "words, false starts, fragments and obvious mis-hearings. Preserve meaning "
    "exactly. NEVER add information that is not in the input. NEVER translate "
    "— keep every sentence in its original language (the conversation mixes "
    "German and English). Return the cleaned text as JSON per the schema."
)

SCHEMA = {
    "type": "object",
    "properties": {"text": {"type": "string"}},
    "required": ["text"],
}


def read_final_live_segments(paths: RecordingPaths) -> list[LiveSegment]:
    """All finalized live segments across engine files, deduped by id (last wins)."""
    live_dir = paths.base / "live"
    by_id: dict[str, LiveSegment] = {}
    if live_dir.is_dir():
        for f in sorted(live_dir.glob("*.jsonl")):
            for obj in read_jsonl(f):
                seg = LiveSegment.model_validate(obj)
                if seg.final:
                    by_id[seg.id] = seg
    return sorted(by_id.values(), key=lambda s: s.t0)


def batch_segments(segments: list[LiveSegment], batch_seconds: int) -> list[list[LiveSegment]]:
    batches: list[list[LiveSegment]] = []
    current: list[LiveSegment] = []
    for seg in segments:
        if current and seg.t1 - current[0].t0 > batch_seconds:
            batches.append(current)
            current = []
        current.append(seg)
    if current:
        batches.append(current)
    return batches


async def polish_batch(
    llm: LlmClient, cfg: PolishStep, batch: list[LiveSegment], prior_context: str, block_id: str
) -> PolishBlock:
    raw = "\n".join(s.text for s in batch)
    user = (
        f"Previously polished context (do not repeat it):\n{prior_context or '(start)'}\n\n"
        f"Raw live transcription fragments to clean up:\n{raw}"
    )
    out = await llm.chat_json(
        cfg.model, SYSTEM_PROMPT, user, SCHEMA, num_ctx=cfg.num_ctx, temperature=cfg.temperature
    )
    return PolishBlock(
        id=block_id,
        t0=batch[0].t0,
        t1=batch[-1].t1,
        text=out["text"].strip(),
        source_segment_ids=[s.id for s in batch],
        model=cfg.model,
        prompt_version=PROMPT_VERSION,
    )


async def run(ctx: JobContext) -> None:
    cfg = ctx.config.steps.polish
    if not cfg.enabled:
        log.info("polish %s: disabled in pipeline config, skipping", ctx.recording_id)
        return
    llm: LlmClient = ctx.params.get("llm", ctx.queue.llm)  # tests inject; pipeline sets queue.llm
    model = ctx.params.get("model", cfg.model)
    cfg = cfg.model_copy(update={"model": model})

    segments = read_final_live_segments(ctx.paths)
    if not segments:
        log.info("polish %s: no finalized live segments yet", ctx.recording_id)
        return

    out_path = ctx.paths.polish(slugify(model))
    existing = [PolishBlock.model_validate(o) for o in read_jsonl(out_path)]
    covered = {sid for b in existing for sid in b.source_segment_ids}
    prior_context = existing[-1].text[-500:] if existing else ""
    had_blocks_before = bool(existing)

    start = datetime.now()
    audio_covered = 0.0
    n = len(existing)
    for batch in batch_segments(segments, cfg.batch_seconds):
        if all(s.id in covered for s in batch):
            continue
        batch = [s for s in batch if s.id not in covered]
        try:
            block = await polish_batch(llm, cfg, batch, prior_context, block_id=f"pb-{n:04d}")
        except ModelMissingError as e:
            raise BlockedError(f"{e} — run scripts/pull-models.sh") from e
        append_jsonl(out_path, block.model_dump())
        prior_context = block.text[-500:]
        covered.update(block.source_segment_ids)
        audio_covered += batch[-1].t1 - batch[0].t0
        n += 1

    wall = (datetime.now() - start).total_seconds()
    if audio_covered > 0:
        await ctx.queue.record_rtf(
            ctx, engine="llm", model=model, wall_s=wall, audio_s=audio_covered
        )

    # Working title: generated from the first polished text, then refreshed
    # exactly once when ~2 minutes of audio are covered (a title generation
    # takes 20-30 s, so an earlier refresh collides with the first one).
    from limitlesser.stages import title

    blocks_now = [PolishBlock.model_validate(o) for o in read_jsonl(out_path)]
    if blocks_now:
        covered = blocks_now[-1].t1
        previous = title.title_audio_s(ctx)
        first_needed = not had_blocks_before and title.title_source(ctx) == "none"
        refresh_due = title.title_source(ctx) == "prelim" and previous < 110 <= covered
        if first_needed or refresh_due:
            text = " ".join(b.text for b in blocks_now)[:2500]
            await title.maybe_generate(ctx, "prelim", text, refresh=True, audio_s=covered)
