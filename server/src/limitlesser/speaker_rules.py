"""Pure decision rules for recurring-speaker identification.

No I/O, no database: a detected voice is a `(N, D)` array of window
embeddings with `(N, 2)` window times; the registry is a list of
human-confirmed `Sample`s. Thresholds were calibrated on 2026-08-29 against
production recordings and fixture podcasts (see
docs/concepts/speakers.md).
"""

from dataclasses import dataclass, field

import numpy as np

LINKED = "linked"
MIXED = "mixed"
SUGGESTED = "suggested"
NONE = "none"

SMOOTH_WINDOWS = 5
MIN_RUN_WINDOWS = 3
# A suggestion needs window evidence: agreement alone above this suggests...
SUGGEST_AGREEMENT = 0.40
# ...and a close centroid suggests only with at least this much agreement.
# Centroid cosine by itself carries no information at that level: a genuine
# cross-device match (0.74) and a same-room stranger (0.78) both sit there
# with ~0 % agreement, while genuine single-sample matches show >= 26 %
# (measured 2026-08-30 on the pendant meeting and the fixture voices).
SUGGEST_MIN_AGREEMENT = 0.15
# A voice whose paragraphs are mostly fragments ("um", "So") at a low word
# rate is probably silence and stray syllables the diarizer swept together.
# Measured 2026-08-30 over every production label: real voices >= 2.12
# words/s with <= 50 % fragments (that 50 % from a two-paragraph voice);
# the pendant fragment label 1.51 words/s, 69 %.
NOISE_MIN_PARAGRAPHS = 5
NOISE_FRAGMENT_SHARE = 0.60
NOISE_WORDS_PER_SECOND = 2.0
FRAGMENT_MAX_WORDS = 2


@dataclass(frozen=True)
class Sample:
    id: str
    speaker_id: str
    embedding: np.ndarray
    weak: bool = False


@dataclass(frozen=True)
class RuleConfig:
    link_threshold: float = 0.85
    suggest_threshold: float = 0.75
    window_agree_threshold: float = 0.65
    agreement_threshold: float = 0.70
    window_claim_threshold: float = 0.70
    min_voice_seconds: float = 12.0


@dataclass
class SpeakerScore:
    speaker_id: str
    sample_id: str
    weak: bool
    centroid: float
    per_window: np.ndarray
    agreement: float
    sample_embedding: np.ndarray = field(default_factory=lambda: np.zeros(0, np.float32))


@dataclass
class VoiceScore:
    speakers: dict[str, SpeakerScore] = field(default_factory=dict)
    best: SpeakerScore | None = None


@dataclass(frozen=True)
class Decision:
    kind: str
    speaker_id: str | None = None
    similarity: float | None = None
    agreement: float | None = None


def unit(v: np.ndarray) -> np.ndarray:
    v = np.asarray(v, dtype=np.float32)
    norm = np.linalg.norm(v, axis=-1, keepdims=True)
    return v / np.where(norm == 0.0, 1.0, norm)


def smooth(scores: np.ndarray, k: int = SMOOTH_WINDOWS) -> np.ndarray:
    """Centred moving mean; edges average over the windows that exist."""
    s = np.asarray(scores, dtype=np.float64)
    n = len(s)
    if n == 0 or k <= 1:
        return s
    half = k // 2
    idx = np.arange(n)
    lo = np.maximum(0, idx - half)
    hi = np.minimum(n, idx + half + 1)
    cumulative = np.concatenate([[0.0], np.cumsum(s)])
    return (cumulative[hi] - cumulative[lo]) / (hi - lo)


def speech_seconds(windows: np.ndarray) -> float:
    """Length of the union of `(t0, t1)` intervals (windows overlap)."""
    w = np.asarray(windows, dtype=np.float64)
    if len(w) == 0:
        return 0.0
    total = 0.0
    start = end = None
    for t0, t1 in w[np.argsort(w[:, 0], kind="stable")]:
        if start is None or t0 > end:
            if start is not None:
                total += end - start
            start, end = t0, t1
        else:
            end = max(end, t1)
    return float(total + (end - start))


