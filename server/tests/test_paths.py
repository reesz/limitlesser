import json
import re
from datetime import datetime
from pathlib import Path

from limitlesser.paths import (
    RecordingPaths,
    append_jsonl,
    atomic_write_json,
    new_recording_id,
    read_jsonl,
    slugify,
)


def test_recording_paths_layout(data_dir: Path) -> None:
    rp = RecordingPaths(data_dir, "20260808-120000-abc123")
    base = data_dir / "recordings" / "20260808-120000-abc123"
    assert rp.meta == base / "meta.json"
    assert rp.audio_ogg == base / "audio" / "recording.ogg"
    assert rp.audio_m4a == base / "audio" / "recording.m4a"
    assert rp.audio_wav16k == base / "audio" / "recording.16k.wav"
    assert rp.live("mac_stream") == base / "live" / "mac_stream.jsonl"
    assert rp.polish("qwen3-30b") == base / "polish" / "qwen3-30b.jsonl"
    assert rp.summary("preliminary", "qwen3-30b") == base / "summary" / "preliminary.qwen3-30b.json"
    assert rp.summary("final", "qwen3-30b") == base / "summary" / "final.qwen3-30b.json"
    assert rp.final("parakeet-tdt-0-6b-v3") == base / "final" / "parakeet-tdt-0-6b-v3.json"
    assert rp.diarization("senko") == base / "diarization" / "senko.json"
    assert rp.merged == base / "merged" / "final.diarized.json"
    assert rp.edits == base / "edits" / "edits.jsonl"
    assert rp.timings == base / "timings.json"
    rp.ensure()
    assert (base / "audio").is_dir()
    assert (base / "live").is_dir()


def test_atomic_write_json_no_partial(data_dir: Path) -> None:
    target = data_dir / "x" / "y.json"
    atomic_write_json(target, {"a": 1, "b": [1, 2]})
    assert json.loads(target.read_text()) == {"a": 1, "b": [1, 2]}
    leftovers = [p for p in target.parent.iterdir() if p != target]
    assert leftovers == []


def test_append_and_read_jsonl(data_dir: Path) -> None:
    target = data_dir / "log.jsonl"
    append_jsonl(target, {"i": 1})
    append_jsonl(target, {"i": 2})
    assert read_jsonl(target) == [{"i": 1}, {"i": 2}]
    assert read_jsonl(data_dir / "missing.jsonl") == []


def test_slugify() -> None:
    assert slugify("qwen3:30b-a3b-instruct-2507-q4_K_M") == "qwen3-30b-a3b-instruct-2507-q4_k_m"
    assert slugify("mlx-community/parakeet-tdt-0.6b-v3") == "mlx-community-parakeet-tdt-0.6b-v3"
    assert slugify("On Device:de-DE") == "on-device-de-de"


def test_new_recording_id() -> None:
    rid = new_recording_id(datetime(2026, 8, 8, 12, 0, 0))
    assert re.fullmatch(r"20260808-120000-[0-9a-f]{6}", rid)


def test_tree_paths(tmp_path: Path) -> None:
    p = RecordingPaths(tmp_path, "rec-1").ensure()
    assert p.tree("final", "qwen3:30b") == p.base / "tree" / "final.qwen3-30b.json"
    assert (p.base / "tree").is_dir()
