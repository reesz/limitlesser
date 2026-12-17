"""Summarize stage: topic/chapter segmentation over polished blocks (preliminary)
or the speaker-merged final transcript (final)."""

import asyncio
import json
import logging
from datetime import datetime

from limitlesser.engines.llm import LlmClient, ModelMissingError
from limitlesser.models import (
    Chapter,
    MergedTranscript,
    PolishBlock,
    Provenance,
    Summary,
    Topic,
)
from limitlesser.output_language import (
    OutputLanguage,
    generated_output_language_instruction,
)
from limitlesser.paths import atomic_write_json, read_jsonl, slugify
from limitlesser.queue import BlockedError, JobContext

log = logging.getLogger(__name__)

PROMPT_VERSION = 5

_PROMPT_PREFIX = (
    "You segment a conversation transcript into top-level topics and finer "
    "chapters. A topic is one thematic phase of the conversation — when the "
    "subject shifts, even briefly, start a NEW topic or chapter; never wrap "
    "an entire conversation in a single catch-all topic or chapter. Follow "
    "the span targets given with the transcript. "
)
_LEGACY_AUTOMATIC_LANGUAGE_RULE = (
    "Language rule: write each "
    "title, one_liner and summary in the language the corresponding section "
    "itself is spoken in — German sections get German titles and summaries, "
    "English sections English ones; never default to English for German "
    "content."
)
_PROMPT_SUFFIX = (
    " Use ONLY the provided text — do not invent content. Topic "
    "titles at most 60 characters, one_liner at most 120 characters. Every "
    "chapter must reference the ids of the input blocks it covers, contiguous "
    "and non-overlapping, in chronological order."
)


def system_prompt(output_language: OutputLanguage | None) -> str:
    language_rule = generated_output_language_instruction(
        output_language, _LEGACY_AUTOMATIC_LANGUAGE_RULE
    )
    return _PROMPT_PREFIX + language_rule + _PROMPT_SUFFIX


SYSTEM_PROMPT = system_prompt(None)

# Target chapter length per granularity setting (topics are ~4 chapters).
GRANULARITY_CHAPTER_S = {"fine": 45.0, "medium": 150.0, "coarse": 450.0}


def _span_guidance(total_s: float, granularity: str) -> str:
    target = GRANULARITY_CHAPTER_S.get(granularity, 150.0)
    # Short recordings still deserve several chapters: cap the span at a
    # quarter of the recording (floor 20 s).
    chapter_s = max(20.0, min(target, total_s / 4))
    topic_s = min(max(chapter_s * 2, 4 * chapter_s), max(total_s, chapter_s * 2))
    n_chapters = max(2, round(total_s / chapter_s)) if total_s > 40 else 1
    return (
        f"Span targets: this recording is {total_s:.0f} seconds long. Aim for "
        f"chapters of roughly {chapter_s:.0f} seconds and topics of roughly "
        f"{topic_s:.0f} seconds — about {n_chapters} chapters overall."
    )


SCHEMA = {
    "type": "object",
    "properties": {
        "topics": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "title": {"type": "string"},
                    "one_liner": {"type": "string"},
                    "chapters": {
                        "type": "array",
                        "items": {
                            "type": "object",
                            "properties": {
                                "title": {"type": "string"},
                                "summary": {"type": "string"},
                                "unit_ids": {"type": "array", "items": {"type": "string"}},
                            },
                            "required": ["title", "summary", "unit_ids"],
                        },
                    },
                },
                "required": ["title", "one_liner", "chapters"],
            },
        }
    },
    "required": ["topics"],
}

Unit = tuple[str, float, float, str]  # (id, t0, t1, text)

# Long conversations are summarized in bounded windows: one giant structured
# output invites repetition/degeneration in local models (observed on a 64-min
# soak: topics collapsed into copy-paste after ~30 min of output coverage).
WINDOW_S = 600.0
# A window that still degenerates (truncated JSON) is retried hotter —
# temperature breaks token-level repetition loops — then skipped gracefully.
RETRY_TEMPERATURES = [0.5, 0.8]


