"""Link / suggest / mixed / claim rules against real CAM++ window embeddings."""

from pathlib import Path

import numpy as np
import pytest

from limitlesser import speaker_rules as rules
from limitlesser.speaker_rules import LINKED, MIXED, NONE, SUGGESTED, RuleConfig, Sample

FIX = Path(__file__).parent / "fixtures" / "speaker_windows.npz"
PAT_IPHONE = ["pat_iphone_a", "pat_iphone_b", "pat_iphone_c", "pat_iphone_d", "pat_iphone_e"]
STRANGERS = [
    "stranger_de1",
    "stranger_de2",
    "stranger_en1",
    "stranger_en2",
    "stranger_en3",
    "stranger_u4",
]
CFG = RuleConfig()


@pytest.fixture(scope="module")
def fx() -> dict[str, np.ndarray]:
    if not FIX.exists():
        pytest.skip("Optional local speaker vectors are unavailable")
    z = np.load(FIX)
    return {k: z[k].astype(np.float32) for k in z.files}


def voice(fx, name):
    return fx[f"{name}_t"], fx[f"{name}_e"]


def sample(fx, name, speaker="sp-pat", weak=False) -> Sample:
    return Sample(id=f"ss-{name}", speaker_id=speaker, embedding=fx[f"{name}_e"].mean(0), weak=weak)


def pat_samples(fx, exclude: str | None = None) -> list[Sample]:
    names = [n for n in PAT_IPHONE if n != exclude] + ["pat_pendant"]
    # One recording contributed two voices (c, d): leave both out together.
    if exclude in ("pat_iphone_c", "pat_iphone_d"):
        names = [n for n in names if n not in ("pat_iphone_c", "pat_iphone_d")]
    return [sample(fx, n) for n in names]


def test_smooth_is_a_centred_mean_with_shrinking_edges() -> None:
    s = rules.smooth(np.array([1.0, 1.0, 1.0, 0.0, 0.0, 0.0]), k=3)
    assert s == pytest.approx([1.0, 1.0, 2 / 3, 1 / 3, 0.0, 0.0])
    assert rules.smooth(np.array([0.5, 0.7]), k=5) == pytest.approx([0.6, 0.6])


def test_speech_seconds_is_the_union_of_overlapping_windows() -> None:
    w = np.array([[0.0, 1.5], [0.6, 2.1], [10.0, 11.5]])
    assert rules.speech_seconds(w) == pytest.approx(2.1 + 1.5)
    assert rules.speech_seconds(np.zeros((0, 2))) == 0.0


@pytest.mark.parametrize("name", PAT_IPHONE)
def test_every_iphone_pat_voice_links_against_other_recordings(fx, name) -> None:
    t, e = voice(fx, name)
    score = rules.score_voice(e, pat_samples(fx, exclude=name))
    d = rules.decide(score, rules.speech_seconds(t), CFG)
    assert d.kind == LINKED, (name, score.best.centroid, score.best.agreement)
    assert d.speaker_id == "sp-pat"
    assert score.best.centroid >= 0.86
    assert score.best.agreement >= 0.80


def test_pendant_pat_links_only_once_a_pendant_sample_exists(fx) -> None:
    t, e = voice(fx, "pat_pendant")
    half = len(e) // 2
    iphone_only = [sample(fx, n) for n in PAT_IPHONE]
    d = rules.decide(rules.score_voice(e[half:], iphone_only), rules.speech_seconds(t[half:]), CFG)
    assert d.kind in (SUGGESTED, NONE)
    with_pendant = iphone_only + [Sample("ss-p", "sp-pat", e[:half].mean(0))]
    d = rules.decide(rules.score_voice(e[half:], with_pendant), rules.speech_seconds(t[half:]), CFG)
    assert d.kind == LINKED and d.similarity >= 0.94


@pytest.mark.parametrize("name", STRANGERS + ["pendant_others", "alex_iphone"])
def test_strangers_never_link(fx, name) -> None:
    t, e = voice(fx, name)
    score = rules.score_voice(e, pat_samples(fx))
    d = rules.decide(score, rules.speech_seconds(t), CFG)
    assert d.kind != LINKED, (name, score.best.centroid, score.best.agreement)
    assert d.kind != MIXED
    assert score.best.agreement <= 0.05


def test_mixed_cluster_is_detected_not_linked(fx) -> None:
    _, pat = voice(fx, "pat_pendant")
    _, oth = voice(fx, "pendant_others")
    n = min(len(pat), len(oth))
    mixed = np.empty((2 * n, pat.shape[1]), np.float32)
    mixed[0::2], mixed[1::2] = pat[:n], oth[:n]
    windows = np.array([[i * 0.6, i * 0.6 + 1.5] for i in range(2 * n)], np.float32)
    score = rules.score_voice(mixed, pat_samples(fx))
    d = rules.decide(score, rules.speech_seconds(windows), CFG)
    assert d.kind == MIXED, (score.best.centroid, score.best.agreement)
    assert score.best.centroid >= 0.85 and score.best.agreement < 0.70


