import wave
from pathlib import Path

import pytest

from limitlesser.audio import normalize_to_m4a, probe_duration, transcode_to_wav16k, wav_pcm_chunks

FIXTURES = Path(__file__).parent / "fixtures"
DE_10S = FIXTURES / "de-10s.mp3"


def test_fixtures_exist() -> None:
    for name in ["de-60s.mp3", "en-60s.mp3", "mixed-120s.mp3", "de-10s.mp3", "en-10s.mp3"]:
        assert (FIXTURES / name).exists(), f"missing fixture {name} — run scripts/make-fixtures.sh"


def test_probe_duration() -> None:
    assert probe_duration(DE_10S) == pytest.approx(10.0, abs=1.5)


def test_transcode_to_wav16k(tmp_path: Path) -> None:
    dst = tmp_path / "out" / "recording.16k.wav"
    transcode_to_wav16k(DE_10S, dst)
    with wave.open(str(dst)) as w:
        assert w.getframerate() == 16000
        assert w.getnchannels() == 1
        assert w.getsampwidth() == 2
        assert w.getnframes() / 16000 == pytest.approx(10.0, abs=1.5)


def test_wav_pcm_chunks(tmp_path: Path) -> None:
    dst = tmp_path / "x.wav"
    transcode_to_wav16k(DE_10S, dst)
    chunks = list(wav_pcm_chunks(dst, chunk_ms=500))
    assert 18 <= len(chunks) <= 22
    # 500 ms of s16le mono @16 kHz = 0.5 * 16000 * 2 bytes
    assert all(len(c) == 16000 for c in chunks[:-1])
    assert 0 < len(chunks[-1]) <= 16000


def test_normalize_ogg_to_atomic_m4a(tmp_path: Path) -> None:
    import subprocess

    ogg = tmp_path / "source.ogg"
    subprocess.run(
        [
            "ffmpeg",
            "-y",
            "-loglevel",
            "error",
            "-i",
            str(DE_10S),
            "-c:a",
            "libopus",
            str(ogg),
        ],
        check=True,
    )
    destination = tmp_path / "audio" / "recording.m4a"

    normalize_to_m4a(ogg, destination)

    assert destination.exists()
    assert destination.read_bytes() != ogg.read_bytes()
    assert probe_duration(destination) == pytest.approx(10.0, abs=1.5)
    assert [path for path in destination.parent.iterdir() if path != destination] == []


def test_probe_duration_empty_file_raises_clear_error(tmp_path: Path) -> None:
    import wave

    from limitlesser.audio import AudioError

    empty = tmp_path / "empty.wav"
    with wave.open(str(empty), "wb") as w:  # header only, zero frames
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(16000)

    with pytest.raises(AudioError, match="empty or corrupt"):
        probe_duration(empty)
