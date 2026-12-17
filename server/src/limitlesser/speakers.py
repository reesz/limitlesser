"""Recurring-speaker registry v2: confirmed samples, window-level
identification, claims inside merged clusters, and retroactive relabel
propagation.

A registry speaker is the set of voice samples a person confirmed (one per
naming, so one per device / room / language). A detected voice links only
when its centroid AND most of its windows agree with a sample; weaker
matches become suggestions; a cluster that merely contains a known speaker
is split by claiming that speaker's windows. See
docs/concepts/speakers.md.
"""

import json
import logging
import math
import uuid
from collections.abc import Awaitable, Callable
from dataclasses import dataclass, field

import numpy as np

from limitlesser import speaker_rules as rules
from limitlesser.config import DiarizationStep
from limitlesser.db import Database
from limitlesser.diar_windows import (
    DiarizeOutput,
    WindowEmbeddings,
    build_segments,
    load_windows,
    next_label_name,
    save_windows,
)
from limitlesser.models import Diarization
from limitlesser.paths import RecordingPaths, atomic_write_json

log = logging.getLogger(__name__)

Propagator = Callable[[int | None], Awaitable[list[str]]]
HUMAN, AUTO, CLAIM, NOISE, EMPTY = "human", "auto", "claim", "noise", "empty"
MAX_CLAIM_ROUNDS = 6


def cosine(a: list[float], b: list[float]) -> float:
    if len(a) != len(b) or not a:
        return 0.0
    dot = sum(x * y for x, y in zip(a, b, strict=True))
    na = math.sqrt(sum(x * x for x in a))
    nb = math.sqrt(sum(x * x for x in b))
    if na == 0.0 or nb == 0.0:
        return 0.0
    return dot / (na * nb)


@dataclass
class IdentifyResult:
    changed_windows: bool = False
    decisions: dict[str, str] = field(default_factory=dict)


async def _owner(db: Database, rec_id: str) -> int | None:
    rec = await db.get_recording(rec_id)
    return rec.user_id if rec else None


async def _samples(db: Database, owner: int | None) -> list[rules.Sample]:
    return [
        rules.Sample(
            id=r["id"],
            speaker_id=r["speaker_id"],
            embedding=np.array(json.loads(r["embedding"]), np.float32),
            weak=bool(r["weak"]),
        )
        for r in await db.speaker_samples_for_owner(owner)
    ]


# -- registration after diarization --------------------------------------------


async def register_recording(
    db: Database,
    rec_id: str,
    output: DiarizeOutput,
    *,
    paths: RecordingPaths,
    engine: str,
    cfg: DiarizationStep,
) -> IdentifyResult:
    """Store a fresh diarization's voices, keep human links whose label still
    sounds like the same voice, then identify. The sample a human link
    produced stays in the registry either way (it is that person's voice
    regardless of which label a re-run gave it)."""
    diar, windows = output.diarization, output.windows
    seg_durations: dict[str, float] = {}
    for seg in diar.segments:
        seg_durations[seg.speaker] = seg_durations.get(seg.speaker, 0.0) + (seg.t1 - seg.t0)
    labels = set(seg_durations) | set(diar.centroids)
    if windows is not None:
        labels |= set(windows.names)
    previous = {r["label"]: r for r in await db.recording_speaker_rows(rec_id)}
    for label in sorted(labels):
        embedding = diar.centroids.get(label)
        duration = round(seg_durations.get(label, 0.0), 3)
        if windows is not None and label in windows.names and len(windows.indices(label)):
            embedding = windows.centroid(label)
            duration = windows.duration(label)
        prev = previous.get(label)
        speaker_id = similarity = origin = None
        if prev and prev["origin"] in (HUMAN, NOISE):
            same_voice = (
                embedding is None
                or prev["embedding"] is None
                or cosine(embedding, json.loads(prev["embedding"])) >= cfg.link_threshold
            )
            if same_voice and prev["origin"] == HUMAN and prev["speaker_id"]:
                speaker_id, similarity, origin = prev["speaker_id"], 1.0, HUMAN
            elif same_voice and prev["origin"] == NOISE:
                origin = NOISE
        await db.upsert_recording_speaker(
            rec_id,
            label,
            embedding=embedding,
            duration_s=duration,
            speaker_id=speaker_id,
            similarity=similarity,
            origin=origin,
        )
    for label in set(previous) - labels:
        if not label.startswith("manual-"):
            await db.delete_recording_speaker(rec_id, label)
    return await identify_recording(db, rec_id, paths=paths, engine=engine, cfg=cfg)


