"""Artifact file layout and atomic filesystem helpers.

Every pipeline stage persists to its own file under recordings/<id>/ — the
layout here is the contract promised in the design spec (§5.1).
"""

import json
import os
import re
import secrets
import tempfile
from datetime import datetime
from pathlib import Path


def slugify(name: str) -> str:
    slug = re.sub(r"[^a-z0-9._]+", "-", name.lower())
    return re.sub(r"-+", "-", slug).strip("-")


def new_recording_id(now: datetime | None = None) -> str:
    stamp = (now or datetime.now()).strftime("%Y%m%d-%H%M%S")
    return f"{stamp}-{secrets.token_hex(3)}"


def atomic_write_bytes(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def atomic_write_text(path: Path, text: str) -> None:
    atomic_write_bytes(path, text.encode())


def atomic_write_json(path: Path, obj) -> None:
    atomic_write_text(path, json.dumps(obj, ensure_ascii=False, indent=2))


def newest_artifact(candidates) -> "Path | None":
    """The artifact to serve when several model slugs coexist for one stage:
    most recently written wins (a regeneration under a new model produces the
    newest file). Lexicographic picks were previously used and could pin an
    old model's output forever."""
    paths = list(candidates)
    if not paths:
        return None
    return max(paths, key=lambda p: (p.stat().st_mtime, p.name))


def append_jsonl(path: Path, obj) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a", encoding="utf-8") as f:
        f.write(json.dumps(obj, ensure_ascii=False) + "\n")


def read_jsonl(path: Path) -> list:
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


class RecordingPaths:
    def __init__(self, data_dir: Path, rec_id: str):
        self.rec_id = rec_id
        self.base = data_dir / "recordings" / rec_id

    @property
    def meta(self) -> Path:
        return self.base / "meta.json"

    @property
    def audio_m4a(self) -> Path:
        return self.base / "audio" / "recording.m4a"

    @property
    def audio_ogg(self) -> Path:
        return self.base / "audio" / "recording.ogg"

    @property
    def audio_wav16k(self) -> Path:
        return self.base / "audio" / "recording.16k.wav"

    def live(self, engine_slug: str) -> Path:
        return self.base / "live" / f"{slugify(engine_slug)}.jsonl"

    def polish(self, model_slug: str) -> Path:
        return self.base / "polish" / f"{slugify(model_slug)}.jsonl"

    def summary(self, kind: str, model_slug: str) -> Path:
        return self.base / "summary" / f"{kind}.{slugify(model_slug)}.json"

    def final(self, engine_model_slug: str) -> Path:
        return self.base / "final" / f"{slugify(engine_model_slug)}.json"

    def tree(self, kind: str, model_slug: str) -> Path:
        return self.base / "tree" / f"{kind}.{slugify(model_slug)}.json"

    def diarization(self, engine: str) -> Path:
        return self.base / "diarization" / f"{slugify(engine)}.json"

    def diarization_windows(self, engine: str) -> Path:
        return self.base / "diarization" / f"{slugify(engine)}.windows.npz"

    @property
    def merged(self) -> Path:
        return self.base / "merged" / "final.diarized.json"

    @property
    def edits(self) -> Path:
        return self.base / "edits" / "edits.jsonl"

    @property
    def highlights(self) -> Path:
        return self.base / "highlights.jsonl"

    @property
    def highlights_lock(self) -> Path:
        return self.base / ".highlights.jsonl.lock"

    @property
    def timings(self) -> Path:
        return self.base / "timings.json"

    def ensure(self) -> "RecordingPaths":
        subdirs = (
            "audio",
            "live",
            "polish",
            "summary",
            "final",
            "diarization",
            "merged",
            "edits",
            "tree",
        )
        for sub in subdirs:
            (self.base / sub).mkdir(parents=True, exist_ok=True)
        return self