def _split_windows(units: list[Unit], window_s: float = WINDOW_S) -> list[list[Unit]]:
    windows: list[list[Unit]] = []
    current: list[Unit] = []
    for unit in units:
        if current and unit[2] - current[0][1] > window_s:
            windows.append(current)
            current = []
        current.append(unit)
    if current:
        windows.append(current)
    return windows


def _parse_topics(out: dict, spans: dict, start_index: int) -> list[Topic]:
    topics: list[Topic] = []
    for t in out.get("topics", []):
        ti = start_index + len(topics)
        chapters: list[Chapter] = []
        for ci, c in enumerate(t.get("chapters", [])):
            valid_ids = [uid for uid in c.get("unit_ids", []) if uid in spans]
            if not valid_ids:
                continue
            chapters.append(
                Chapter(
                    id=f"ch-{ti + 1}-{ci + 1}",
                    title=c["title"].strip()[:120],
                    summary=c["summary"].strip(),
                    t0=min(spans[u][0] for u in valid_ids),
                    t1=max(spans[u][1] for u in valid_ids),
                    block_ids=valid_ids,
                )
            )
        if not chapters:
            continue
        topics.append(
            Topic(
                id=f"tp-{ti + 1}",
                title=t["title"].strip()[:120],
                one_liner=t["one_liner"].strip()[:200],
                t0=min(c.t0 for c in chapters),
                t1=max(c.t1 for c in chapters),
                chapters=chapters,
            )
        )
    return topics


def _merge_adjacent_same_title(topics: list[Topic]) -> list[Topic]:
    merged: list[Topic] = []
    for topic in topics:
        if merged and merged[-1].title.casefold() == topic.title.casefold():
            prev = merged[-1]
            prev.chapters.extend(topic.chapters)
            prev.t1 = max(prev.t1, topic.t1)
        else:
            merged.append(topic)
    return merged


async def build_summary(
    llm: LlmClient,
    model: str,
    num_ctx: int,
    temperature: float,
    units: list[Unit],
    kind: str,
    granularity: str = "medium",
    output_language: OutputLanguage | None = None,
) -> Summary:
    from limitlesser.engines.llm import LlmOutputError

    total_s = max(t1 for _, _, t1, _ in units) - min(t0 for _, t0, _, _ in units)
    guidance = _span_guidance(total_s, granularity)

    topics: list[Topic] = []
    skipped = 0
    for window in _split_windows(units):
        lines = [f"[{uid}] ({t0:.0f}s–{t1:.0f}s) {text}" for uid, t0, t1, text in window]
        user = guidance + "\n\nTranscript blocks:\n" + "\n".join(lines)
        out = None
        for temp in [temperature, *RETRY_TEMPERATURES]:
            try:
                out = await llm.chat_json(
                    model,
                    system_prompt(output_language),
                    user,
                    SCHEMA,
                    num_ctx=num_ctx,
                    temperature=temp,
                )
                break
            except LlmOutputError as e:
                log.warning(
                    "summary window %.0f–%.0fs degenerated at temp %.1f: %s",
                    window[0][1],
                    window[-1][2],
                    temp,
                    e,
                )
        if out is None:
            skipped += 1
            continue
        spans = {uid: (t0, t1) for uid, t0, t1, _ in window}
        topics.extend(_parse_topics(out, spans, start_index=len(topics)))

    provenance_params = {}
    if output_language is not None:
        provenance_params["output_language"] = output_language
    if skipped:
        provenance_params["skipped_windows"] = skipped
    provenance = Provenance(
        engine="llm",
        model=model,
        params=provenance_params,
        prompt_version=PROMPT_VERSION,
    )
    return Summary(
        kind=kind,  # type: ignore[arg-type]
        topics=_merge_adjacent_same_title(topics),
        provenance=provenance,
    )


