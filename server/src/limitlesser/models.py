"""Artifact schemas — the wire/file contract shared with the iOS app.

Field names here bind three surfaces at once: artifact files on disk,
the REST/WS API, and the Swift Codable DTOs. Change with care.
"""

from typing import Literal

from pydantic import BaseModel, Field

from limitlesser.output_language import OutputLanguage


class Provenance(BaseModel):
    engine: str
    model: str | None = None
    params: dict = Field(default_factory=dict)
    prompt_version: int | None = None
    wall_s: float | None = None
    audio_s: float | None = None
    rtf: float | None = None
    finished_at: str | None = None


class LiveSegment(BaseModel):
    id: str
    t0: float
    t1: float
    text: str
    final: bool
    conf: float | None = None
    engine: str
    ts: str


class PolishBlock(BaseModel):
    id: str
    t0: float
    t1: float
    text: str
    source_segment_ids: list[str]
    model: str
    prompt_version: int


class Word(BaseModel):
    w: str
    t0: float
    t1: float


class FinalSegment(BaseModel):
    id: str
    t0: float
    t1: float
    text: str
    lang: str | None = None
    words: list[Word] = Field(default_factory=list)


class FinalTranscript(BaseModel):
    segments: list[FinalSegment]
    provenance: Provenance


class DiarSegment(BaseModel):
    t0: float
    t1: float
    speaker: str


class Diarization(BaseModel):
    segments: list[DiarSegment]
    num_speakers: int
    # Per-cluster voice fingerprint (192-dim CAM++ centroid), keyed by the
    # same labels the segments use — the basis for recurring-speaker matching.
    centroids: dict[str, list[float]] = Field(default_factory=dict)
    provenance: Provenance


class MergedSegment(BaseModel):
    id: str
    t0: float
    t1: float
    speaker: str
    text: str
    words: list[Word] = Field(default_factory=list)


class MergedTranscript(BaseModel):
    segments: list[MergedSegment]
    provenance: Provenance


class Chapter(BaseModel):
    id: str
    title: str
    summary: str
    t0: float
    t1: float
    block_ids: list[str] = Field(default_factory=list)


class Topic(BaseModel):
    id: str
    title: str
    one_liner: str
    t0: float
    t1: float
    chapters: list[Chapter] = Field(default_factory=list)


class Summary(BaseModel):
    kind: Literal["preliminary", "final"]
    topics: list[Topic]
    provenance: Provenance


class TreeNode(BaseModel):
    id: str
    kind: Literal["root", "chapter", "subchapter"]
    # Chapters this node mirrors; >1 when continuations were merged in. The
    # app resolves display title/summary through the chapter (edit overlay
    # included); title/one_liner here are authoritative for root/subchapter.
    ref_chapter_ids: list[str] = Field(default_factory=list)
    title: str
    one_liner: str = ""
    spans: list[list[float]] = Field(default_factory=list)
    block_ids: list[str] = Field(default_factory=list)


class TreeEdge(BaseModel):
    src: str
    dst: str
    kind: Literal["branch", "loopback", "reference"]
    label: str = ""
    # Reserved for cross-recording references; always None in v1.
    dst_recording_id: str | None = None


class ConversationTree(BaseModel):
    kind: Literal["preliminary", "final"]
    nodes: list[TreeNode]
    edges: list[TreeEdge]
    degraded: bool = False
    provenance: Provenance


class Edit(BaseModel):
    id: str
    ts: str
    target_type: Literal["recording", "topic", "chapter", "block", "segment"]
    target_id: str
    field: str
    value: str


class Meta(BaseModel):
    id: str
    title: str
    created_at: str
    language_hint: str | None = None
    live_engine: str
    output_language: OutputLanguage | None = None
    device: str | None = None
    duration_s: float | None = None
    status: str
