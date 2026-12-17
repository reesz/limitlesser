"""Per-window diarization embeddings: the artifact behind speaker matching.

A recording's diarization keeps every 1.5 s window's CAM++ embedding
(float16) with its time span and cluster label. Speaker identification
scores these windows; a relabel moves windows between labels and rebuilds
segments without touching the model.
"""

import io
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

from limitlesser.models import Diarization, DiarSegment
from limitlesser.paths import atomic_write_bytes
from limitlesser.speaker_rules import speech_seconds

MERGE_GAP_S = 4.0
MIN_SEGMENT_S = 0.78


@dataclass
class WindowEmbeddings:
    t: np.ndarray  # (N, 2) float32 seconds
    e: np.ndarray  # (N, D) float16
    labels: np.ndarray  # (N,) int16, index into names
    names: list[str] = field(default_factory=list)
    generation: int = 1
    # Windows a human marked as silence / not a speaker: they keep their
    # label (segments and paragraphs stay put) but never count as that
    # voice — not for its fingerprint, its duration, identification, claims
    # or samples.
    noise: np.ndarray | None = None

    def __post_init__(self) -> None:
        if self.noise is None:
            self.noise = np.zeros(len(self.t), dtype=bool)

    def indices(self, name: str) -> np.ndarray:
        """Speech windows of a label (noise-flagged ones excluded)."""
        if name not in self.names:
            return np.zeros(0, dtype=np.int64)
        return np.flatnonzero((self.labels == self.names.index(name)) & ~self.noise)

    def all_indices(self, name: str) -> np.ndarray:
        if name not in self.names:
            return np.zeros(0, dtype=np.int64)
        return np.flatnonzero(self.labels == self.names.index(name))

    def mark_span(self, t0: float, t1: float, noise: bool) -> int:
        """Flag (or unflag) the windows whose midpoint lies in [t0, t1];
        returns how many changed."""
        mid = self.t.mean(axis=1)
        sel = (mid >= t0) & (mid <= t1) & (self.noise != noise)
        self.noise[sel] = noise
        return int(sel.sum())

    def centroid(self, name: str) -> list[float] | None:
        idx = self.indices(name)
        if len(idx) == 0:
            return None
        return [round(float(x), 6) for x in self.e[idx].astype(np.float32).mean(axis=0)]

    def duration(self, name: str) -> float:
        return round(speech_seconds(self.t[self.indices(name)]), 3)


@dataclass
class DiarizeOutput:
    diarization: Diarization
    windows: WindowEmbeddings | None


def name_labels(t: np.ndarray, cluster_labels: np.ndarray) -> tuple[np.ndarray, list[str]]:
    """Map arbitrary cluster ids to SPEAKER_NN by total speech, longest first."""
    ids = np.unique(cluster_labels)
    by_duration = sorted(ids, key=lambda c: -speech_seconds(t[cluster_labels == c]))
    names = [f"SPEAKER_{i + 1:02d}" for i in range(len(by_duration))]
    labels = np.zeros(len(cluster_labels), np.int16)
    for i, c in enumerate(by_duration):
        labels[cluster_labels == c] = i
    return labels, names


def next_label_name(names: list[str]) -> str:
    used = [int(n[8:]) for n in names if n.startswith("SPEAKER_") and n[8:].isdigit()]
    return f"SPEAKER_{(max(used) + 1) if used else 1:02d}"


def _raw_segments(w: WindowEmbeddings) -> list[dict]:
    """senko's window→segment pass: same-speaker overlapping windows extend
    one segment; a speaker change inside an overlap splits at the midpoint."""
    out: list[dict] = []
    order = np.argsort(w.t[:, 0], kind="stable")
    for i in order:
        st = max(0.0, float(w.t[i, 0]))
        ed = max(0.0, float(w.t[i, 1]))
        spk = w.names[int(w.labels[i])]
        if not out:
            out.append({"speaker": spk, "start": st, "end": ed})
        elif spk == out[-1]["speaker"]:
            if st > out[-1]["end"]:
                out.append({"speaker": spk, "start": st, "end": ed})
            else:
                out[-1]["end"] = max(out[-1]["end"], ed)
        else:
            if st < out[-1]["end"]:
                mid = max(0.0, (out[-1]["end"] + st) / 2)
                out[-1]["end"] = mid
                st = mid
            out.append({"speaker": spk, "start": st, "end": ed})
    return out


def _merge_segments(segments: list[dict]) -> list[dict]:
    """Port of senko.Diarizer._merge_segments (0.1.0): join same-speaker
    segments closer than 4 s, then drop slivers of at most 0.78 s (joining
    their neighbours when those share a speaker)."""
    merged: list[dict] = []
    current: dict | None = None
    for seg in segments:
        if current is None:
            current = dict(seg)
        elif current["speaker"] == seg["speaker"] and seg["start"] - current["end"] <= MERGE_GAP_S:
            current["end"] = seg["end"]
        else:
            merged.append(current)
            current = dict(seg)
    if current is not None:
        merged.append(current)
    i = 0
    while i < len(merged):
        seg = merged[i]
        if seg["end"] - seg["start"] <= MIN_SEGMENT_S:
            if 0 < i < len(merged) - 1 and merged[i - 1]["speaker"] == merged[i + 1]["speaker"]:
                merged[i - 1]["end"] = merged[i + 1]["end"]
                merged.pop(i + 1)
            merged.pop(i)
        else:
            i += 1
    return merged


def build_segments(
    w: WindowEmbeddings,
) -> tuple[list[DiarSegment], dict[str, list[float]], dict[str, float]]:
    merged = _merge_segments(_raw_segments(w))
    segments = [
        DiarSegment(t0=round(s["start"], 3), t1=round(s["end"], 3), speaker=s["speaker"])
        for s in merged
    ]
    present = sorted({int(x) for x in np.unique(w.labels)})
    centroids = {}
    for i in present:
        c = w.centroid(w.names[i])
        if c is not None:
            centroids[w.names[i]] = c
    durations = {w.names[i]: w.duration(w.names[i]) for i in present}
    return segments, centroids, durations


def save_windows(path: Path, w: WindowEmbeddings) -> None:
    buf = io.BytesIO()
    np.savez_compressed(
        buf,
        t=w.t.astype(np.float32),
        e=w.e.astype(np.float16),
        label=w.labels.astype(np.int16),
        names=np.array(w.names),
        generation=np.array(w.generation),
        noise=w.noise.astype(bool),
    )
    atomic_write_bytes(path, buf.getvalue())


def load_windows(path: Path) -> WindowEmbeddings | None:
    if not path.exists():
        return None
    z = np.load(path)
    return WindowEmbeddings(
        t=z["t"],
        e=z["e"],
        labels=z["label"],
        names=[str(n) for n in z["names"]],
        generation=int(z["generation"]),
        noise=z["noise"].astype(bool) if "noise" in z.files else None,
    )
