"""senko diarization adapter (CoreML/ANE on macOS, no gated downloads).

The engine exposes senko's pipeline in two halves so the recording keeps
its per-window embeddings: `embed` (VAD → 1.5 s windows → CAM++) and
`cluster` (senko's algorithm choice with a fixed seed). `diarize` runs both
and builds segments through `diar_windows`, which speaker identification
later reuses to move windows between labels without re-running the model.
"""

import logging
import threading
from pathlib import Path

import numpy as np

from limitlesser.diar_windows import DiarizeOutput, WindowEmbeddings, build_segments, name_labels
from limitlesser.models import Diarization, Provenance

log = logging.getLogger(__name__)

_DIARIZER = None
_LOCK = threading.Lock()

SPECTRAL_MAX_S = 1200.0  # senko: spectral clustering below 20 min, UMAP+HDBSCAN above


def merge_real_clusters(labels: np.ndarray, x: np.ndarray, threshold: float) -> np.ndarray:
    """senko's merge_by_cos restricted to real clusters: the noise bucket
    (label -1) neither merges nor absorbs anything."""
    from sklearn.metrics.pairwise import cosine_similarity

    labels = np.array(labels, copy=True)
    while True:
        ids = [c for c in np.unique(labels) if c != -1]
        if len(ids) <= 1:
            return labels
        centers = np.stack([x[labels == c].mean(axis=0) for c in ids])
        affinity = np.triu(cosine_similarity(centers, centers), 1)
        i, j = np.unravel_index(int(np.argmax(affinity)), affinity.shape)
        if affinity[i, j] < threshold:
            return labels
        labels[labels == ids[j]] = ids[i]


def assign_noise_to_nearest(labels: np.ndarray, x: np.ndarray) -> np.ndarray:
    """Give every noise window (label -1) the real cluster whose centroid is
    closest by cosine; with no real cluster at all, everything is one voice."""
    labels = np.array(labels, copy=True)
    noise = np.flatnonzero(labels == -1)
    if len(noise) == 0:
        return labels
    ids = [c for c in np.unique(labels) if c != -1]
    if not ids:
        labels[:] = 0
        return labels
    centers = np.stack([x[labels == c].mean(axis=0) for c in ids])
    centers = centers / np.maximum(np.linalg.norm(centers, axis=1, keepdims=True), 1e-9)
    points = x[noise] / np.maximum(np.linalg.norm(x[noise], axis=1, keepdims=True), 1e-9)
    labels[noise] = np.array(ids)[np.argmax(points @ centers.T, axis=1)]
    return labels


def _get_diarizer():
    global _DIARIZER
    with _LOCK:
        if _DIARIZER is None:
            from senko import Diarizer

            log.info("loading senko diarizer")
            _DIARIZER = Diarizer(quiet=True)
    return _DIARIZER


