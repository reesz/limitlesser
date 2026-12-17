"""parakeet-mlx batch ASR adapter (NVIDIA Parakeet TDT v3, multilingual)."""

import logging
import threading
from functools import lru_cache
from pathlib import Path

from limitlesser.models import FinalSegment, FinalTranscript, Provenance, Word

log = logging.getLogger(__name__)

# MLX is not thread-safe across simultaneous inferences; serialize model use.
_MLX_LOCK = threading.Lock()


@lru_cache(maxsize=2)
def _load_model(model: str):
    from parakeet_mlx import from_pretrained

    log.info("loading parakeet model %s", model)
    return from_pretrained(model)


def tokens_to_words(tokens) -> list[Word]:
    """Group subword tokens into words (a leading space marks a word start)."""
    words: list[Word] = []
    parts: list = []

    def flush() -> None:
        nonlocal parts
        text = "".join(t.text for t in parts).strip()
        if text:
            words.append(Word(w=text, t0=round(parts[0].start, 3), t1=round(parts[-1].end, 3)))
        parts = []

    for tok in tokens:
        if tok.text.startswith(" ") and parts:
            flush()
        parts.append(tok)
    if parts:
        flush()
    return words


def aligned_result_to_transcript(result, engine: str, model: str) -> FinalTranscript:
    segments: list[FinalSegment] = []
    for i, sentence in enumerate(result.sentences):
        words = tokens_to_words(sentence.tokens)
        text = sentence.text.strip()
        if not text:
            continue
        segments.append(
            FinalSegment(
                id=f"fs-{i:04d}",
                t0=round(sentence.start, 3),
                t1=round(sentence.end, 3),
                text=text,
                words=words,
            )
        )
    return FinalTranscript(segments=segments, provenance=Provenance(engine=engine, model=model))


class ParakeetEngine:
    name = "parakeet_mlx"

    # Full-attention over long audio explodes memory (a 64-min file attempted a
    # 148 GB Metal allocation); chunked decoding keeps it bounded with
    # negligible quality cost at 15 s overlap.
    CHUNK_S = 120.0
    OVERLAP_S = 15.0

    def transcribe_file(self, wav16k: Path, model: str) -> FinalTranscript:
        m = _load_model(model)
        with _MLX_LOCK:
            result = m.transcribe(
                wav16k, chunk_duration=self.CHUNK_S, overlap_duration=self.OVERLAP_S
            )
        return aligned_result_to_transcript(result, self.name, model)
