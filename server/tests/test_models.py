from pathlib import Path

from limitlesser.models import (
    Chapter,
    Diarization,
    DiarSegment,
    FinalSegment,
    FinalTranscript,
    LiveSegment,
    PolishBlock,
    Provenance,
    Summary,
    Topic,
    Word,
)
from limitlesser.paths import append_jsonl, atomic_write_json, read_jsonl


def test_live_segment_jsonl_roundtrip(tmp_path: Path) -> None:
    path = tmp_path / "live.jsonl"
    seg = LiveSegment(
        id="ls-0001",
        t0=0.0,
        t1=2.5,
        text="hallo welt",
        final=True,
        conf=0.9,
        engine="mac_stream:parakeet",
        ts="2026-08-08T12:00:00",
    )
    append_jsonl(path, seg.model_dump())
    loaded = [LiveSegment.model_validate(o) for o in read_jsonl(path)]
    assert loaded == [seg]


def test_final_transcript_json_roundtrip(tmp_path: Path) -> None:
    ft = FinalTranscript(
        segments=[
            FinalSegment(
                id="fs-0001",
                t0=0.0,
                t1=3.0,
                text="hello world",
                lang="en",
                words=[Word(w="hello", t0=0.0, t1=1.0), Word(w="world", t0=1.1, t1=2.0)],
            )
        ],
        provenance=Provenance(engine="parakeet_mlx", model="v3", rtf=0.05),
    )
    path = tmp_path / "final.json"
    atomic_write_json(path, ft.model_dump())
    import json

    assert FinalTranscript.model_validate(json.loads(path.read_text())) == ft


def test_summary_schema_shape() -> None:
    s = Summary(
        kind="preliminary",
        topics=[
            Topic(
                id="tp-1",
                title="Intro",
                one_liner="Greeting and setup",
                t0=0.0,
                t1=60.0,
                chapters=[
                    Chapter(
                        id="ch-1",
                        title="Hello",
                        summary="They say hello.",
                        t0=0.0,
                        t1=30.0,
                        block_ids=["pb-0001"],
                    )
                ],
            )
        ],
        provenance=Provenance(engine="ollama", model="qwen"),
    )
    dumped = s.model_dump()
    assert dumped["topics"][0]["chapters"][0]["block_ids"] == ["pb-0001"]


def test_polish_block_and_diarization() -> None:
    pb = PolishBlock(
        id="pb-0001",
        t0=0.0,
        t1=45.0,
        text="Clean text.",
        source_segment_ids=["ls-0001"],
        model="qwen",
        prompt_version=1,
    )
    assert pb.model_dump()["source_segment_ids"] == ["ls-0001"]
    d = Diarization(
        segments=[DiarSegment(t0=0, t1=5, speaker="S0")],
        num_speakers=1,
        provenance=Provenance(engine="senko"),
    )
    assert d.segments[0].speaker == "S0"


def test_conversation_tree_roundtrip() -> None:
    from limitlesser.models import ConversationTree, TreeEdge, TreeNode

    tree = ConversationTree(
        kind="final",
        nodes=[
            TreeNode(id="tn-root", kind="root", title="Team Sync"),
            TreeNode(
                id="tn-1",
                kind="chapter",
                ref_chapter_ids=["ch-1-1", "ch-3-1"],
                title="Budget",
                spans=[[0.0, 120.0], [600.0, 720.0]],
            ),
            TreeNode(
                id="tn-1-1",
                kind="subchapter",
                title="Cloud costs",
                one_liner="Spike besprochen",
                spans=[[10.0, 60.0]],
                block_ids=["ms-0001", "ms-0002"],
            ),
        ],
        edges=[
            TreeEdge(src="tn-root", dst="tn-1", kind="branch"),
            TreeEdge(src="tn-1-1", dst="tn-1", kind="loopback", label="zurück zum Budget"),
        ],
        provenance=Provenance(engine="llm", model="m", prompt_version=1),
    )
    data = tree.model_dump()
    assert data["degraded"] is False
    restored = ConversationTree.model_validate(data)
    assert restored.nodes[1].ref_chapter_ids == ["ch-1-1", "ch-3-1"]
    assert restored.edges[1].kind == "loopback"
    assert restored.edges[0].dst_recording_id is None
