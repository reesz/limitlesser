"""Shared fake engines for fast (non-model) tests."""

import wave
from datetime import datetime
from pathlib import Path

from limitlesser.engines.llm import LlmHealth
from limitlesser.models import (
    Diarization,
    DiarSegment,
    FinalSegment,
    FinalTranscript,
    LiveSegment,
    Provenance,
    Word,
)


class FakeAsr:
    name = "parakeet_mlx"

    def transcribe_file(self, wav16k, model):
        return FinalTranscript(
            segments=[
                FinalSegment(
                    id="fs-0000",
                    t0=0.0,
                    t1=1.0,
                    text="hallo welt",
                    words=[Word(w="hallo", t0=0.0, t1=0.4), Word(w="welt", t0=0.5, t1=0.9)],
                ),
                FinalSegment(
                    id="fs-0001",
                    t0=1.2,
                    t1=2.0,
                    text="guten tag",
                    words=[Word(w="guten", t0=1.2, t1=1.5), Word(w="tag", t0=1.6, t1=1.9)],
                ),
            ],
            provenance=Provenance(engine="parakeet_mlx", model=model),
        )


def pipeline_config_for_fakes():
    """Pipeline config for fake-engine tests: the fake voices are under a
    second long, so the 12 s auto-link floor is lowered (every other
    identification rule keeps its production value)."""
    from limitlesser.config import DiarizationStep, PipelineConfig, StepsConfig

    return PipelineConfig(steps=StepsConfig(diarization=DiarizationStep(min_voice_seconds=0.5)))


TEST_PIPELINE_YAML = "steps:\n  diarization:\n    min_voice_seconds: 0.5\n"


class FakeDiarEngine:
    """Two synthetic voices; each has a few short windows inside its segment
    span and embeddings equal to its centroid, so identification is
    deterministic and paragraph spans map onto the right windows."""

    name = "senko"

    def __init__(self, centroids: dict[str, list[float]] | None = None):
        self.centroids = centroids or {
            "SPEAKER_00": [1.0, 0.0, 0.0, 0.0],
            "SPEAKER_01": [0.0, 1.0, 0.0, 0.0],
        }

    def diarize(self, wav16k):
        import numpy as np

        from limitlesser.diar_windows import DiarizeOutput, WindowEmbeddings

        names = list(self.centroids)
        spans = [(i * 1.0, i * 1.0 + (1.0 if i == 0 else 1.5)) for i in range(len(names))]
        t, e, labels = [], [], []
        for i, name in enumerate(names):
            start, end = spans[i]
            for k in range(5):
                w0 = start + k * 0.15
                t.append([w0, min(w0 + 0.3, end)])
                e.append(self.centroids[name])
                labels.append(i)
        windows = WindowEmbeddings(
            t=np.array(t, np.float32),
            e=np.array(e, np.float16),
            labels=np.array(labels, np.int16),
            names=names,
        )
        segments = [
            DiarSegment(t0=spans[i][0], t1=spans[i][1], speaker=n) for i, n in enumerate(names)
        ]
        return DiarizeOutput(
            diarization=Diarization(
                segments=segments,
                num_speakers=len(names),
                centroids={n: [float(x) for x in c] for n, c in self.centroids.items()},
                provenance=Provenance(engine="senko"),
            ),
            windows=windows,
        )


class FakeLlm:
    """Schema-aware fake: returns topics for summarize, text for polish."""

    def __init__(self):
        self.cfg = None

    async def chat_json(
        self,
        model,
        system,
        user,
        schema,
        num_ctx,
        temperature=0.1,
        max_output_tokens=None,
    ):
        import re

        if "highlights" in schema.get("properties", {}):
            return {
                "summary": "Gespräch über Kosten und Budgetplanung.",
                "highlights": ["Budget wurde besprochen", "Nächste Schritte definiert"],
            }
        if "title" in schema.get("properties", {}):
            return {"title": "Testtitel"}
        if "topics" in schema.get("properties", {}):
            ids = re.findall(r"\[([a-z]+-[0-9-]+)\]", user)
            return {
                "topics": [
                    {
                        "title": "Testthema",
                        "one_liner": "Ein Test",
                        "chapters": [
                            {"title": "Kapitel", "summary": "Zusammenfassung", "unit_ids": ids}
                        ],
                    }
                ]
            }
        return {"text": "Sauberer Text."}

    async def embed(self, model, text):
        # Deterministic toy semantics: anything about costs points one way,
        # everything else the other — enough to test related-query search.
        return [1.0, 0.0] if "kosten" in text.lower() else [0.0, 1.0]

    async def health(self, required_models):
        return LlmHealth(ok=True, backend="ollama", available_models=list(required_models))

    async def aclose(self):
        pass


class FakeLiveSession:
    """Emits a volatile segment per feed and one final segment on finish."""

    def __init__(self):
        self.feeds = 0

    def _seg(self, final: bool) -> LiveSegment:
        return LiveSegment(
            id="ls-0000",
            t0=0.0,
            t1=1.8,
            text="hallo welt guten tag",
            final=final,
            engine="mac_batch:fake",
            ts=datetime.now().isoformat(timespec="seconds"),
        )

    def feed(self, pcm):
        self.feeds += 1
        return [self._seg(final=False)]

    def finish(self):
        return [self._seg(final=True)]


def write_test_wav(path: Path, seconds: float = 2.0) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(16000)
        w.writeframes(b"\x00\x00" * int(16000 * seconds))
