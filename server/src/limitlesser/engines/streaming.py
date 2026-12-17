"""Chunked near-live ASR session on top of parakeet-mlx transcribe_stream.

parakeet-mlx exposes a rolling AlignedResult that grows/refines as audio is
added. We map that onto the LiveSegment contract: a sentence becomes `final`
once its end lies more than FINALIZE_LAG_S behind the newest fed audio (the
streaming context can no longer revise it meaningfully); everything younger is
emitted as a volatile (final=False) segment that later re-emits with the same
id once it stabilizes.
"""

from datetime import datetime

import numpy as np

from limitlesser.engines.parakeet import _MLX_LOCK, _load_model
from limitlesser.models import LiveSegment
from limitlesser.paths import slugify

FINALIZE_LAG_S = 3.0


class BatchStreamSession:
    """Batched near-live mode (`mac_batch` live engine).

    Accumulates incoming PCM and, every `batch_seconds`, runs the full-quality
    batch ASR on the snippet. Live text lags one batch behind real time but
    arrives already clean — segments are final immediately, no volatile phase —
    which makes the polish stage optional for this mode.
    """

    def __init__(self, model: str, batch_seconds: int = 15, sample_rate: int = 16000):
        if sample_rate != 16000:
            raise ValueError("BatchStreamSession expects 16 kHz input")
        self._model_name = model
        self._engine_tag = f"mac_batch:{slugify(model)}"
        self._batch_samples = int(batch_seconds * 16000)
        self._buffer = bytearray()
        self._offset_s = 0.0
        self._seg_count = 0

    def feed(self, pcm_s16le: bytes) -> list["LiveSegment"]:
        self._buffer.extend(pcm_s16le)
        out: list[LiveSegment] = []
        while len(self._buffer) >= self._batch_samples * 2:
            batch = bytes(self._buffer[: self._batch_samples * 2])
            del self._buffer[: self._batch_samples * 2]
            out.extend(self._transcribe_batch(batch))
        return out

    def finish(self) -> list["LiveSegment"]:
        if not self._buffer:
            return []
        batch = bytes(self._buffer)
        self._buffer.clear()
        return self._transcribe_batch(batch)

    def _transcribe_batch(self, pcm: bytes) -> list["LiveSegment"]:
        import tempfile
        import wave

        batch_duration = len(pcm) / 2 / 16000.0
        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as f:
            with wave.open(f, "wb") as w:
                w.setnchannels(1)
                w.setsampwidth(2)
                w.setframerate(16000)
                w.writeframes(pcm)
            tmp_path = f.name
        try:
            model = _load_model(self._model_name)
            with _MLX_LOCK:
                result = model.transcribe(tmp_path)
        finally:
            import os

            os.unlink(tmp_path)

        out: list[LiveSegment] = []
        for sentence in result.sentences:
            text = sentence.text.strip()
            if not text:
                continue
            out.append(
                LiveSegment(
                    id=f"ls-{self._seg_count:04d}",
                    t0=round(self._offset_s + sentence.start, 3),
                    t1=round(self._offset_s + sentence.end, 3),
                    text=text,
                    final=True,
                    conf=round(sentence.confidence, 3),
                    engine=self._engine_tag,
                    ts=datetime.now().isoformat(timespec="seconds"),
                )
            )
            self._seg_count += 1
        self._offset_s += batch_duration
        return out


class ParakeetStreamSession:
    def __init__(
        self, model: str, sample_rate: int = 16000, finalize_lag_s: float = FINALIZE_LAG_S
    ):
        if sample_rate != 16000:
            raise ValueError("ParakeetStreamSession expects 16 kHz input")
        self._model_name = model
        self._engine_tag = f"mac_stream:{slugify(model)}"
        self._finalize_lag_s = finalize_lag_s
        model_obj = _load_model(model)
        self._stream = model_obj.transcribe_stream(context_size=(256, 256), depth=1)
        self._fed_samples = 0
        self._finalized_count = 0
        self._last_emitted: dict[int, tuple[str, bool]] = {}

    @property
    def fed_seconds(self) -> float:
        return self._fed_samples / 16000.0

    def feed(self, pcm_s16le: bytes) -> list[LiveSegment]:
        import mlx.core as mx

        samples = np.frombuffer(pcm_s16le, dtype=np.int16).astype(np.float32) / 32768.0
        if samples.size == 0:
            return []
        with _MLX_LOCK:
            self._stream.add_audio(mx.array(samples))
        self._fed_samples += samples.size
        return self._collect(cutoff=self.fed_seconds - self._finalize_lag_s)

    def finish(self) -> list[LiveSegment]:
        return self._collect(cutoff=float("inf"))

    def _collect(self, cutoff: float) -> list[LiveSegment]:
        out: list[LiveSegment] = []
        sentences = self._stream.result.sentences
        for i, sentence in enumerate(sentences):
            text = sentence.text.strip()
            if not text:
                continue
            is_final = sentence.end <= cutoff
            prev = self._last_emitted.get(i)
            if prev == (text, is_final):
                continue
            if prev is not None and prev[1]:  # never un-finalize or rewrite a final segment
                continue
            self._last_emitted[i] = (text, is_final)
            out.append(
                LiveSegment(
                    id=f"ls-{i:04d}",
                    t0=round(sentence.start, 3),
                    t1=round(sentence.end, 3),
                    text=text,
                    final=is_final,
                    conf=round(sentence.confidence, 3),
                    engine=self._engine_tag,
                    ts=datetime.now().isoformat(timespec="seconds"),
                )
            )
        return out