# -- identification -----------------------------------------------------------


async def identify_recording(
    db: Database,
    rec_id: str,
    *,
    paths: RecordingPaths,
    engine: str,
    cfg: DiarizationStep,
) -> IdentifyResult:
    """Decide every non-human voice of a recording from its stored windows
    against the owner's samples; split known speakers out of mixed clusters
    and rewrite the diarization artifacts when windows moved."""
    result = IdentifyResult()
    windows = load_windows(paths.diarization_windows(engine))
    if windows is None:
        log.info("identify %s: no windows artifact, nothing to do", rec_id)
        return result
    owner = await _owner(db, rec_id)
    samples = await _samples(db, owner)
    rejections = await db.rejections_for_recording(rec_id)
    rcfg = cfg.rules()
    rows = {r["label"]: r for r in await db.recording_speaker_rows(rec_id)}
    changed = False
    for label in list(windows.names):
        row = rows.get(label)
        if row is None or row["origin"] in (HUMAN, NOISE, EMPTY):
            continue
        rejected = frozenset(rejections.get(label, set()))
        decision = None
        for _ in range(MAX_CLAIM_ROUNDS):
            idx = windows.indices(label)
            if len(idx) == 0:
                break
            score = rules.score_voice(windows.e[idx].astype(np.float32), samples, rejected)
            decision = rules.decide(score, rules.speech_seconds(windows.t[idx]), rcfg)
            if decision.kind not in (rules.MIXED, rules.NONE) or not score.speakers:
                break
            claimed = _claim(windows, idx, score, rcfg)
            if claimed is None:
                break
            new_label, speaker_id, similarity, agreement = claimed
            changed = True
            await db.upsert_recording_speaker(
                rec_id,
                new_label,
                embedding=windows.centroid(new_label),
                duration_s=windows.duration(new_label),
                speaker_id=speaker_id,
                similarity=similarity,
                origin=CLAIM,
                agreement=agreement,
            )
            result.decisions[new_label] = CLAIM
        if len(windows.all_indices(label)) == 0:
            await db.delete_recording_speaker(rec_id, label)
            result.decisions[label] = "removed"
            continue
        if decision is not None:
            await _apply(db, rec_id, label, decision)
            result.decisions[label] = decision.kind
    if changed:
        _rewrite_artifacts(paths, engine, windows)
        _, centroids, durations = build_segments(windows)
        for label, duration in durations.items():
            await db.update_voice_fingerprint(
                rec_id, label, embedding=centroids.get(label), duration_s=duration
            )
        result.changed_windows = True
    return result


def _claim(
    windows: WindowEmbeddings, idx: np.ndarray, score: rules.VoiceScore, rcfg: rules.RuleConfig
) -> tuple[str, str, float, float] | None:
    """Move the runs claimed by the best-matching speaker (that has any)
    into a new label. Returns (label, speaker_id, similarity, agreement)."""
    for speaker_id, sc in sorted(score.speakers.items(), key=lambda kv: -kv[1].centroid):
        runs = rules.claim_runs(sc.per_window, windows.t[idx], rcfg)
        if not runs:
            continue
        local = np.concatenate([np.arange(a, b + 1) for a, b in runs])
        take = idx[local]
        new_label = next_label_name(windows.names)
        windows.names.append(new_label)
        windows.labels[take] = windows.names.index(new_label)
        e = windows.e[take].astype(np.float32)
        similarity = float(rules.unit(e.mean(0)) @ rules.unit(sc.sample_embedding))
        agreement = float(np.mean(sc.per_window[local] >= rcfg.window_agree_threshold))
        return new_label, speaker_id, round(similarity, 4), round(agreement, 4)
    return None


