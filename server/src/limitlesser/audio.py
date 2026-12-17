"""ffmpeg/ffprobe helpers and PCM chunking for streaming tests."""

import os
import subprocess
import tempfile
import wave
from collections.abc import Iterator
from pathlib import Path


class AudioError(RuntimeError):
    pass


def _run(cmd: list[str]) -> str:
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise AudioError(f"{cmd[0]} failed: {proc.stderr.strip()[:500]}")
    return proc.stdout


def probe_duration(path: Path | str) -> float:
    out = _run(
        [
            "ffprobe",
            "-v",
            "error",
            "-show_entries",
            "format=duration",
            "-of",
            "default=nw=1:nk=1",
            str(path),
        ]
    )
    value = out.strip()
    try:
        duration = float(value)
    except ValueError:
        raise AudioError(
            f"could not determine duration of {path} (ffprobe said {value!r}) — "
            "the audio file is empty or corrupt"
        ) from None
    if duration <= 0:
        raise AudioError(f"{path} has zero duration — the audio file is empty or corrupt")
    return duration


def transcode_to_wav16k(src: Path | str, dst: Path) -> None:
    """Normalize any input audio to 16 kHz mono s16le WAV (atomic write)."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=dst.parent, prefix=f".{dst.name}.", suffix=".wav")
    os.close(fd)
    try:
        _run(
            [
                "ffmpeg",
                "-y",
                "-loglevel",
                "error",
                "-vn",
                "-i",
                str(src),
                "-ac",
                "1",
                "-ar",
                "16000",
                "-c:a",
                "pcm_s16le",
                "-f",
                "wav",
                tmp,
            ]
        )
        os.replace(tmp, dst)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def is_mp4_container(path: Path | str) -> bool:
    """True when the file starts with an ISO-media 'ftyp' box — i.e. it is a
    real MP4/M4A container, not foreign bytes (mp3/wav/…) hiding behind the
    .m4a name. AVPlayer plays such impostors as silence."""
    try:
        with open(path, "rb") as f:
            return f.read(8)[4:8] == b"ftyp"
    except OSError:
        return False


def normalize_to_m4a(src: Path | str, dst: Path) -> None:
    """Convert uploaded audio to canonical AAC/M4A with atomic publication.
    src == dst is fine: ffmpeg writes to a sibling temp file first."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=dst.parent, prefix=f".{dst.name}.", suffix=".m4a")
    os.close(fd)
    try:
        _run(
            [
                "ffmpeg",
                "-y",
                "-loglevel",
                "error",
                "-vn",
                "-i",
                str(src),
                "-c:a",
                "aac",
                # moov atom up front: AVPlayer starts range-streaming without
                # first fetching the file tail.
                "-movflags",
                "+faststart",
                "-f",
                "ipod",
                tmp,
            ]
        )
        os.replace(tmp, dst)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def wav_pcm_chunks(path: Path | str, chunk_ms: int = 500) -> Iterator[bytes]:
    """Yield raw s16le PCM chunks from a 16 kHz mono WAV file."""
    with wave.open(str(path)) as w:
        if w.getframerate() != 16000 or w.getnchannels() != 1 or w.getsampwidth() != 2:
            raise AudioError(f"{path} is not 16 kHz mono s16le")
        frames_per_chunk = int(16000 * chunk_ms / 1000)
        while True:
            data = w.readframes(frames_per_chunk)
            if not data:
                break
            yield data
