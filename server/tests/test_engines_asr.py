from pathlib import Path

import pytest

from limitlesser.audio import transcode_to_wav16k
from limitlesser.engines.registry import get_asr_engine

FIXTURES = Path(__file__).parent / "fixtures"
PARAKEET = "mlx-community/parakeet-tdt-0.6b-v3"
WHISPER = "mlx-community/whisper-large-v3-turbo"


@pytest.fixture(scope="module")
def wav_de(tmp_path_factory) -> Path:
    dst = tmp_path_factory.mktemp("wav") / "de.wav"
    transcode_to_wav16k(FIXTURES / "de-10s.mp3", dst)
    return dst


@pytest.fixture(scope="module")
def wav_en(tmp_path_factory) -> Path:
    dst = tmp_path_factory.mktemp("wav") / "en.wav"
    transcode_to_wav16k(FIXTURES / "en-10s.mp3", dst)
    return dst


def check_transcript(t, expect_engine: str) -> None:
    assert t.provenance.engine == expect_engine
    assert len(t.segments) >= 1
    text = " ".join(s.text for s in t.segments)
    assert len(text) > 20, f"suspiciously short transcript: {text!r}"
    for seg in t.segments:
        assert 0 <= seg.t0 <= seg.t1 <= 15
        for a, b in zip(seg.words, seg.words[1:], strict=False):
            assert a.t0 <= b.t0  # monotonic word timestamps


@pytest.mark.slow
def test_parakeet_german(wav_de: Path) -> None:
    t = get_asr_engine("parakeet_mlx").transcribe_file(wav_de, PARAKEET)
    check_transcript(t, "parakeet_mlx")
    print("\nPARAKEET DE:", " ".join(s.text for s in t.segments))


@pytest.mark.slow
def test_parakeet_english(wav_en: Path) -> None:
    t = get_asr_engine("parakeet_mlx").transcribe_file(wav_en, PARAKEET)
    check_transcript(t, "parakeet_mlx")
    print("\nPARAKEET EN:", " ".join(s.text for s in t.segments))


@pytest.mark.slow
def test_whisper_english(wav_en: Path) -> None:
    t = get_asr_engine("mlx_whisper").transcribe_file(wav_en, WHISPER)
    check_transcript(t, "mlx_whisper")
    assert t.segments[0].lang == "en"
    print("\nWHISPER EN:", " ".join(s.text for s in t.segments))


def test_unknown_engine_raises() -> None:
    with pytest.raises(ValueError):
        get_asr_engine("bogus")


def test_tokens_to_words_groups_subwords() -> None:
    from dataclasses import dataclass

    from limitlesser.engines.parakeet import tokens_to_words

    @dataclass
    class Tok:
        text: str
        start: float
        end: float

    tokens = [
        Tok(" ge", 0.0, 0.1),
        Tok("ar", 0.1, 0.2),
        Tok("be", 0.2, 0.3),
        Tok("itet", 0.3, 0.4),
        Tok(" Deswegen", 0.5, 0.9),
        Tok(".", 0.9, 1.0),
    ]
    words = tokens_to_words(tokens)
    assert [w.w for w in words] == ["gearbeitet", "Deswegen."]
    assert words[0].t0 == 0.0 and words[0].t1 == 0.4
    assert words[1].t0 == 0.5 and words[1].t1 == 1.0
