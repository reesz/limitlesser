"""Overview stage: one general conversation summary per finished recording.

Runs after the final topic/chapter summary: an LLM condenses the whole
conversation into a short gist plus its most important highlights, saved as
its own artifact (summary/overview.<model>.json). The overview text is then
embedded (multilingual model via the LLM backend) and stored per recording —
the basis for semantic library search, so related queries find conversations
even when no literal words match.
"""

import asyncio
import json
import logging
from datetime import datetime

from limitlesser.engines.llm import LlmClient, ModelMissingError
from limitlesser.models import Provenance
from limitlesser.output_language import (
    OutputLanguage,
    generated_output_language_instruction,
)
from limitlesser.paths import atomic_write_json, newest_artifact, slugify
from limitlesser.queue import BlockedError, JobContext

log = logging.getLogger(__name__)

PROMPT_VERSION = 1

SCHEMA = {
    "type": "object",
    "properties": {
        "summary": {"type": "string"},
        "highlights": {"type": "array", "items": {"type": "string"}, "maxItems": 8},
    },
    "required": ["summary", "highlights"],
}

_PROMPT_PREFIX = "You summarize a recorded conversation. "
_LEGACY_AUTOMATIC_LANGUAGE_RULE = (
    "Reply in the conversation's dominant language (German or English)."
)
_PROMPT_SUFFIX = (
    " Return JSON with: summary — 3-5 sentences "
    "capturing what the conversation was about, key decisions and its outcome; "
    "highlights — the 4-8 most important points, decisions or facts, each a "
    "single concise sentence. Plain text only, no markdown."
)


def system_prompt(output_language: OutputLanguage | None) -> str:
    language_rule = generated_output_language_instruction(
        output_language, _LEGACY_AUTOMATIC_LANGUAGE_RULE
    )
    return _PROMPT_PREFIX + language_rule + _PROMPT_SUFFIX


SYSTEM_PROMPT = system_prompt(None)

DIGEST_TRANSCRIPT_CHARS = 6000
DIGEST_MAX_CHARS = 12000


def _digest(ctx: JobContext) -> str:
    """Title + final chapter summaries + transcript head: enough signal for a
    gist without re-reading multi-hour transcripts."""
    parts: list[str] = []
    meta = json.loads(ctx.paths.meta.read_text()) if ctx.paths.meta.exists() else {}
    if meta.get("title"):
        parts.append(f"Title: {meta['title']}")

    chosen = newest_artifact((ctx.paths.base / "summary").glob("final.*.json"))
    if chosen:
        summary = json.loads(chosen.read_text())
        for topic in summary.get("topics", []):
            parts.append(f"- {topic['title']}: {topic.get('one_liner', '')}")
            for chapter in topic.get("chapters", []):
                parts.append(f"  - {chapter['title']}: {chapter['summary']}")

    if ctx.paths.merged.exists():
        segments = json.loads(ctx.paths.merged.read_text())["segments"]
        transcript = " ".join(s["text"] for s in segments)
        parts.append(f"Transcript (start): {transcript[:DIGEST_TRANSCRIPT_CHARS]}")

    return "\n".join(parts)[:DIGEST_MAX_CHARS]


async def run(ctx: JobContext) -> None:
    cfg = ctx.config.steps.overview
    if not cfg.enabled:
        log.info("overview %s: disabled, skipping", ctx.recording_id)
        return
    model = ctx.params.get("model", cfg.model)
    llm: LlmClient = ctx.params.get("llm", ctx.queue.llm)
    out_path = ctx.paths.summary("overview", slugify(model))
    rec = await ctx.db.get_recording(ctx.recording_id)
    output_language = rec.output_language if rec else None

    # Idempotent: keep an existing overview (e.g. embedding retry after the
    # embed model was missing) instead of paying for the LLM pass again.
    fresh = not (out_path.exists() and not ctx.params.get("force", False))
    if not fresh:
        data = json.loads(out_path.read_text())
    else:
        digest = _digest(ctx)
        if not digest.strip():
            log.info("overview %s: nothing to summarize yet, skipping", ctx.recording_id)
            return
        start = datetime.now()
        try:
            data = await llm.chat_json(
                model,
                system_prompt(output_language),
                digest,
                SCHEMA,
                num_ctx=ctx.config.steps.summarize.num_ctx,
                temperature=0.2,
            )
        except ModelMissingError as e:
            raise BlockedError(f"{e} — run scripts/pull-models.sh") from e
        if not isinstance(data, dict):
            data = {}
        data = {
            "summary": str(data.get("summary", "")).strip(),
            "highlights": [str(h).strip() for h in data.get("highlights", []) if str(h).strip()],
            "provenance": Provenance(
                engine="llm",
                model=model,
                params=(
                    {"output_language": output_language} if output_language is not None else {}
                ),
                prompt_version=PROMPT_VERSION,
                wall_s=round((datetime.now() - start).total_seconds(), 3),
                finished_at=datetime.now().isoformat(timespec="seconds"),
            ).model_dump(),
        }

    meta = json.loads(ctx.paths.meta.read_text()) if ctx.paths.meta.exists() else {}
    # Embed what the user actually sees: overlay summary/key-point edits onto
    # the embed text (deleted key points drop out). The published artifact
    # stays purely generated — overlays never leak into artifacts.
    edits = await ctx.db.edits_for_recording(ctx.recording_id)
    overlay = {(e.target_type, e.target_id, e.field): e.value for e in edits}
    summary_text = overlay.get(("overview", ctx.recording_id, "summary"), data.get("summary", ""))
    key_points = [
        overlay.get(("key_point", f"kp-{i}", "text"), text)
        for i, text in enumerate(data.get("highlights", []), 1)
    ]
    embed_text = "\n".join(
        [meta.get("title", ""), summary_text, *[k for k in key_points if k.strip()]]
    ).strip()
    vector: list[float] | None = None
    blocked: BlockedError | None = None
    if embed_text:
        try:
            vector = await llm.embed(cfg.embed_model, cfg.embed_document_prefix + embed_text[:4000])
        except ModelMissingError as e:
            # Publish the overview anyway; the retry only needs the embedding.
            blocked = BlockedError(f"{e} — ollama pull {cfg.embed_model}")

    # Publish last, shielded: a cancel before this point leaves the previous
    # artifact untouched; once publication starts it runs to completion, so
    # artifact and search vector never come from different generations.
    async def _publish() -> None:
        if fresh:
            atomic_write_json(out_path, data)
        if vector is not None:
            await ctx.db.upsert_recording_embedding(ctx.recording_id, cfg.embed_model, vector)

    await asyncio.shield(_publish())
    if blocked is not None:
        raise blocked
