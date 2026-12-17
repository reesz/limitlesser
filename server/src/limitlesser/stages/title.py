"""Auto-generated recording titles.

Two passes: a working title from the first polished live text (available
seconds after recording starts) and a final title from the full transcript.
A user-edited title always wins and is never overwritten (title_source=user).
"""

import json
import logging

from limitlesser.engines.llm import LlmOutputError, ModelMissingError
from limitlesser.output_language import (
    OutputLanguage,
    generated_output_language_instruction,
)
from limitlesser.paths import atomic_write_json
from limitlesser.queue import JobContext

log = logging.getLogger(__name__)

SCHEMA = {
    "type": "object",
    "properties": {"title": {"type": "string"}},
    "required": ["title"],
}

_PROMPT_PREFIX = (
    "You name audio recordings. Given transcript text, produce ONE very short, "
    "specific title (at most 60 characters). "
)
_LEGACY_AUTOMATIC_LANGUAGE_RULE = "Write the title in the dominant language of the text."
_PROMPT_SUFFIX = " No surrounding quotes, no trailing punctuation. Respond as JSON per the schema."


def system_prompt(output_language: OutputLanguage | None) -> str:
    language_rule = generated_output_language_instruction(
        output_language, _LEGACY_AUTOMATIC_LANGUAGE_RULE
    )
    return _PROMPT_PREFIX + language_rule + _PROMPT_SUFFIX


SYSTEM_PROMPT = system_prompt(None)

# Precedence: none < prelim < final < user.
_RANK = {"none": 0, "prelim": 1, "final": 2, "user": 3}


def title_source(ctx: JobContext) -> str:
    if ctx.paths.meta.exists():
        return json.loads(ctx.paths.meta.read_text()).get("title_source", "none")
    return "none"


def set_title(ctx: JobContext, title: str, source: str, audio_s: float = 0.0) -> None:
    meta = json.loads(ctx.paths.meta.read_text()) if ctx.paths.meta.exists() else {}
    meta["title"] = title
    meta["title_source"] = source
    meta["title_audio_s"] = round(audio_s, 1)
    atomic_write_json(ctx.paths.meta, meta)


def title_audio_s(ctx: JobContext) -> float:
    if ctx.paths.meta.exists():
        return float(json.loads(ctx.paths.meta.read_text()).get("title_audio_s", 0.0))
    return 0.0


async def generate_candidate(
    ctx: JobContext, source: str, text: str, refresh: bool = False
) -> str | None:
    """Generate a title from `text` unless a higher-ranked one exists, but do
    NOT apply it — callers publish it together with their artifact in one
    cancellation-safe sync step. With refresh=True an equal-ranked title is
    regenerated (early working titles improve as more transcript arrives)."""
    cfg = ctx.config.steps.title
    if not cfg.enabled or not text.strip():
        return None
    current = title_source(ctx)
    if _RANK[current] > _RANK[source] or (_RANK[current] == _RANK[source] and not refresh):
        return None
    llm = ctx.params.get("llm", ctx.queue.llm)
    rec = await ctx.db.get_recording(ctx.recording_id)
    output_language = rec.output_language if rec else None
    try:
        out = await llm.chat_json(
            cfg.model,
            system_prompt(output_language),
            f"Transcript:\n{text[:4000]}",
            SCHEMA,
            num_ctx=8192,
            temperature=0.3,
        )
    except (ModelMissingError, LlmOutputError) as e:
        log.warning("title generation (%s) failed for %s: %s", source, ctx.recording_id, e)
        return None
    if not isinstance(out, dict):
        return None
    title = str(out.get("title", "")).strip().strip('"').rstrip(".")[:80]
    return title or None


async def apply_title(ctx: JobContext, title: str, source: str, audio_s: float = 0.0) -> None:
    """Persist a generated title everywhere it lives: meta, db, live socket."""
    set_title(ctx, title, source, audio_s=audio_s)
    await ctx.db.set_recording_fields(ctx.recording_id, title=title)
    if ctx.queue.on_event:
        ctx.queue.on_event({"type": "recording", "recording_id": ctx.recording_id, "title": title})
    log.info("title (%s) for %s: %s", source, ctx.recording_id, title)


async def maybe_generate(
    ctx: JobContext, source: str, text: str, refresh: bool = False, audio_s: float = 0.0
) -> None:
    """Generate and store a title from `text` unless a higher-ranked one exists."""
    title = await generate_candidate(ctx, source, text, refresh=refresh)
    if not title:
        return
    await apply_title(ctx, title, source, audio_s=audio_s)