async def _text_overrides(ctx: JobContext) -> dict[tuple[str, str], str]:
    """User corrections to transcript text (edit overlays), by (type, id)."""
    return {
        (e.target_type, e.target_id): e.value
        for e in await ctx.db.edits_for_recording(ctx.recording_id)
        if e.field == "text"
    }


def _units_from_polish(
    ctx: JobContext, model_slug: str, overrides: dict[tuple[str, str], str]
) -> list[Unit]:
    path = ctx.paths.polish(model_slug)
    candidates = [path] if path.exists() else sorted((ctx.paths.base / "polish").glob("*.jsonl"))
    for p in candidates:
        blocks = [PolishBlock.model_validate(o) for o in read_jsonl(p)]
        if blocks:
            return [(b.id, b.t0, b.t1, overrides.get(("block", b.id), b.text)) for b in blocks]
    # No polish output (e.g. polish disabled for the high-accuracy mac_batch live
    # mode) — summarize directly over finalized live segments.
    from limitlesser.stages.polish import read_final_live_segments

    return [
        (s.id, s.t0, s.t1, overrides.get(("segment", s.id), s.text))
        for s in read_final_live_segments(ctx.paths)
    ]


def _units_from_merged(ctx: JobContext, overrides: dict[tuple[str, str], str]) -> list[Unit]:
    if not ctx.paths.merged.exists():
        return []
    merged = MergedTranscript.model_validate(json.loads(ctx.paths.merged.read_text()))
    return [
        (s.id, s.t0, s.t1, f"{s.speaker}: {overrides.get(('segment', s.id), s.text)}")
        for s in merged.segments
    ]


async def _run(ctx: JobContext, kind: str) -> None:
    cfg = ctx.config.steps.summarize
    model = ctx.params.get("model", cfg.model)
    llm: LlmClient = ctx.params.get("llm", ctx.queue.llm)

    overrides = await _text_overrides(ctx)
    units = (
        _units_from_polish(ctx, slugify(ctx.config.steps.polish.model), overrides)
        if kind == "preliminary"
        else _units_from_merged(ctx, overrides)
    )
    if not units:
        log.info("summarize_%s %s: no input units, skipping", kind, ctx.recording_id)
        return

    start = datetime.now()
    rec = await ctx.db.get_recording(ctx.recording_id)
    output_language = rec.output_language if rec else None
    try:
        summary = await build_summary(
            llm,
            model,
            cfg.num_ctx,
            cfg.temperature,
            units,
            kind,
            granularity=cfg.granularity,
            output_language=output_language,
        )
    except ModelMissingError as e:
        raise BlockedError(f"{e} — run scripts/pull-models.sh") from e

    wall = (datetime.now() - start).total_seconds()
    summary.provenance.wall_s = round(wall, 3)
    summary.provenance.finished_at = datetime.now().isoformat(timespec="seconds")

    from limitlesser.stages import title

    pending_title: str | None = None
    if kind == "final":
        digest = "\n".join(f"{t.title}: {t.one_liner}" for t in summary.topics)
        pending_title = await title.generate_candidate(
            ctx,
            "final",
            digest or units[0][3],
            refresh=bool(ctx.params.get("force", False)),
        )

    audio_s = max(t1 for _, _, t1, _ in units) - min(t0 for _, t0, _, _ in units)
    if audio_s > 0:
        await ctx.queue.record_rtf(ctx, engine="llm", model=model, wall_s=wall, audio_s=audio_s)

    # Publish last, shielded: a cancel before this point leaves title and
    # summary fully untouched; once publication starts it runs to completion,
    # so the two never come from different generations.
    async def _publish() -> None:
        if pending_title is not None:
            await title.apply_title(ctx, pending_title, "final")
        atomic_write_json(ctx.paths.summary(kind, slugify(model)), summary.model_dump())

    await asyncio.shield(_publish())


async def run_preliminary(ctx: JobContext) -> None:
    await _run(ctx, "preliminary")


async def run_final(ctx: JobContext) -> None:
    await _run(ctx, "final")
