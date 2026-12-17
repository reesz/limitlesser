"""Conversation tree stage: assembly/validation/repair + LLM handler paths."""

import json
from pathlib import Path

import pytest

from limitlesser.config import PipelineConfig
from limitlesser.models import (
    Chapter,
    MergedSegment,
    MergedTranscript,
    Provenance,
    Summary,
    Topic,
)
from limitlesser.paths import RecordingPaths, atomic_write_json
from limitlesser.queue import BlockedError, JobContext
from limitlesser.stages import tree as tree_stage
from limitlesser.stages.tree import (
    assemble_tree,
    candidate_pairs,
    fallback_tree,
    flatten_summary,
)

PROV = Provenance(engine="llm", model="m", prompt_version=1)


def ch(n: int, t0: float, t1: float, title: str = "") -> Chapter:
    return Chapter(
        id=f"ch-1-{n}",
        title=title or f"C{n}",
        summary=f"S{n}",
        t0=t0,
        t1=t1,
        block_ids=[f"b{n}"],
    )


def flat_of(*chapters: Chapter) -> list:
    return [("T", c) for c in chapters]


def row(cid: str, parent: str = "root", continues: str = "", revisit: str = "", label: str = ""):
    return {
        "id": cid,
        "parent": parent,
        "continues": continues,
        "revisit_of": revisit,
        "label": label,
    }


def test_flatten_summary_chronological() -> None:
    s = Summary(
        kind="final",
        topics=[
            Topic(id="tp-1", title="A", one_liner="", t0=0, t1=10, chapters=[ch(1, 0, 10)]),
            Topic(id="tp-2", title="B", one_liner="", t0=10, t1=20, chapters=[ch(2, 10, 20)]),
        ],
        provenance=PROV,
    )
    flat = flatten_summary(s)
    assert [c.id for _, c in flat] == ["ch-1-1", "ch-1-2"]
    assert flat[0][0] == "A"


def test_branch_parents_and_root() -> None:
    flat = flat_of(ch(1, 0, 10), ch(2, 10, 20), ch(3, 20, 30))
    graph = {
        "chapters": [
            row("ch-1-1"),
            row("ch-1-2", parent="ch-1-1"),
            row("ch-1-3", parent="ch-1-1"),
        ],
        "references": [],
        "splits": [],
    }
    tree = assemble_tree(flat, graph, {}, "Rec", "final", PROV)
    root = tree.nodes[0]
    assert root.kind == "root" and root.id == "tn-root" and root.title == "Rec"
    by_ref = {n.ref_chapter_ids[0]: n for n in tree.nodes if n.kind == "chapter"}
    branch = {(e.src, e.dst) for e in tree.edges if e.kind == "branch"}
    assert ("tn-root", by_ref["ch-1-1"].id) in branch
    assert (by_ref["ch-1-1"].id, by_ref["ch-1-2"].id) in branch
    assert (by_ref["ch-1-1"].id, by_ref["ch-1-3"].id) in branch
    assert not tree.degraded


def test_continuation_merges_spans_and_reparents_children() -> None:
    flat = flat_of(ch(1, 0, 10), ch(2, 10, 20), ch(3, 20, 30), ch(4, 30, 40))
    graph = {
        "chapters": [
            row("ch-1-1"),
            row("ch-1-2", parent="ch-1-1"),
            row("ch-1-3", parent="ch-1-2", continues="ch-1-1"),  # resumes ch-1-1
            row("ch-1-4", parent="ch-1-3"),
        ],
        "references": [],
        "splits": [],
    }
    tree = assemble_tree(flat, graph, {}, "Rec", "final", PROV)
    chapter_nodes = [n for n in tree.nodes if n.kind == "chapter"]
    assert len(chapter_nodes) == 3  # ch-1-3 folded into ch-1-1's node
    merged = next(n for n in chapter_nodes if len(n.ref_chapter_ids) == 2)
    assert merged.ref_chapter_ids == ["ch-1-1", "ch-1-3"]
    assert merged.spans == [[0.0, 10.0], [20.0, 30.0]]
    # ch-1-4's branch edge starts at the merged node
    node4 = next(n for n in chapter_nodes if n.ref_chapter_ids == ["ch-1-4"])
    assert any(e.src == merged.id and e.dst == node4.id and e.kind == "branch" for e in tree.edges)
    # no loopback edges for continuations
    assert not [e for e in tree.edges if e.kind == "loopback"]


