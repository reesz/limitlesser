from pathlib import Path

import pytest

from limitlesser.audio import probe_duration, transcode_to_wav16k
from limitlesser.engines import senko_engine
from limitlesser.engines.senko_engine import get_diarization_engine

FIXTURES = Path(__file__).parent / "fixtures"


def test_unknown_engine_raises() -> None:
    with pytest.raises(ValueError):
        get_diarization_engine("bogus")


def test_senko_no_speech_returns_empty_diarization(monkeypatch: pytest.MonkeyPatch) -> None:
    class NoSpeechDiarizer:
        def _perform_vad(self, _wav_path: str):
            return []

    monkeypatch.setattr(senko_engine, "_get_diarizer", lambda: NoSpeechDiarizer())

    output = senko_engine.SenkoEngine().diarize(Path("silent.wav"))
    result = output.diarization

    assert output.windows is None
    assert result.segments == []
    assert result.num_speakers == 0
    assert result.centroids == {}
    assert result.provenance.engine == "senko"


@pytest.mark.slow
def test_senko_mixed_fixture(tmp_path: Path) -> None:
    wav = tmp_path / "mixed.wav"
    transcode_to_wav16k(FIXTURES / "mixed-120s.mp3", wav)
    duration = probe_duration(wav)

    output = get_diarization_engine("senko").diarize(wav)
    result = output.diarization

    assert result.num_speakers >= 1
    assert len(result.segments) >= 2
    for seg in result.segments:
        assert 0 <= seg.t0 <= seg.t1 <= duration + 1
        assert seg.speaker.startswith("SPEAKER_")
    assert result.provenance.engine == "senko"
    assert output.windows is not None and output.windows.e.shape[1] == 192
    assert set(output.windows.names) >= {s.speaker for s in result.segments}
    again = get_diarization_engine("senko").diarize(wav)
    assert again.windows.labels.tolist() == output.windows.labels.tolist()


def _synthetic(n_per: int, seed: int = 1):
    """Three well-separated voices laid out over > 20 min so the UMAP+HDBSCAN
    path runs; returns shuffled embeddings, window times and the permutation."""
    import numpy as np

    rng = np.random.default_rng(seed)
    centres = rng.standard_normal((3, 192))
    e = np.concatenate([c + 0.3 * rng.standard_normal((n_per, 192)) for c in centres]).astype(
        np.float32
    )
    t = np.array([[i * 0.6, i * 0.6 + 1.5] for i in range(3 * n_per)], np.float32)
    perm = rng.permutation(len(e))
    return e[perm], t, perm


def test_long_audio_clustering_is_deterministic_and_separates_voices() -> None:
    from limitlesser.engines.senko_engine import SenkoEngine

    e, t, perm = _synthetic(800)
    a = SenkoEngine(seed=42).cluster(e, t)
    b = SenkoEngine(seed=42).cluster(e, t)
    assert a.tolist() == b.tolist()
    truth = perm // 800
    for c in set(a.tolist()):
        members = truth[a == c]
        assert (members == members[0]).mean() >= 0.98


def test_short_audio_uses_spectral_and_finds_three_voices() -> None:
    from limitlesser.engines.senko_engine import SenkoEngine

    e, t, _ = _synthetic(120)
    labels = SenkoEngine(seed=42).cluster(e, t / 3.0)  # < 1200 s
    assert len(set(labels.tolist())) == 3


def test_noise_bucket_never_glues_real_clusters_together() -> None:
    """HDBSCAN's noise label (-1) is not a speaker: its centroid sits between
    everyone, so merging it would fuse distinct clusters (the far-field
    pendant failure). Real clusters merge only with each other; noise windows
    then join their nearest real cluster."""
    import numpy as np

    from limitlesser.engines.senko_engine import assign_noise_to_nearest, merge_real_clusters

    a = np.array([1.0, 0.0, 0.0, 0.0])
    b = np.array([0.0, 1.0, 0.0, 0.0])
    x = np.array([a, a, a, b, b, b, (a + b) / 2, (a + b) / 2, a * 0.9 + b * 0.1, a * 0.1 + b * 0.9])
    labels = np.array([0, 0, 0, 1, 1, 1, -1, -1, -1, -1])
    merged = merge_real_clusters(labels, x, 0.875)
    assert merged.tolist() == labels.tolist()  # a·b = 0: nothing to merge, noise untouched
    assigned = assign_noise_to_nearest(merged, x)
    assert assigned[8] == 0 and assigned[9] == 1
    assert set(assigned[6:8].tolist()) <= {0, 1}
    # Two genuinely similar clusters still merge.
    x2 = np.array([a, a, a * 0.95 + b * 0.05, a * 0.95 + b * 0.05, b, b])
    assert len(set(merge_real_clusters(np.array([0, 0, 1, 1, 2, 2]), x2, 0.875).tolist())) == 2
    # All noise: one cluster, not a crash.
    assert assign_noise_to_nearest(np.array([-1, -1]), x[:2]).tolist() == [0, 0]


def test_long_audio_noise_points_do_not_form_a_speaker() -> None:
    """Scattered in-between points (far-field room mix) must end up in the
    three real voices, not in a fourth pseudo-speaker."""
    import numpy as np

    from limitlesser.engines.senko_engine import SenkoEngine

    e, t, perm = _synthetic(600)
    rng = np.random.default_rng(3)
    truth = perm // 600
    centres = np.stack([e[truth == k].mean(0) for k in range(3)])
    mixes = []
    for _ in range(400):
        i, j = rng.choice(3, 2, replace=False)
        w = rng.uniform(0.3, 0.7)
        mixes.append(w * centres[i] + (1 - w) * centres[j] + 0.6 * rng.standard_normal(192))
    e2 = np.concatenate([e, np.array(mixes, np.float32)])
    t2 = np.array([[i * 0.6, i * 0.6 + 1.5] for i in range(len(e2))], np.float32)
    labels = SenkoEngine(seed=42).cluster(e2, t2)
    real = labels[: len(e)]
    assert len(set(labels.tolist())) == 3
    for c in set(real.tolist()):
        members = truth[real == c]
        assert (members == members[0]).mean() >= 0.98