def score_voice(
    embeddings: np.ndarray, samples: list[Sample], rejected: frozenset[str] = frozenset()
) -> VoiceScore:
    """Score one voice against every non-rejected sample.

    Per speaker: the best sample by centroid cosine, and per-window scores
    that take the max over that speaker's samples (smoothed over time).
    """
    e = unit(embeddings)
    if len(e) == 0:
        return VoiceScore()
    centroid = unit(e.mean(axis=0))
    per_speaker_windows: dict[str, np.ndarray] = {}
    per_speaker_best: dict[str, tuple[float, Sample]] = {}
    for s in samples:
        if s.speaker_id in rejected:
            continue
        sv = unit(s.embedding)
        win = e @ sv
        cen = float(centroid @ sv)
        prev = per_speaker_windows.get(s.speaker_id)
        per_speaker_windows[s.speaker_id] = win if prev is None else np.maximum(prev, win)
        if s.speaker_id not in per_speaker_best or cen > per_speaker_best[s.speaker_id][0]:
            per_speaker_best[s.speaker_id] = (cen, s)
    out = VoiceScore()
    default_agree = RuleConfig().window_agree_threshold
    for speaker_id, (cen, s) in per_speaker_best.items():
        pw = smooth(per_speaker_windows[speaker_id])
        out.speakers[speaker_id] = SpeakerScore(
            speaker_id=speaker_id,
            sample_id=s.id,
            weak=s.weak,
            centroid=cen,
            per_window=pw,
            agreement=float(np.mean(pw >= default_agree)),
            sample_embedding=np.asarray(s.embedding, dtype=np.float32),
        )
    if out.speakers:
        out.best = max(out.speakers.values(), key=lambda sc: sc.centroid)
    return out


def decide(score: VoiceScore, duration_s: float, cfg: RuleConfig) -> Decision:
    """LINKED needs a close centroid, broad window agreement, enough speech
    and a strong sample; a close centroid without agreement is a MIXED
    cluster; anything moderately close is only SUGGESTED."""
    best = score.best
    if best is None:
        return Decision(NONE)
    agreement = float(np.mean(best.per_window >= cfg.window_agree_threshold))
    best.agreement = agreement
    strong = best.centroid >= cfg.link_threshold
    rounded = (best.speaker_id, round(best.centroid, 4), round(agreement, 4))
    if strong and agreement >= cfg.agreement_threshold:
        if duration_s >= cfg.min_voice_seconds and not best.weak:
            return Decision(LINKED, *rounded)
        return Decision(SUGGESTED, *rounded)
    if strong and agreement >= SUGGEST_MIN_AGREEMENT:
        # Close centroid, too few agreeing windows: the speaker is in there
        # (their share of the cluster shows up as agreement), not the whole
        # cluster. Below the floor the closeness is an averaging artefact.
        return Decision(MIXED, *rounded)
    if agreement >= SUGGEST_AGREEMENT or (
        best.centroid >= cfg.suggest_threshold and agreement >= SUGGEST_MIN_AGREEMENT
    ):
        return Decision(SUGGESTED, *rounded)
    return Decision(NONE, None, rounded[1], rounded[2])


def suspect_noise(
    paragraphs: int | None, words_per_second: float | None, fragment_share: float | None
) -> bool:
    """Offer "Noise?" for a voice that is mostly fragments at a low word rate."""
    if paragraphs is None or words_per_second is None or fragment_share is None:
        return False
    return (
        paragraphs >= NOISE_MIN_PARAGRAPHS
        and fragment_share >= NOISE_FRAGMENT_SHARE
        and words_per_second < NOISE_WORDS_PER_SECOND
    )


def claim_runs(
    per_window: np.ndarray, windows: np.ndarray, cfg: RuleConfig
) -> list[tuple[int, int]]:
    """Maximal runs of consecutive windows whose (already smoothed) score is
    at least the claim threshold, as inclusive index pairs. Short runs are
    dropped and the whole claim is void unless the runs cover
    `min_voice_seconds` of speech."""
    mask = np.asarray(per_window) >= cfg.window_claim_threshold
    runs: list[tuple[int, int]] = []
    start: int | None = None
    for i, on in enumerate(mask):
        if on and start is None:
            start = i
        elif not on and start is not None:
            runs.append((start, i - 1))
            start = None
    if start is not None:
        runs.append((start, len(mask) - 1))
    runs = [(a, b) for a, b in runs if b - a + 1 >= MIN_RUN_WINDOWS]
    if not runs:
        return []
    claimed = np.concatenate([np.asarray(windows)[a : b + 1] for a, b in runs])
    if speech_seconds(claimed) < cfg.min_voice_seconds:
        return []
    return runs
