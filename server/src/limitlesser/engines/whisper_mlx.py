"""mlx-whisper batch ASR adapter (Whisper large-v3-turbo and friends)."""

import logging
from pathlib import Path

from limitlesser.engines.parakeet import _MLX_LOCK
from limitlesser.models import FinalSegment, FinalTranscript, Provenance, Word

log = logging.getLogger(__name__)


class WhisperMlxEngine:
    name = "mlx_whisper"

    def transcribe_file(self, wav16k: Path, model: str) -> FinalTranscript:
        import mlx_whisper

        with _MLX_LOCK:
            result = mlx_whisper.transcribe(
                str(wav16k), path_or_hf_repo=model, word_timestamps=True
            )
        language = result.get("language")
        segments: list[FinalSegment] = []
        for i, seg in enumerate(result["segments"]):
            text = seg["text"].strip()
            if not text:
                continue
            words = [
                Word(w=w["word"].strip(), t0=round(w["start"], 3), t1=round(w["end"], 3))
                for w in seg.get("words", [])
                if w["word"].strip()
            ]
            segments.append(
                FinalSegment(
                    id=f"fs-{i:04d}",
                    t0=round(seg["start"], 3),
                    t1=round(seg["end"], 3),
                    text=text,
                    lang=language,
                    words=words,
                )
            )
        return FinalTranscript(
            segments=segments, provenance=Provenance(engine=self.name, model=model)
        )