def test_continuation_chain_flattens_to_earliest() -> None:
    flat = flat_of(ch(1, 0, 10), ch(2, 10, 20), ch(3, 20, 30))
    graph = {
        "chapters": [
            row("ch-1-1"),
            row("ch-1-2", parent="ch-1-1", continues="ch-1-1"),
            row("ch-1-3", parent="ch-1-2", continues="ch-1-2"),
        ],
        "references": [],
        "splits": [],
    }
    tree = assemble_tree(flat, graph, {}, "Rec", "final", PROV)
    chapter_nodes = [n for n in tree.nodes if n.kind == "chapter"]
    assert len(chapter_nodes) == 1
    assert chapter_nodes[0].ref_chapter_ids == ["ch-1-1", "ch-1-2", "ch-1-3"]


def test_revisit_creates_loopback_edge() -> None:
    flat = flat_of(ch(1, 0, 10), ch(2, 10, 20), ch(3, 20, 30))
    graph = {
        "chapters": [
            row("ch-1-1"),
            row("ch-1-2", parent="ch-1-1"),
            row("ch-1-3", parent="ch-1-2", revisit="ch-1-1", label="zurück zum Budget"),
        ],
        "references": [],
        "splits": [],
    }
    tree = assemble_tree(flat, graph, {}, "Rec", "final", PROV)
    assert len([n for n in tree.nodes if n.kind == "chapter"]) == 3
    loops = [e for e in tree.edges if e.kind == "loopback"]
    assert len(loops) == 1
    by_ref = {n.ref_chapter_ids[0]: n for n in tree.nodes if n.kind == "chapter"}
    assert loops[0].src == by_ref["ch-1-3"].id
    assert loops[0].dst == by_ref["ch-1-1"].id
    assert loops[0].label == "zurück zum Budget"


def test_continues_wins_over_revisit() -> None:
    flat = flat_of(ch(1, 0, 10), ch(2, 10, 20))
    graph = {
        "chapters": [
            row("ch-1-1"),
            row("ch-1-2", parent="ch-1-1", continues="ch-1-1", revisit="ch-1-1"),
        ],
        "references": [],
        "splits": [],
    }
    tree = assemble_tree(flat, graph, {}, "Rec", "final", PROV)
    assert len([n for n in tree.nodes if n.kind == "chapter"]) == 1
    assert not [e for e in tree.edges if e.kind == "loopback"]


def test_repair_unknown_and_forward_parents() -> None:
    flat = flat_of(ch(1, 0, 10), ch(2, 10, 20), ch(3, 20, 30))
    graph = {
        "chapters": [
            row("ch-1-1", parent="ch-9-9"),  # unknown → root (first chapter)
            row("ch-1-2", parent="ch-1-3"),  # forward → preceding chapter ch-1-1
            row("ch-1-3", continues="ch-9-9", revisit="ch-1-9"),  # unknown → cleared
            {"id": "ch-7-7", "parent": "root", "continues": "", "revisit_of": "", "label": ""},
        ],
        "references": [],
        "splits": [],
    }
    tree = assemble_tree(flat, graph, {}, "Rec", "final", PROV)
    by_ref = {n.ref_chapter_ids[0]: n for n in tree.nodes if n.kind == "chapter"}
    assert len(by_ref) == 3  # unknown graph row ignored, all real chapters present
    branch = {(e.src, e.dst) for e in tree.edges if e.kind == "branch"}
    assert ("tn-root", by_ref["ch-1-1"].id) in branch
    assert (by_ref["ch-1-1"].id, by_ref["ch-1-2"].id) in branch
    assert not [e for e in tree.edges if e.kind == "loopback"]


def test_chapter_missing_from_graph_gets_preceding_parent() -> None:
    flat = flat_of(ch(1, 0, 10), ch(2, 10, 20))
    graph = {"chapters": [row("ch-1-1")], "references": [], "splits": []}
    tree = assemble_tree(flat, graph, {}, "Rec", "final", PROV)
    by_ref = {n.ref_chapter_ids[0]: n for n in tree.nodes if n.kind == "chapter"}
    branch = {(e.src, e.dst) for e in tree.edges if e.kind == "branch"}
    assert (by_ref["ch-1-1"].id, by_ref["ch-1-2"].id) in branch


