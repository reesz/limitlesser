from pathlib import Path

import pytest

from limitlesser.audio import probe_duration, transcode_to_wav16k, wav_pcm_chunks
from limitlesser.config import PipelineConfig
from limitlesser.engines.registry import open_live_session

FIXTURES = Path(__file__).parent / "fixtures"


def test_unknown_live_engine_raises() -> None:
    with pytest.raises(ValueError):
        open_live_session(PipelineConfig(), "on_device")  # on-device has no server session


@pytest.mark.slow
def test_batch_session_de(tmp_path: Path) -> None:
    wav = tmp_path / "de.wav"
    transcode_to_wav16k(FIXTURES / "de-10s.mp3", wav)
    duration = probe_duration(wav)

    cfg = PipelineConfig()
    cfg.steps.mac_batch.batch_seconds = 4
    session = open_live_session(cfg, "mac_batch")

    emissions = []
    for chunk in wav_pcm_chunks(wav, chunk_ms=500):
        emissions.extend(session.feed(chunk))
    emissions.extend(session.finish())

    assert len(emissions) >= 2  # ~3 batches over 10 s at 4 s batching
    assert all(s.final for s in emissions), "mac_batch emits final segments only"
    assert all(s.engine.startswith("mac_batch:") for s in emissions)
    # global timestamps: monotonic batch offsets, within total duration
    t0s = [s.t0 for s in emissions]
    assert t0s == sorted(t0s)
    assert max(s.t1 for s in emissions) <= duration + 1.5
    text = " ".join(s.text for s in emissions)
    assert len(text) > 20
    print("\nBATCH DE:", text)
