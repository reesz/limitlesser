import numpy as np

from limitlesser import diar_windows as dw


def windows(n: int, shift: float = 0.6, length: float = 1.5, start: float = 0.0) -> np.ndarray:
    return np.array([[start + i * shift, start + i * shift + length] for i in range(n)], np.float32)


def test_name_labels_orders_by_speech_duration() -> None:
    t = windows(30)
    clusters = np.array([7] * 5 + [2] * 20 + [7] * 5)
    labels, names = dw.name_labels(t, clusters)
    assert names == ["SPEAKER_01", "SPEAKER_02"]
    assert list(labels[5:25]) == [0] * 20 and list(labels[:5]) == [1] * 5


def test_next_label_name_continues_numbering() -> None:
    assert dw.next_label_name(["SPEAKER_01", "SPEAKER_03"]) == "SPEAKER_04"
    assert dw.next_label_name([]) == "SPEAKER_01"


def test_build_segments_merges_gaps_and_keeps_separate_turns() -> None:
    t = np.concatenate(
        [windows(10), windows(10, start=9.0), windows(1, start=30.0), windows(10, start=40.0)]
    )
    labels = np.array([0] * 10 + [1] * 10 + [0] * 1 + [0] * 10, np.int16)
    e = np.zeros((len(t), 4), np.float16)
    e[labels == 0, 0] = 1.0
    e[labels == 1, 1] = 1.0
    w = dw.WindowEmbeddings(t=t, e=e, labels=labels, names=["SPEAKER_01", "SPEAKER_02"])
    segments, centroids, durations = dw.build_segments(w)
    # The isolated 1.5 s window at 30 s is > 0.78 s and 8.5 s from the next
    # same-speaker block, so it stays its own segment.
    assert [s.speaker for s in segments] == ["SPEAKER_01", "SPEAKER_02", "SPEAKER_01", "SPEAKER_01"]
    assert centroids["SPEAKER_01"][0] == 1.0 and centroids["SPEAKER_02"][1] == 1.0
    assert durations["SPEAKER_02"] == 6.9


def test_build_segments_removes_sub_second_interruptions() -> None:
    t = np.array([[0.0, 5.0], [5.0, 5.5], [5.5, 10.0]], np.float32)
    labels = np.array([0, 1, 0], np.int16)
    e = np.zeros((3, 2), np.float16)
    e[:, 0] = 1.0
    w = dw.WindowEmbeddings(t=t, e=e, labels=labels, names=["SPEAKER_01", "SPEAKER_02"])
    segments, _, _ = dw.build_segments(w)
    assert [(s.speaker, s.t0, s.t1) for s in segments] == [("SPEAKER_01", 0.0, 10.0)]


def test_windows_round_trip(tmp_path) -> None:
    t = windows(4)
    e = np.random.default_rng(0).standard_normal((4, 8)).astype(np.float16)
    w = dw.WindowEmbeddings(
        t=t,
        e=e,
        labels=np.array([0, 0, 1, 1], np.int16),
        names=["SPEAKER_01", "SPEAKER_02"],
        generation=3,
    )
    path = tmp_path / "senko.windows.npz"
    dw.save_windows(path, w)
    back = dw.load_windows(path)
    assert back is not None and back.generation == 3 and back.names == w.names
    assert np.array_equal(back.e, e) and np.array_equal(back.labels, w.labels)
    assert dw.load_windows(tmp_path / "missing.npz") is None
    assert back.indices("SPEAKER_02").tolist() == [2, 3]
    assert back.duration("SPEAKER_01") == 2.1


def test_noise_flags_exclude_windows_from_the_voice_but_not_from_segments(tmp_path) -> None:
    t = windows(10)
    e = np.zeros((10, 2), np.float16)
    e[:, 0] = 1.0
    w = dw.WindowEmbeddings(t=t, e=e, labels=np.zeros(10, np.int16), names=["SPEAKER_01"])
    assert w.noise is not None and not w.noise.any()
    assert w.mark_span(0.0, 3.2, True) == 5  # midpoints 0.75 … 3.15: five windows
    assert w.mark_span(0.0, 3.2, True) == 0  # idempotent
    assert w.indices("SPEAKER_01").tolist() == [5, 6, 7, 8, 9]
    assert w.all_indices("SPEAKER_01").tolist() == list(range(10))
    assert w.duration("SPEAKER_01") == round(float(t[9, 1] - t[5, 0]), 3)
    segments, centroids, _ = dw.build_segments(w)
    assert [(s.t0, s.t1) for s in segments] == [(0.0, round(float(t[9, 1]), 3))]
    assert centroids["SPEAKER_01"][0] == 1.0
    path = tmp_path / "w.npz"
    dw.save_windows(path, w)
    back = dw.load_windows(path)
    assert back.noise.tolist() == w.noise.tolist()
    assert w.mark_span(0.0, 3.2, False) == 5
    # A label with every window flagged has no fingerprint, but still exists.
    w.mark_span(0.0, 100.0, True)
    assert w.centroid("SPEAKER_01") is None and w.duration("SPEAKER_01") == 0.0
    assert dw.build_segments(w)[1] == {}
    # Artifacts without the array (pre-noise) load with no flags.
    np.savez(
        tmp_path / "old.npz",
        t=t,
        e=e,
        label=np.zeros(10, np.int16),
        names=np.array(["SPEAKER_01"]),
        generation=np.array(1),
    )
    assert not dw.load_windows(tmp_path / "old.npz").noise.any()
