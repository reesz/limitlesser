"""Name → engine resolution, driven by pipeline.yaml values."""

from limitlesser.engines.base import AsrEngine, StreamingAsrSession
from limitlesser.engines.parakeet import ParakeetEngine
from limitlesser.engines.whisper_mlx import WhisperMlxEngine

_ASR_ENGINES: dict[str, AsrEngine] = {}


def get_asr_engine(name: str) -> AsrEngine:
    if name not in _ASR_ENGINES:
        match name:
            case "parakeet_mlx":
                _ASR_ENGINES[name] = ParakeetEngine()
            case "mlx_whisper":
                _ASR_ENGINES[name] = WhisperMlxEngine()
            case _:
                raise ValueError(f"unknown ASR engine: {name}")
    return _ASR_ENGINES[name]


def open_stream_session(model: str, sample_rate: int = 16000) -> StreamingAsrSession:
    from limitlesser.engines.streaming import ParakeetStreamSession

    return ParakeetStreamSession(model=model, sample_rate=sample_rate)


def open_live_session(config, live_engine: str) -> StreamingAsrSession:
    """Server-side live session for a phone connection, per pipeline config."""
    from limitlesser.engines.streaming import BatchStreamSession, ParakeetStreamSession

    match live_engine:
        case "mac_stream":
            return ParakeetStreamSession(model=config.steps.mac_stream.model)
        case "mac_batch":
            return BatchStreamSession(
                model=config.steps.mac_batch.model,
                batch_seconds=config.steps.mac_batch.batch_seconds,
            )
        case _:
            raise ValueError(f"no server-side live session for engine: {live_engine}")