def test_claims_recover_pendant_pat_with_little_contamination(fx) -> None:
    _, fe = voice(fx, "pat_pendant")
    _, oe = voice(fx, "pendant_others")
    half = len(fe) // 2
    samples = [sample(fx, n) for n in PAT_IPHONE] + [Sample("ss-p", "sp-pat", fe[:half].mean(0))]
    # Alternate 10-window blocks of held-out Pat and other people on a synthetic timeline.
    blocks, truth = [], []
    fi, oi = half, 0
    while fi + 10 <= len(fe) and oi + 10 <= len(oe):
        blocks.append(fe[fi : fi + 10])
        truth += [True] * 10
        fi += 10
        blocks.append(oe[oi : oi + 10])
        truth += [False] * 10
        oi += 10
    e = np.concatenate(blocks)
    truth = np.array(truth)
    windows = np.array([[i * 0.6, i * 0.6 + 1.5] for i in range(len(e))], np.float32)
    score = rules.score_voice(e, samples)
    runs = rules.claim_runs(score.speakers["sp-pat"].per_window, windows, CFG)
    claimed = np.zeros(len(e), bool)
    for a, b in runs:
        claimed[a : b + 1] = True
    assert claimed.sum() > 0
    assert claimed[truth].mean() >= 0.60  # recall of Pat windows
    assert claimed[~truth].mean() <= 0.05  # contamination


def test_claims_need_min_speech_and_min_run_length() -> None:
    windows = np.array([[i * 0.6, i * 0.6 + 1.5] for i in range(40)], np.float32)
    per_window = np.zeros(40)
    per_window[5:7] = 0.9  # 2-window run: too short
    assert rules.claim_runs(per_window, windows, CFG) == []
    per_window[:] = 0.0
    per_window[10:14] = 0.9  # 4 windows ≈ 3.3 s < 12 s
    assert rules.claim_runs(per_window, windows, CFG) == []
    per_window[:] = 0.0
    per_window[0:25] = 0.9  # 25 windows ≈ 15.9 s
    assert rules.claim_runs(per_window, windows, CFG) == [(0, 24)]


def test_rejected_speaker_is_not_a_candidate(fx) -> None:
    t, e = voice(fx, "pat_iphone_a")
    score = rules.score_voice(
        e, pat_samples(fx, exclude="pat_iphone_a"), rejected=frozenset({"sp-pat"})
    )
    assert score.best is None
    assert rules.decide(score, rules.speech_seconds(t), CFG).kind == NONE


def test_weak_sample_or_short_voice_only_suggests(fx) -> None:
    t, e = voice(fx, "pat_iphone_a")
    weak = [
        Sample(s.id, s.speaker_id, s.embedding, weak=True)
        for s in pat_samples(fx, exclude="pat_iphone_a")
    ]
    assert rules.decide(rules.score_voice(e, weak), rules.speech_seconds(t), CFG).kind == SUGGESTED
    strong = pat_samples(fx, exclude="pat_iphone_a")
    assert rules.decide(rules.score_voice(e[:8], strong), 5.0, CFG).kind == SUGGESTED


def test_close_centroid_without_window_agreement_is_not_a_suggestion(fx) -> None:
    """Same-room strangers score 0.76–0.85 against a sample recorded in that
    room, and a cross-device genuine voice scores 0.74 against iPhone samples:
    both with ~0 % agreement. Neither is worth a "Maybe X?"."""
    pt, pe = voice(fx, "pat_pendant")
    half = len(pe) // 2
    pendant_sample = Sample("ss-p", "sp-pat", pe[:half].mean(0))
    ot, oe = voice(fx, "pendant_others")
    d = rules.decide(rules.score_voice(oe, [pendant_sample]), rules.speech_seconds(ot), CFG)
    assert d.kind == NONE, (d,)
    iphone = [sample(fx, n) for n in PAT_IPHONE]
    d = rules.decide(rules.score_voice(pe[half:], iphone), rules.speech_seconds(pt[half:]), CFG)
    assert d.kind == NONE
    # A genuine same-device voice against a single sample still suggests.
    t, e = voice(fx, "pat_iphone_a")
    d = rules.decide(
        rules.score_voice(e, [sample(fx, "pat_iphone_c")]), rules.speech_seconds(t), CFG
    )
    assert d.kind == SUGGESTED and d.agreement >= 0.15


def test_close_centroid_from_averaging_alone_is_neither_mixed_nor_suggested() -> None:
    """Windows individually far from a sample (cos 0.5 each) average to a
    centroid almost on top of it — the far-field artefact behind the
    "Maybe Steven?" rows. Without agreeing windows it is nothing."""
    rng = np.random.default_rng(0)
    u = np.zeros(64)
    u[0] = 1.0
    windows = []
    for _ in range(200):
        orth = rng.standard_normal(64)
        orth[0] = 0.0
        orth /= np.linalg.norm(orth)
        windows.append(0.5 * u + 0.866 * orth)
    e = np.array(windows, np.float32)
    t = np.array([[i * 0.6, i * 0.6 + 1.5] for i in range(200)], np.float32)
    score = rules.score_voice(e, [Sample("s", "sp-x", u)])
    assert score.best.centroid >= 0.85 and score.best.agreement < 0.05
    assert rules.decide(score, rules.speech_seconds(t), CFG).kind == NONE


def test_decide_without_samples_is_none() -> None:
    score = rules.score_voice(np.ones((5, 4), np.float32), [])
    assert score.best is None
    assert rules.decide(score, 30.0, CFG).kind == NONE


def test_suspect_noise_matches_the_fragment_label_only() -> None:
    assert rules.suspect_noise(51, 1.51, 0.69)  # pendant SPEAKER_07
    assert not rules.suspect_noise(33, 1.68, 0.52)  # 0814 SPEAKER_04: unnamed, but speech
    assert not rules.suspect_noise(2, 3.96, 0.50)  # Alex: two short paragraphs
    assert not rules.suspect_noise(426, 2.81, 0.08)  # Pat
    assert not rules.suspect_noise(None, None, None)