def test_references_canonicalized_and_deduped() -> None:
    flat = flat_of(ch(1, 0, 10), ch(2, 10, 20), ch(3, 20, 30), ch(4, 30, 40))
    graph = {
        "chapters": [
            row("ch-1-1"),
            row("ch-1-2", parent="ch-1-1"),
            row("ch-1-3", parent="ch-1-1", continues="ch-1-1"),
            row("ch-1-4", parent="ch-1-2"),
        ],
        "references": [
            {"src": "ch-1-4", "dst": "ch-1-1", "label": "hängt am Budget"},
            {"src": "ch-1-4", "dst": "ch-1-1", "label": "dup"},
            {"src": "ch-1-3", "dst": "ch-1-1", "label": "self after merge"},  # dropped
            {"src": "ch-1-2", "dst": "ch-9-9", "label": "unknown"},  # dropped
        ],
        "splits": [],
    }
    tree = assemble_tree(flat, graph, {}, "Rec", "final", PROV)
    refs = [e for e in tree.edges if e.kind == "reference"]
    assert len(refs) == 1 and refs[0].label == "hängt am Budget"


def test_adjacent_transition_is_not_a_reference() -> None:
    flat = flat_of(ch(1, 0, 10), ch(2, 10, 20))
    graph = {
        "chapters": [row("ch-1-1"), row("ch-1-2", parent="ch-1-1")],
        "references": [{"src": "ch-1-2", "dst": "ch-1-1", "label": "natural flow"}],
        "splits": [],
    }

    tree = assemble_tree(flat, graph, {}, "Rec", "final", PROV)

    assert not [edge for edge in tree.edges if edge.kind == "reference"]


def test_forward_reference_direction_repaired() -> None:
    flat = flat_of(ch(1, 0, 10), ch(2, 10, 20), ch(3, 20, 30))
    graph = {
        "chapters": [row("ch-1-1"), row("ch-1-2"), row("ch-1-3")],
        "references": [
            # model emitted the callback forwards in time — swap, don't drop
            {"src": "ch-1-1", "dst": "ch-1-3", "label": "echo"},
        ],
        "splits": [],
    }
    tree = assemble_tree(flat, graph, {}, "Rec", "final", PROV)
    refs = [e for e in tree.edges if e.kind == "reference"]
    by_ref = {n.ref_chapter_ids[0]: n for n in tree.nodes if n.kind == "chapter"}
    assert len(refs) == 1
    assert refs[0].src == by_ref["ch-1-3"].id
    assert refs[0].dst == by_ref["ch-1-1"].id


def test_split_produces_subchapter_nodes() -> None:
    c = Chapter(id="ch-1-1", title="Big", summary="S", t0=0, t1=30, block_ids=["b1", "b2", "b3"])
    flat = [("T", c)]
    graph = {"chapters": [row("ch-1-1")], "references": [], "splits": ["ch-1-1"]}
    splits = {
        "ch-1-1": [
            {
                "title": "P1",
                "one_liner": "x",
                "block_ids": ["b1"],
                "t0": 0.0,
                "t1": 10.0,
                "grows_from_previous": False,
            },
            {
                "title": "P2",
                "one_liner": "y",
                "block_ids": ["b2", "b3"],
                "t0": 10.0,
                "t1": 30.0,
                "grows_from_previous": True,
            },
        ]
    }
    tree = assemble_tree(flat, graph, splits, "Rec", "final", PROV)
    subs = [n for n in tree.nodes if n.kind == "subchapter"]
    assert [s.title for s in subs] == ["P1", "P2"]
    parent = next(n for n in tree.nodes if n.kind == "chapter")
    branch = {(e.src, e.dst) for e in tree.edges if e.kind == "branch"}
    assert (parent.id, subs[0].id) in branch  # first hangs off the chapter
    assert (subs[0].id, subs[1].id) in branch  # chained via grows_from_previous
    assert subs[0].block_ids == ["b1"]