def _rewrite_artifacts(paths: RecordingPaths, engine: str, windows: WindowEmbeddings) -> None:
    segments, centroids, _ = build_segments(windows)
    diar_path = paths.diarization(engine)
    diar = Diarization.model_validate(json.loads(diar_path.read_text()))
    diar.segments = segments
    diar.centroids = centroids
    diar.num_speakers = len({s.speaker for s in segments})
    atomic_write_json(diar_path, diar.model_dump())
    save_windows(paths.diarization_windows(engine), windows)


async def _apply(db: Database, rec_id: str, label: str, decision: rules.Decision) -> None:
    """Write one decision — unless the voice left the automatic states while
    identification ran (named, marked noise or hidden by an edit): the
    decision came from a stale snapshot and the human wins."""
    if decision.kind == rules.LINKED:
        await db.set_voice_state(
            rec_id,
            label,
            speaker_id=decision.speaker_id,
            similarity=decision.similarity,
            agreement=decision.agreement,
            origin=AUTO,
            suggested_speaker_id=None,
            suggested_similarity=None,
            only_automatic=True,
        )
    elif decision.kind in (rules.SUGGESTED, rules.MIXED):
        # A mixed cluster that could not be split still points at the best
        # speaker: they are in there somewhere.
        await db.set_voice_state(
            rec_id,
            label,
            speaker_id=None,
            similarity=None,
            agreement=decision.agreement,
            origin=None,
            suggested_speaker_id=decision.speaker_id,
            suggested_similarity=decision.similarity,
            only_automatic=True,
        )
    else:
        await db.set_voice_state(
            rec_id,
            label,
            speaker_id=None,
            similarity=None,
            agreement=decision.agreement,
            origin=None,
            suggested_speaker_id=None,
            suggested_similarity=None,
            only_automatic=True,
        )


# -- propagation --------------------------------------------------------------


async def propagate_for_owner(
    db: Database,
    owner: int | None,
    *,
    paths_for: Callable[[str], RecordingPaths],
    engine: str,
    enqueue: Callable[[str, str], Awaitable[object]],
) -> list[str]:
    """Queue a relabel for every recording of this owner that still has a
    voice automatic identification may change and that has stored windows."""
    queued: list[str] = []
    for rec_id in await db.recordings_with_open_voices(owner):
        if paths_for(rec_id).diarization_windows(engine).exists():
            await enqueue(rec_id, "relabel")
            queued.append(rec_id)
    return queued


# -- human actions ------------------------------------------------------------


async def assign(
    db: Database,
    rec_id: str,
    label: str,
    *,
    name: str | None = None,
    speaker_id: str | None = None,
    force_new: bool = False,
    cfg: DiarizationStep,
    propagate: Propagator | None,
) -> dict:
    """Give a detected voice a name (or link it to an existing speaker).

    Naming rules: a name that already belongs to another registry speaker
    RELINKS this voice to that speaker ("this is Ben" must never rename
    Alex); a fresh name renames a human-linked speaker in place (spelling
    fix, shows up everywhere) or enrolls a new registry speaker — an
    automatic link is only a guess, so a fresh name never renames it.
    force_new links or creates but never renames. Every path ends with a
    human link plus a confirmed sample (when the voice has a fingerprint).
    """
    if name is not None:
        name = name.strip()
        if not name:
            raise ValueError("speaker name must not be empty")
    rec = await db.get_recording(rec_id)
    owner = rec.user_id if rec else None
    row = await db.get_recording_speaker(rec_id, label)
    if row is None:
        # Diarization hasn't run (or a manual label) — still allow naming so
        # the edit isn't lost; there's just no fingerprint to enroll yet.
        await db.upsert_recording_speaker(rec_id, label, embedding=None, duration_s=0.0)
        row = await db.get_recording_speaker(rec_id, label)
    target: str | None = None
    if speaker_id is not None:
        target_speaker = await db.get_speaker(speaker_id)
        # The target must belong to exactly this recording's owner, None
        # included — a foreign speaker id must not leak into another registry.
        if target_speaker is None or target_speaker["user_id"] != owner:
            raise KeyError(speaker_id)
        target = speaker_id
    elif name:
        existing = await db.find_speaker_by_name(name, owner)
        current = row["speaker_id"] if row["origin"] == HUMAN else None
        if not force_new and current and (existing is None or existing["id"] == current):
            await db.rename_speaker(current, name)
            target = current
        elif existing:
            target = existing["id"]
        else:
            target = f"sp-{uuid.uuid4().hex[:8]}"
            try:
                await db.create_speaker(target, name, owner)
            except Exception:
                # Lost a same-name creation race — link to the winner.
                racer = await db.find_speaker_by_name(name, owner)
                if racer is None:
                    raise
                target = racer["id"]
    if target is not None:
        await db.set_voice_state(
            rec_id,
            label,
            speaker_id=target,
            similarity=1.0,
            agreement=None,
            origin=HUMAN,
            suggested_speaker_id=None,
            suggested_similarity=None,
        )
        if row["embedding"]:
            duration = row["duration_s"] or 0.0
            await db.add_speaker_sample(
                f"ss-{uuid.uuid4().hex[:8]}",
                target,
                rec_id,
                label,
                json.loads(row["embedding"]),
                duration,
                weak=duration < cfg.min_voice_seconds,
                device=rec.device if rec else None,
            )
    await db.prune_orphan_speakers()
    if propagate is not None:
        await propagate(owner)
    return await db.get_recording_speaker_view(rec_id, label) or {}


