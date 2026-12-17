"""Engine protocols — the seams that make every pipeline step swappable."""

from pathlib import Path
from typing import Protocol

from limitlesser.models import FinalTranscript, LiveSegment


class AsrEngine(Protocol):
    name: str

    def transcribe_file(self, wav16k: Path, model: str) -> FinalTranscript:
        """Blocking full-file transcription with word timestamps (run in a thread)."""
        ...


class StreamingAsrSession(Protocol):
    def feed(self, pcm_s16le: bytes) -> list[LiveSegment]:
        """Feed a chunk of s16le mono 16 kHz PCM; may return new/updated segments."""
        ...

    def finish(self) -> list[LiveSegment]:
        """Flush and return any remaining segments, all finalized."""
        ...