def test_split_with_foreign_blocks_dropped() -> None:
    c = Chapter(id="ch-1-1", title="Big", summary="S", t0=0, t1=30, block_ids=["b1"])
    graph = {"chapters": [row("ch-1-1")], "references": [], "splits": ["ch-1-1"]}
    splits = {
        "ch-1-1": [
            {
                "title": "P1",
                "one_liner": "",
                "block_ids": ["zz"],
                "t0": 0.0,
                "t1": 1.0,
                "grows_from_previous": False,
            },
        ]
    }
    tree = assemble_tree([("T", c)], graph, splits, "Rec", "final", PROV)
    assert not [n for n in tree.nodes if n.kind == "subchapter"]


def test_fallback_tree_chronological_chain() -> None:
    flat = flat_of(ch(1, 0, 10), ch(2, 10, 20), ch(3, 20, 30))
    tree = fallback_tree(flat, "Rec", "final", PROV)
    assert tree.degraded
    branch = [(e.src, e.dst) for e in tree.edges if e.kind == "branch"]
    ids = [n.id for n in tree.nodes]
    assert branch == [(ids[0], ids[1]), (ids[1], ids[2]), (ids[2], ids[3])]


def test_candidate_pairs_threshold_nonadjacent_topk() -> None:
    flat = flat_of(ch(1, 0, 10), ch(2, 10, 20), ch(3, 20, 30), ch(4, 30, 40))
    vectors = {
        "ch-1-1": [1.0, 0.0],
        "ch-1-2": [0.0, 1.0],
        "ch-1-3": [0.0, 1.0],  # similar to ch-1-2 but adjacent — excluded
        "ch-1-4": [0.99, 0.1],  # 1↔4 similar, non-adjacent
    }
    pairs = candidate_pairs(vectors, flat, threshold=0.7, limit=8)
    assert [(a, b) for a, b, _ in pairs] == [("ch-1-1", "ch-1-4")]
    assert candidate_pairs(vectors, flat, threshold=0.7, limit=0) == []


def test_topic_boundaries_repair_long_degenerate_chain() -> None:
    chapters = [ch(i, float(i - 1), float(i)) for i in range(1, 61)]
    flat = [
        ("Architecture" if i < 20 else "Analytics" if i < 40 else "Release", chapter)
        for i, chapter in enumerate(chapters)
    ]
    graph = {
        "chapters": [
            row(chapter.id, parent="root" if i == 0 else chapters[i - 1].id)
            for i, chapter in enumerate(chapters)
        ],
        "references": [
            {"src": chapters[50].id, "dst": chapters[10].id, "label": "earlier decision"}
        ],
        "splits": [],
    }

    repaired = tree_stage._repair_topic_boundaries(flat, graph)
    parents = {entry["id"]: entry["parent"] for entry in repaired["chapters"]}

    assert parents[chapters[0].id] == "root"
    assert parents[chapters[20].id] == "root"
    assert parents[chapters[40].id] == "root"
    assert parents[chapters[21].id] == chapters[20].id
    assert repaired["references"] == graph["references"]