async def reject(
    db: Database,
    rec_id: str,
    label: str,
    speaker_id: str,
    *,
    cfg: DiarizationStep,
    propagate: Propagator | None,
) -> dict:
    """ "Not this person": remember the rejection for this voice, drop a
    matching suggestion or automatic link, and re-identify."""
    rec = await db.get_recording(rec_id)
    owner = rec.user_id if rec else None
    target = await db.get_speaker(speaker_id)
    if target is None or target["user_id"] != owner:
        raise KeyError(speaker_id)
    row = await db.get_recording_speaker(rec_id, label)
    if row is None:
        raise KeyError(label)
    await db.add_speaker_rejection(rec_id, label, speaker_id)
    if row["origin"] != HUMAN and speaker_id in (row["speaker_id"], row["suggested_speaker_id"]):
        await db.set_voice_state(
            rec_id,
            label,
            speaker_id=None,
            similarity=None,
            agreement=None,
            origin=None,
            suggested_speaker_id=None,
            suggested_similarity=None,
        )
    await db.prune_orphan_speakers()
    if propagate is not None:
        await propagate(owner)
    return await db.get_recording_speaker_view(rec_id, label) or {}


async def learn_from_span(
    db: Database,
    rec_id: str,
    label: str,
    span: tuple[float, float],
    *,
    segment_id: str,
    paths: RecordingPaths,
    engine: str,
    cfg: DiarizationStep,
    propagate: Propagator | None,
) -> bool:
    """A paragraph handed to a linked voice/person becomes a confirmed sample
    of that speaker, built from the windows inside the paragraph's span.
    Returns False when there is nothing to learn (label not linked, no
    windows artifact, span too short)."""
    windows = load_windows(paths.diarization_windows(engine))
    if windows is None:
        return False
    t0, t1 = span
    # Handing the paragraph to any voice un-marks a silence flag on it.
    if windows.mark_span(t0, t1, False):
        await _save_windows_and_fingerprints(db, rec_id, paths, engine, windows)
    row = await db.get_recording_speaker(rec_id, label)
    speaker_id = row["speaker_id"] if row else None
    if not speaker_id:
        return False
    mid = windows.t.mean(axis=1)
    sel = np.flatnonzero((mid >= t0) & (mid <= t1))
    if len(sel) < rules.MIN_RUN_WINDOWS:
        return False
    rec = await db.get_recording(rec_id)
    duration = rules.speech_seconds(windows.t[sel])
    embedding = [round(float(x), 6) for x in windows.e[sel].astype(np.float32).mean(axis=0)]
    await db.add_speaker_sample(
        f"ss-{uuid.uuid4().hex[:8]}",
        speaker_id,
        rec_id,
        f"segment:{segment_id}",
        embedding,
        round(duration, 3),
        weak=duration < cfg.min_voice_seconds,
        device=rec.device if rec else None,
    )
    if propagate is not None:
        await propagate(rec.user_id if rec else None)
    return True