class SenkoEngine:
    name = "senko"

    def __init__(self, seed: int = 42, merge_cos: float = 0.875):
        self.seed = seed
        self.merge_cos = merge_cos

    def embed(self, wav16k: Path) -> tuple[np.ndarray, np.ndarray] | None:
        """VAD → windows → CAM++ embeddings via senko's own steps.

        Returns `(t, e)`: window spans `(N, 2)` in seconds and embeddings
        `(N, 192)` float32, or None when no speech was found.
        """
        d = _get_diarizer()
        with _LOCK:
            vad = d._perform_vad(str(wav16k))
            if not vad:
                return None
            subs = d._generate_subsegments(vad, None)
            feats, frames, offsets, dim = d._extract_fbank_features(str(wav16k), subs)
            emb = d._generate_embeddings(feats, frames, [int(o) for o in offsets], dim)
        if hasattr(emb, "cpu"):
            emb = emb.cpu().numpy()
        return np.asarray(subs, dtype=np.float32), np.asarray(emb, dtype=np.float32)

    def cluster(self, e: np.ndarray, t: np.ndarray) -> np.ndarray:
        """senko's algorithm choice (spectral < 20 min, UMAP+HDBSCAN above)
        with a fixed seed, then its minor-cluster filter and cosine merge."""
        from senko.cluster.cluster_cpu import CommonClustering

        x = np.asarray(e, dtype=np.float32)
        n = len(x)
        if n < 10:
            return np.zeros(n, dtype=int)
        if float(t[-1, 1]) < SPECTRAL_MAX_S:
            cc = CommonClustering(
                cluster_type="spectral",
                mer_cos=self.merge_cos,
                min_num_spks=1,
                max_num_spks=15,
                min_cluster_size=4,
                oracle_num=None,
                pval=0.012,
            )
            return np.asarray(cc(x))
        import hdbscan
        import umap

        cc = CommonClustering(
            cluster_type="umap_hdbscan",
            mer_cos=self.merge_cos,
            n_neighbors=40,
            n_components=60,
            min_samples=20,
            min_cluster_size=10,
            metric="cosine",
        )
        reduced = umap.UMAP(
            n_neighbors=40,
            min_dist=0.0,
            n_components=min(60, n - 2),
            metric="cosine",
            random_state=self.seed,
        ).fit_transform(x)
        labels = hdbscan.HDBSCAN(min_samples=20, min_cluster_size=10).fit_predict(reduced)
        # senko treats HDBSCAN's noise bucket (-1) as one more speaker. On
        # far-field audio that bucket can hold most windows; its centroid sits
        # between everyone and its cosine merge then fuses the real clusters
        # into one blob. Merge real clusters among themselves first, then hand
        # each noise window to its nearest real cluster.
        labels = merge_real_clusters(labels, x, self.merge_cos)
        labels = assign_noise_to_nearest(labels, x)
        return np.asarray(cc.filter_minor_cluster(labels, x, cc.min_cluster_size))

    def diarize(self, wav16k: Path) -> DiarizeOutput:
        embedded = self.embed(wav16k)
        if embedded is None:
            log.info("senko found no speech in %s", wav16k)
            return DiarizeOutput(
                Diarization(
                    segments=[],
                    num_speakers=0,
                    centroids={},
                    provenance=Provenance(engine=self.name),
                ),
                None,
            )
        t, e = embedded
        labels, names = name_labels(t, self.cluster(e, t))
        windows = WindowEmbeddings(t=t, e=e.astype(np.float16), labels=labels, names=names)
        segments, centroids, _ = build_segments(windows)
        return DiarizeOutput(
            Diarization(
                segments=segments,
                num_speakers=len({s.speaker for s in segments}),
                centroids=centroids,
                provenance=Provenance(engine=self.name, params={"seed": self.seed}),
            ),
            windows,
        )


class PyannoteEngine:
    """Placeholder for the optional higher-accuracy mode.

    pyannote community-1 is HuggingFace-gated; it needs HF_TOKEN and one-time
    terms acceptance, which cannot happen unattended. Selecting it without a
    token blocks the job with an actionable reason instead of failing.
    """

    name = "pyannote"

    def diarize(self, wav16k: Path) -> DiarizeOutput:
        import os

        from limitlesser.queue import BlockedError

        if not os.environ.get("HF_TOKEN"):
            raise BlockedError(
                "diarization.engine=pyannote requires HF_TOKEN and accepting the "
                "pyannote/speaker-diarization-community-1 terms on HuggingFace; "
                "switch back to senko or provide a token"
            )
        raise BlockedError("pyannote engine not implemented yet — use senko")


def get_diarization_engine(name: str, *, seed: int = 42, merge_cos: float = 0.875):
    match name:
        case "senko":
            return SenkoEngine(seed=seed, merge_cos=merge_cos)
        case "pyannote":
            return PyannoteEngine()
        case _:
            raise ValueError(f"unknown diarization engine: {name}")