def test_topic_boundaries_leave_non_degenerate_graph_unchanged() -> None:
    chapters = [ch(i, float(i - 1), float(i)) for i in range(1, 61)]
    flat = [(f"Topic {i // 10}", chapter) for i, chapter in enumerate(chapters)]
    graph = {
        "chapters": [
            row(
                chapter.id,
                parent="root" if i % 10 == 0 else chapters[(i // 10) * 10].id,
            )
            for i, chapter in enumerate(chapters)
        ],
        "references": [],
        "splits": [],
    }

    assert tree_stage._repair_topic_boundaries(flat, graph) is graph


# -- stage handler tests (fake LLM) ------------------------------------------


class FakeDb:
    def __init__(self):
        self.chapter_vectors: dict = {}
        self.output_language = None

    async def replace_chapter_embeddings(self, rec_id, model, vectors):
        self.chapter_vectors[rec_id] = (model, vectors)

    async def edits_for_recording(self, rec_id):
        return []

    async def get_recording(self, rec_id):
        from types import SimpleNamespace

        return SimpleNamespace(output_language=self.output_language)


class FakeQueue:
    llm = None

    async def record_rtf(self, ctx, engine, model, wall_s, audio_s):
        pass


class TreeLlm:
    """Graph pass + split pass fake; records prompts for assertions."""

    def __init__(self, graph=None, parts=None, links=None, fail_graph=False):
        self.graph = graph
        self.parts = parts or {"parts": []}
        self.links = links or {"links": []}
        self.fail_graph = fail_graph
        self.calls: list[str] = []
        self.systems: list[str] = []
        self.embed_calls: list[str] = []
        self.output_budgets: list[int | None] = []
        self.context_windows: list[int] = []
        self.schemas: list[dict] = []

    async def chat_json(
        self,
        model,
        system,
        user,
        schema,
        num_ctx,
        temperature=0.1,
        max_output_tokens=None,
    ):
        from limitlesser.engines.llm import LlmOutputError

        self.calls.append(user)
        self.systems.append(system)
        self.output_budgets.append(max_output_tokens)
        self.context_windows.append(num_ctx)
        self.schemas.append(schema)
        if "splits" in schema.get("properties", {}):
            if self.fail_graph:
                raise LlmOutputError("degenerate")
            return self.graph
        if "links" in schema.get("properties", {}):
            return self.links
        return self.parts

    async def embed(self, model, text):
        self.embed_calls.append(text)
        return [1.0, 0.0] if "Budget" in text else [0.0, 1.0]


def write_summary(paths: RecordingPaths, kind: str) -> None:
    atomic_write_json(
        paths.summary(kind, "m"),
        {
            "kind": kind,
            "topics": [
                {
                    "id": "tp-1",
                    "title": "T",
                    "one_liner": "",
                    "t0": 0.0,
                    "t1": 30.0,
                    "chapters": [
                        {
                            "id": "ch-1-1",
                            "title": "Budget",
                            "summary": "S1",
                            "t0": 0.0,
                            "t1": 10.0,
                            "block_ids": ["ms-1"],
                        },
                        {
                            "id": "ch-1-2",
                            "title": "Hiring",
                            "summary": "S2",
                            "t0": 10.0,
                            "t1": 20.0,
                            "block_ids": ["ms-2"],
                        },
                        {
                            "id": "ch-1-3",
                            "title": "Budget again",
                            "summary": "S3",
                            "t0": 20.0,
                            "t1": 30.0,
                            "block_ids": ["ms-3"],
                        },
                    ],
                }
            ],
            "provenance": {"engine": "llm", "model": "m"},
        },
    )


def write_large_summary(paths: RecordingPaths, chapter_count: int) -> dict:
    chapters = [
        {
            "id": f"ch-1-{i}",
            "title": f"Chapter {i}",
            "summary": f"Summary {i}",
            "t0": float(i - 1),
            "t1": float(i),
            "block_ids": [f"ms-{i}"],
        }
        for i in range(1, chapter_count + 1)
    ]
    atomic_write_json(
        paths.summary("final", "m"),
        {
            "kind": "final",
            "topics": [
                {
                    "id": "tp-1",
                    "title": "T",
                    "one_liner": "",
                    "t0": 0.0,
                    "t1": float(chapter_count),
                    "chapters": chapters,
                }
            ],
            "provenance": {"engine": "llm", "model": "m"},
        },
    )
    return {
        "chapters": [
            {
                "id": chapter["id"],
                "parent": "root",
                "continues": "",
                "revisit_of": "",
                "label": "",
            }
            for chapter in chapters
        ],
        "references": [],
        "splits": [],
    }


def make_ctx(data_dir: Path, llm: TreeLlm, stage: str = "tree_final") -> JobContext:
    paths = RecordingPaths(data_dir, "rec-1").ensure()
    return JobContext(
        recording_id="rec-1",
        stage=stage,
        params={"llm": llm},
        paths=paths,
        db=FakeDb(),
        config=PipelineConfig(),
        queue=FakeQueue(),
    )


GRAPH = {
    "chapters": [
        {"id": "ch-1-1", "parent": "root", "continues": "", "revisit_of": "", "label": ""},
        {"id": "ch-1-2", "parent": "ch-1-1", "continues": "", "revisit_of": "", "label": ""},
        {
            "id": "ch-1-3",
            "parent": "ch-1-2",
            "continues": "",
            "revisit_of": "ch-1-1",
            "label": "wieder Budget",
        },
    ],
    "references": [],
    "splits": [],
}


async def test_run_final_writes_artifact_and_embeddings(data_dir: Path) -> None:
    llm = TreeLlm(graph=GRAPH)
    ctx = make_ctx(data_dir, llm)
    write_summary(ctx.paths, "final")
    atomic_write_json(
        ctx.paths.meta,
        {
            "id": "rec-1",
            "title": "Rec",
            "created_at": "x",
            "live_engine": "none",
            "status": "ready",
        },
    )
    atomic_write_json(
        ctx.paths.merged,
        MergedTranscript(
            segments=[
                MergedSegment(
                    id=f"ms-{i}",
                    t0=i * 10.0,
                    t1=i * 10 + 9.0,
                    speaker="SPEAKER_00",
                    text=f"text {i}",
                )
                for i in (1, 2, 3)
            ],
            provenance=Provenance(engine="x"),
        ).model_dump(),
    )
    await tree_stage.run_final(ctx)
    out = json.loads(ctx.paths.tree("final", ctx.config.steps.tree.model).read_text())
    assert out["kind"] == "final" and not out["degraded"]
    assert [e for e in out["edges"] if e["kind"] == "loopback"]
    assert ctx.db.chapter_vectors["rec-1"][1].keys() == {"ch-1-1", "ch-1-2", "ch-1-3"}
    # candidate pair (ch-1-1 ↔ ch-1-3 both embed as "Budget") reached the prompt
    assert "ch-1-1" in llm.calls[0] and "Candidate" in llm.calls[0]


async def test_run_final_classifies_candidate_pairs_in_separate_pass(data_dir: Path) -> None:
    graph = {
        "chapters": [
            row("ch-1-1"),
            row("ch-1-2", parent="ch-1-1"),
            row("ch-1-3", parent="ch-1-2"),
        ],
        "references": [],
        "splits": [],
    }
    links = {
        "links": [
            {
                "later": "ch-1-3",
                "earlier": "ch-1-1",
                "kind": "revisit",
                "label": "back to budget",
            }
        ]
    }
    llm = TreeLlm(graph=graph, links=links)
    ctx = make_ctx(data_dir, llm)
    write_summary(ctx.paths, "final")

    await tree_stage.run_final(ctx)

    out = json.loads(ctx.paths.tree("final", ctx.config.steps.tree.model).read_text())
    assert len(llm.calls) == 2
    assert "Budget again" in llm.calls[1]
    assert "Budget" in llm.calls[1]
    assert [edge for edge in out["edges"] if edge["kind"] == "loopback"]


async def test_run_final_scales_graph_output_budget_for_250_chapters(data_dir: Path) -> None:
    ctx = make_ctx(data_dir, TreeLlm())
    ctx.params["llm"].graph = write_large_summary(ctx.paths, chapter_count=250)

    await tree_stage.run_final(ctx)

    assert ctx.params["llm"].output_budgets == [18048, 2048]
    assert ctx.params["llm"].context_windows == [65536, 65536]
    graph_schema = ctx.params["llm"].schemas[0]["properties"]
    assert graph_schema["references"]["maxItems"] == 24
    assert graph_schema["splits"]["maxItems"] == 5
    assert ctx.params["llm"].schemas[1]["properties"]["links"]["maxItems"] == 8


async def test_run_final_falls_back_degraded_on_llm_failure(data_dir: Path) -> None:
    llm = TreeLlm(graph=None, fail_graph=True)
    ctx = make_ctx(data_dir, llm)
    write_summary(ctx.paths, "final")
    await tree_stage.run_final(ctx)
    out = json.loads(ctx.paths.tree("final", ctx.config.steps.tree.model).read_text())
    assert out["degraded"] is True
    assert len([n for n in out["nodes"] if n["kind"] == "chapter"]) == 3


async def test_run_final_falls_back_degraded_on_malformed_shape(data_dir: Path) -> None:
    # Valid JSON, wrong shape (a list) — must degrade, not crash the job.
    llm = TreeLlm(graph=[{"id": "c1"}])
    ctx = make_ctx(data_dir, llm)
    write_summary(ctx.paths, "final")
    await tree_stage.run_final(ctx)
    out = json.loads(ctx.paths.tree("final", ctx.config.steps.tree.model).read_text())
    assert out["degraded"] is True


async def test_run_final_retries_graph_missing_chapters(data_dir: Path) -> None:
    class IncompleteThenCompleteLlm(TreeLlm):
        def __init__(self):
            super().__init__(graph=None)
            self.graphs = [
                {"chapters": GRAPH["chapters"][:1], "references": [], "splits": []},
                GRAPH,
            ]

        async def chat_json(self, *args, **kwargs):
            schema = args[3]
            if "splits" in schema.get("properties", {}):
                self.graph = self.graphs.pop(0)
            return await super().chat_json(*args, **kwargs)

    llm = IncompleteThenCompleteLlm()
    ctx = make_ctx(data_dir, llm)
    write_summary(ctx.paths, "final")

    await tree_stage.run_final(ctx)

    out = json.loads(ctx.paths.tree("final", ctx.config.steps.tree.model).read_text())
    assert sum(call.startswith("Chapters grouped") for call in llm.calls) == 2
    assert out["degraded"] is False
    assert [edge for edge in out["edges"] if edge["kind"] == "loopback"]


def test_graph_shape_guard() -> None:
    ok = {"chapters": [{"id": "c1"}], "references": [], "splits": []}
    assert tree_stage._graph_shape_ok(ok)
    assert not tree_stage._graph_shape_ok([ok])
    assert not tree_stage._graph_shape_ok({"chapters": ["c1"]})
    assert not tree_stage._graph_shape_ok({"chapters": [], "references": [3]})
    assert not tree_stage._graph_shape_ok({"chapters": [], "splits": "c1"})


async def test_run_final_blocked_on_missing_model(data_dir: Path) -> None:
    from limitlesser.engines.llm import ModelMissingError

    class MissingLlm(TreeLlm):
        async def chat_json(self, *a, **kw):
            raise ModelMissingError("m", "ollama")

        async def embed(self, *a, **kw):
            raise ModelMissingError("e", "ollama")

    ctx = make_ctx(data_dir, MissingLlm(graph=GRAPH))
    write_summary(ctx.paths, "final")
    with pytest.raises(BlockedError):
        await tree_stage.run_final(ctx)


async def test_run_preliminary_no_embed_no_split(data_dir: Path) -> None:
    llm = TreeLlm(graph={**GRAPH, "splits": ["ch-1-1"]})
    ctx = make_ctx(data_dir, llm, stage="tree_prelim")
    write_summary(ctx.paths, "preliminary")
    await tree_stage.run_preliminary(ctx)
    out = json.loads(ctx.paths.tree("preliminary", ctx.config.steps.tree.model).read_text())
    assert out["kind"] == "preliminary"
    assert llm.embed_calls == []  # no embeddings live
    assert len(llm.calls) == 1  # no split calls live
    assert not [n for n in out["nodes"] if n["kind"] == "subchapter"]


async def test_run_final_no_summary_no_artifact(data_dir: Path) -> None:
    llm = TreeLlm(graph=GRAPH)
    ctx = make_ctx(data_dir, llm)
    await tree_stage.run_final(ctx)
    assert list((ctx.paths.base / "tree").glob("*.json")) == []


async def test_output_language_reaches_prompts_and_provenance(data_dir: Path) -> None:
    llm = TreeLlm(graph=GRAPH)
    ctx = make_ctx(data_dir, llm)
    ctx.db.output_language = "de"
    write_summary(ctx.paths, "final")
    await tree_stage.run_final(ctx)
    assert "in German" in llm.systems[0]
    assert "spoken in" not in llm.systems[0]
    out = json.loads(ctx.paths.tree("final", ctx.config.steps.tree.model).read_text())
    assert out["provenance"]["params"]["output_language"] == "de"


async def test_no_output_language_keeps_spoken_language_rule(data_dir: Path) -> None:
    llm = TreeLlm(graph=GRAPH)
    ctx = make_ctx(data_dir, llm)
    write_summary(ctx.paths, "final")
    await tree_stage.run_final(ctx)
    assert "spoken in" in llm.systems[0]