async def _save_windows_and_fingerprints(
    db: Database, rec_id: str, paths: RecordingPaths, engine: str, windows: WindowEmbeddings
) -> None:
    save_windows(paths.diarization_windows(engine), windows)
    _, centroids, durations = build_segments(windows)
    for label, duration in durations.items():
        await db.update_voice_fingerprint(
            rec_id, label, embedding=centroids.get(label), duration_s=duration
        )


async def mark_span_noise(
    db: Database,
    rec_id: str,
    span: tuple[float, float],
    *,
    noise: bool,
    paths: RecordingPaths,
    engine: str,
) -> int:
    """A paragraph marked as silence / not a speaker: its windows keep their
    label (the transcript stays put) but stop counting as that voice.
    Returns how many windows changed."""
    windows = load_windows(paths.diarization_windows(engine))
    if windows is None:
        return 0
    changed = windows.mark_span(span[0], span[1], noise)
    if changed:
        await _save_windows_and_fingerprints(db, rec_id, paths, engine, windows)
    return changed


async def set_voice_noise(
    db: Database,
    rec_id: str,
    label: str,
    noise: bool,
    *,
    propagate: Propagator | None,
) -> dict:
    """Mark a whole voice as silence / not a speaker (never identified,
    never sampled, never claimed) — or restore it, which re-identifies."""
    row = await db.get_recording_speaker(rec_id, label)
    if row is None:
        raise KeyError(label)
    await db.set_voice_noise(rec_id, label, noise)
    await db.prune_orphan_speakers()
    if not noise and propagate is not None:
        await propagate(await _owner(db, rec_id))
    return await db.get_recording_speaker_view(rec_id, label) or {}


async def move_recording(
    db: Database,
    rec_id: str,
    new_user_id: int | None,
    *,
    propagate: Propagator | None,
) -> None:
    """Hand a whole recording to another user. Its voice links, samples and
    rejections belong to the previous owner's registry and must not follow;
    the relabel queued afterwards re-identifies the voices against the new
    owner's speakers."""
    for row in await db.recording_speaker_rows(rec_id):
        if row["speaker_id"] or row["suggested_speaker_id"] or row["origin"] == HUMAN:
            await db.set_voice_state(
                rec_id,
                row["label"],
                speaker_id=None,
                similarity=None,
                agreement=None,
                origin=None,
                suggested_speaker_id=None,
                suggested_similarity=None,
            )
    await db.delete_recording_samples_and_rejections(rec_id)
    await db.set_recording_owner(rec_id, new_user_id)
    await db.prune_orphan_speakers()
    if propagate is not None:
        await propagate(new_user_id)


async def settle_empty_voices(
    db: Database,
    rec_id: str,
    paragraphs_by_label: dict[str, int],
    *,
    propagate: Propagator | None,
) -> list[str]:
    """Hide voices with no paragraph left in the transcript (every one silenced
    or handed to someone else) and revive hidden ones that got a paragraph
    back. Human-named and noise voices are left alone. Returns the labels
    whose state changed."""
    changed: list[str] = []
    revived = False
    for row in await db.recording_speaker_rows(rec_id):
        label = row["label"]
        # Linked voices are never hidden: labels linked to the same person
        # are aliased in the transcript, so a sibling label legitimately has
        # no paragraph under its own name.
        if label.startswith("manual-") or row["origin"] in (HUMAN, NOISE) or row["speaker_id"]:
            continue
        count = paragraphs_by_label.get(label, 0)
        if count == 0 and row["origin"] != EMPTY:
            await db.set_voice_empty(rec_id, label, True)
            changed.append(label)
        elif count > 0 and row["origin"] == EMPTY:
            await db.set_voice_empty(rec_id, label, False)
            changed.append(label)
            revived = True
    if changed:
        await db.prune_orphan_speakers()
    if revived and propagate is not None:
        await propagate(await _owner(db, rec_id))
    return changed
