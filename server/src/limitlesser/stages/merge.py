"""Merge word-level ASR timestamps with speaker diarization segments.

Pure function, deliberately reimplemented (~50 lines) instead of depending on
whisperX: each word is assigned the speaker whose diarization segment contains
its midpoint (nearest segment as fallback), then consecutive same-speaker words
are regrouped, splitting on speaker change or a silence gap of >2 s.
"""

import json

from limitlesser.models import (
    Diarization,
    FinalTranscript,
    MergedSegment,
    MergedTranscript,
    Provenance,
    Word,
)
from limitlesser.paths import atomic_write_json

GAP_SPLIT_S = 2.0


def _speaker_at(diar: Diarization, t: float) -> str:
    if not diar.segments:
        return "SPEAKER_00"
    for seg in diar.segments:
        if seg.t0 <= t <= seg.t1:
            return seg.speaker
    nearest = min(diar.segments, key=lambda s: min(abs(s.t0 - t), abs(s.t1 - t)))
    return nearest.speaker


def merge_words_speakers(
    final: FinalTranscript,
    diar: Diarization,
    speaker_aliases: dict[str, str] | None = None,
) -> MergedTranscript:
    speaker_aliases = speaker_aliases or {}
    words: list[Word] = []
    for seg in final.segments:
        if seg.words:
            words.extend(seg.words)
        elif seg.text:
            words.append(Word(w=seg.text, t0=seg.t0, t1=seg.t1))
    words.sort(key=lambda w: w.t0)

    merged: list[MergedSegment] = []
    current: list[Word] = []
    current_speaker: str | None = None

    def flush() -> None:
        nonlocal current
        if current:
            merged.append(
                MergedSegment(
                    id=f"ms-{len(merged):04d}",
                    t0=current[0].t0,
                    t1=current[-1].t1,
                    speaker=current_speaker or "SPEAKER_00",
                    text=" ".join(w.w for w in current),
                    words=current,
                )
            )
            current = []

    for word in words:
        speaker = _speaker_at(diar, (word.t0 + word.t1) / 2)
        speaker = speaker_aliases.get(speaker, speaker)
        gap = word.t0 - current[-1].t1 if current else 0.0
        if current and (speaker != current_speaker or gap > GAP_SPLIT_S):
            flush()
        current_speaker = speaker
        current.append(word)
    flush()

    return MergedTranscript(
        segments=merged,
        provenance=Provenance(
            engine="builtin",
            params={
                "asr": final.provenance.engine,
                "asr_model": final.provenance.model,
                "diarization": diar.provenance.engine,
            },
        ),
    )


async def run(ctx) -> None:
    """Stage handler: merge the configured final transcript with diarization."""
    from limitlesser.stages.final_asr import artifact_slug

    cfg = ctx.config.steps.final_asr
    final_path = ctx.paths.final(
        artifact_slug(ctx.params.get("engine", cfg.engine), ctx.params.get("model", cfg.model))
    )
    if not final_path.exists():
        candidates = sorted((ctx.paths.base / "final").glob("*.json"))
        if not candidates:
            raise FileNotFoundError("no final transcript artifact to merge")
        final_path = candidates[0]

    diar_path = ctx.paths.diarization(ctx.config.steps.diarization.engine)
    if not diar_path.exists():
        candidates = sorted((ctx.paths.base / "diarization").glob("*.json"))
        if not candidates:
            raise FileNotFoundError("no diarization artifact to merge")
        diar_path = candidates[0]

    final = FinalTranscript.model_validate(json.loads(final_path.read_text()))
    diar = Diarization.model_validate(json.loads(diar_path.read_text()))
    diar_labels = {segment.speaker for segment in diar.segments}
    canonical_by_speaker_id: dict[str, str] = {}
    speaker_aliases: dict[str, str] = {}
    assignments = await ctx.db.recording_speakers(ctx.recording_id)
    for assignment in sorted(assignments, key=lambda row: row["label"]):
        label = assignment["label"]
        speaker_id = assignment["speaker_id"]
        if label not in diar_labels or speaker_id is None:
            continue
        canonical = canonical_by_speaker_id.setdefault(speaker_id, label)
        speaker_aliases[label] = canonical

    merged = merge_words_speakers(final, diar, speaker_aliases)
    atomic_write_json(ctx.paths.merged, merged.model_dump())

    # Speech density per raw voice, for the "Noise?" hint: paragraphs that
    # are mostly fragments at a low word rate are silence and stray syllables.
    from limitlesser.speaker_rules import FRAGMENT_MAX_WORDS

    stats: dict[str, list] = {}
    for seg in merge_words_speakers(final, diar, {}).segments:
        words = len(seg.words) if seg.words else len(seg.text.split())
        entry = stats.setdefault(seg.speaker, [0, 0, 0.0, 0])
        entry[0] += 1
        entry[1] += words
        entry[2] += max(seg.t1 - seg.t0, 0.0)
        entry[3] += int(words <= FRAGMENT_MAX_WORDS)
    known = {row["label"] for row in assignments}
    for label, (paragraphs, words, seconds, fragments) in stats.items():
        if label in known:
            await ctx.db.update_voice_stats(
                ctx.recording_id,
                label,
                paragraphs=paragraphs,
                words_per_second=round(words / seconds, 3) if seconds > 0 else 0.0,
                fragment_share=round(fragments / paragraphs, 3),
            )
    # A diarized voice with no words at all (nothing to name, nothing to
    # assign) is hidden. Overlays are not applied here, so this never
    # revives a voice — the edits API does that when a paragraph comes back.
    from limitlesser.speakers import settle_empty_voices

    silent = {label: 0 for label in known if label not in stats}
    if silent:
        await settle_empty_voices(
            ctx.db, ctx.recording_id, {**{k: 1 for k in stats}, **silent}, propagate=None
        )
