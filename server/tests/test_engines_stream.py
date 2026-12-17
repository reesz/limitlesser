from pathlib import Path

import pytest

from limitlesser.audio import transcode_to_wav16k, wav_pcm_chunks
from limitlesser.engines.registry import open_stream_session

FIXTURES = Path(__file__).parent / "fixtures"
PARAKEET = "mlx-community/parakeet-tdt-0.6b-v3"


@pytest.mark.slow
def test_streaming_session_de(tmp_path: Path) -> None:
    wav = tmp_path / "de.wav"
    transcode_to_wav16k(FIXTURES / "de-10s.mp3", wav)

    session = open_stream_session(PARAKEET)
    emissions = []
    for chunk in wav_pcm_chunks(wav, chunk_ms=500):
        emissions.extend(session.feed(chunk))
    finals = session.finish()
    emissions.extend(finals)

    assert emissions, "no live segments emitted"
    final_segs = [s for s in emissions if s.final]
    assert final_segs, "no finalized segments after finish()"
    all_text = " ".join(s.text for s in final_segs)
    assert len(all_text) > 20
    assert all(s.t1 <= 11.5 for s in emissions)
    assert all(s.engine.startswith("mac_stream:") for s in emissions)

    # volatile→final lifecycle: at least one id appears first volatile then final
    volatile_ids = {s.id for s in emissions if not s.final}
    final_ids = {s.id for s in emissions if s.final}
    assert volatile_ids & final_ids, "expected volatile segments to later finalize"
    print("\nSTREAM DE:", all_text)
