import json
from pathlib import Path

import pytest

from limitlesser.config import PipelineConfig
from limitlesser.db import Database, RecordingRow
from limitlesser.models import (
    MergedSegment,
    MergedTranscript,
    PolishBlock,
    Provenance,
    Summary,
)
from limitlesser.paths import RecordingPaths, append_jsonl, atomic_write_json, slugify
from limitlesser.queue import JobContext, JobQueue
from limitlesser.stages import summarize

REC = "20260808-120000-abc123"


class FakeLlm:
    def __init__(self, topics):
        self.topics = topics
        self.calls = []
        self.system_calls: list[str] = []

    async def chat_json(self, model, system, user, schema, num_ctx, temperature=0.1):
        self.calls.append(user)
        self.system_calls.append(system)
        if "highlights" in schema.get("properties", {}):
            return {"summary": "Overview", "highlights": ["Highlight"]}
        if "title" in schema.get("properties", {}):
            return {"title": "Testtitel"}
        return {"topics": self.topics}

    async def embed(self, model, text):
        return [1.0, 0.0]


async def make_ctx(data_dir: Path, llm, output_language: str | None = None) -> JobContext:
    db = await Database.open(data_dir / "t.db")
    await db.create_recording(
        RecordingRow(
            REC,
            "2026-08-08T12:00:00",
            "t",
            "processing",
            "de",
            "mac_stream",
            100.0,
            None,
            output_language=output_language,
        )
    )
    paths = RecordingPaths(data_dir, REC).ensure()
    config = PipelineConfig()
    queue = JobQueue(db, {}, data_dir, lambda: config)
    return JobContext(
        recording_id=REC,
        stage="summarize_prelim",
        params={"llm": llm},
        paths=paths,
        db=db,
        config=config,
        queue=queue,
    )


def write_polish_blocks(ctx: JobContext) -> None:
    slug = slugify(ctx.config.steps.polish.model)
    for i, (t0, t1, text) in enumerate(
        [(0, 40, "Wir reden über Musik."), (40, 90, "Now English.")]
    ):
        append_jsonl(
            ctx.paths.polish(slug),
            PolishBlock(
                id=f"pb-{i:04d}",
                t0=t0,
                t1=t1,
                text=text,
                source_segment_ids=[f"ls-{i:04d}"],
                model="m",
                prompt_version=1,
            ).model_dump(),
        )


async def test_preliminary_summary_structure(data_dir: Path) -> None:
    llm = FakeLlm(
        [
            {
                "title": "Musik",
                "one_liner": "Gespräch über Musik",
                "chapters": [
                    {"title": "Anfang", "summary": "Es geht los.", "unit_ids": ["pb-0000"]},
                    {
                        "title": "English part",
                        "summary": "Switch.",
                        "unit_ids": ["pb-0001", "bogus-id"],
                    },
                ],
            },
            {
                "title": "Empty",
                "one_liner": "-",
                "chapters": [{"title": "x", "summary": "y", "unit_ids": ["nope"]}],
            },
        ]
    )
    ctx = await make_ctx(data_dir, llm)
    write_polish_blocks(ctx)
    await summarize.run_preliminary(ctx)

    out = ctx.paths.summary("preliminary", slugify(ctx.config.steps.summarize.model))
    summary = Summary.model_validate(json.loads(out.read_text()))
    assert summary.kind == "preliminary"
    assert len(summary.topics) == 1  # topic with only invalid unit ids dropped
    topic = summary.topics[0]
    assert topic.id == "tp-1"
    assert topic.t0 == 0 and topic.t1 == 90
    assert topic.chapters[1].block_ids == ["pb-0001"]  # bogus id filtered
    assert topic.chapters[0].t1 == 40
    assert "[pb-0000]" in llm.calls[0]


async def test_preliminary_falls_back_to_live_segments_without_polish(data_dir: Path) -> None:
    from limitlesser.models import LiveSegment

    llm = FakeLlm(
        [
            {
                "title": "T",
                "one_liner": "o",
                "chapters": [{"title": "c", "summary": "s", "unit_ids": ["ls-0000"]}],
            }
        ]
    )
    ctx = await make_ctx(data_dir, llm)
    append_jsonl(
        ctx.paths.live("mac_batch"),
        LiveSegment(
            id="ls-0000",
            t0=0,
            t1=12,
            text="Direkter Batch-Text.",
            final=True,
            engine="mac_batch:parakeet",
            ts="2026-08-08T12:00:00",
        ).model_dump(),
    )
    await summarize.run_preliminary(ctx)
    out = ctx.paths.summary("preliminary", slugify(ctx.config.steps.summarize.model))
    summary = Summary.model_validate(json.loads(out.read_text()))
    assert summary.topics[0].chapters[0].block_ids == ["ls-0000"]


async def test_final_summary_uses_merged_with_speakers(data_dir: Path) -> None:
    llm = FakeLlm(
        [
            {
                "title": "Talk",
                "one_liner": "line",
                "chapters": [{"title": "c", "summary": "s", "unit_ids": ["ms-0000"]}],
            }
        ]
    )
    ctx = await make_ctx(data_dir, llm)
    atomic_write_json(
        ctx.paths.merged,
        MergedTranscript(
            segments=[
                MergedSegment(
                    id="ms-0000", t0=0, t1=30, speaker="SPEAKER_00", text="Hallo zusammen."
                )
            ],
            provenance=Provenance(engine="builtin"),
        ).model_dump(),
    )
    await summarize.run_final(ctx)
    out = ctx.paths.summary("final", slugify(ctx.config.steps.summarize.model))
    summary = Summary.model_validate(json.loads(out.read_text()))
    assert summary.kind == "final"
    assert "SPEAKER_00: Hallo zusammen." in llm.calls[0]


async def test_no_units_no_output(data_dir: Path) -> None:
    llm = FakeLlm([])
    ctx = await make_ctx(data_dir, llm)
    await summarize.run_preliminary(ctx)
    assert not ctx.paths.summary("preliminary", slugify(ctx.config.steps.summarize.model)).exists()


@pytest.mark.slow
async def test_live_summary_mixed_language(data_dir: Path) -> None:
    from limitlesser.engines.llm import LlmClient

    llm = LlmClient(PipelineConfig().llm)
    ctx = await make_ctx(data_dir, llm)
    slug = slugify(ctx.config.steps.polish.model)
    blocks = [
        (0, 40, "Wir haben früher zusammen in einem Tonstudio in Berlin gearbeitet."),
        (40, 80, "Die Miete war teuer, aber die Atmosphäre war einmalig."),
        (80, 120, "Then we started a podcast together about music production."),
        (120, 160, "Recording remotely changed everything about our workflow."),
    ]
    for i, (t0, t1, text) in enumerate(blocks):
        append_jsonl(
            ctx.paths.polish(slug),
            PolishBlock(
                id=f"pb-{i:04d}",
                t0=t0,
                t1=t1,
                text=text,
                source_segment_ids=[f"ls-{i:04d}"],
                model="m",
                prompt_version=1,
            ).model_dump(),
        )
    await summarize.run_preliminary(ctx)
    out = ctx.paths.summary("preliminary", slugify(ctx.config.steps.summarize.model))
    summary = Summary.model_validate(json.loads(out.read_text()))
    assert len(summary.topics) >= 1
    for t in summary.topics:
        assert t.title and t.one_liner
        for c in t.chapters:
            assert c.block_ids
    print("\nTOPICS:", [(t.title, t.one_liner) for t in summary.topics])


async def test_windowed_summarization_and_merge(data_dir: Path) -> None:
    from limitlesser.stages.summarize import _merge_adjacent_same_title, _split_windows

    # 40 minutes of blocks → multiple windows at 900 s
    units = [(f"pb-{i:04d}", i * 60.0, i * 60.0 + 55.0, f"text {i}") for i in range(40)]
    windows = _split_windows(units)
    assert len(windows) >= 2
    assert sum(len(w) for w in windows) == 40

    class WindowLlm(FakeLlm):
        def __init__(self):
            super().__init__([])
            self.calls = []

        async def chat_json(self, model, system, user, schema, num_ctx, temperature=0.1):
            import re

            self.calls.append(user)
            ids = re.findall(r"\[([a-z]+-[0-9-]+)\]", user)
            return {
                "topics": [
                    {
                        "title": f"Thema {len(self.calls)}",
                        "one_liner": "x",
                        "chapters": [{"title": "c", "summary": "s", "unit_ids": ids}],
                    }
                ]
            }

    llm = WindowLlm()
    ctx = await make_ctx(data_dir, llm)
    summary = await summarize.build_summary(llm, "m", 4096, 0.1, units, "final")
    assert len(llm.calls) == len(windows)  # one LLM call per window
    assert len(summary.topics) == len(windows)
    assert [t.id for t in summary.topics] == [f"tp-{i + 1}" for i in range(len(summary.topics))]
    _ = ctx

    # adjacent same-title topics merge into one
    from limitlesser.models import Topic

    topics = [
        Topic(id="tp-1", title="Freude am Sport", one_liner="a", t0=0, t1=10, chapters=[]),
        Topic(id="tp-2", title="freude am sport", one_liner="b", t0=10, t1=20, chapters=[]),
        Topic(id="tp-3", title="Anderes", one_liner="c", t0=20, t1=30, chapters=[]),
    ]
    merged = _merge_adjacent_same_title(topics)
    assert [t.title for t in merged] == ["Freude am Sport", "Anderes"]
    assert merged[0].t1 == 20


async def test_degenerate_window_retries_hotter_then_skips(data_dir: Path) -> None:
    from limitlesser.engines.llm import LlmOutputError

    class FlakyLlm:
        def __init__(self, fail_times: int):
            self.temps: list[float] = []
            self.fail_times = fail_times

        async def chat_json(self, model, system, user, schema, num_ctx, temperature=0.1):
            self.temps.append(temperature)
            if len(self.temps) <= self.fail_times:
                raise LlmOutputError("truncated")
            import re

            ids = re.findall(r"\[([a-z]+-[0-9-]+)\]", user)
            return {
                "topics": [
                    {
                        "title": "T",
                        "one_liner": "o",
                        "chapters": [{"title": "c", "summary": "s", "unit_ids": ids}],
                    }
                ]
            }

    units = [("pb-0000", 0.0, 30.0, "text")]

    # fails once at base temp, succeeds on first hot retry
    llm = FlakyLlm(fail_times=1)
    summary = await summarize.build_summary(llm, "m", 4096, 0.1, units, "final")
    assert llm.temps == [0.1, 0.5]
    assert len(summary.topics) == 1
    assert summary.provenance.params == {}

    # fails at every temperature → window skipped, stage still succeeds
    llm = FlakyLlm(fail_times=99)
    summary = await summarize.build_summary(llm, "m", 4096, 0.1, units, "final")
    assert llm.temps == [0.1, 0.5, 0.8]
    assert summary.topics == []
    assert summary.provenance.params == {"skipped_windows": 1}


def test_span_guidance_scales_with_duration_and_granularity() -> None:
    from limitlesser.stages.summarize import _span_guidance

    short = _span_guidance(90.0, "medium")
    assert "22 seconds" in short or "23 seconds" in short  # 90/4 ≈ 22.5 s chapters
    assert "about 4 chapters" in short

    long_fine = _span_guidance(3600.0, "fine")
    assert "45 seconds" in long_fine
    long_coarse = _span_guidance(3600.0, "coarse")
    assert "450 seconds" in long_coarse


async def test_text_overrides_reach_summary_input(data_dir: Path) -> None:
    from limitlesser.models import MergedSegment, MergedTranscript, Provenance

    class CapturingLlm(FakeLlm):
        def __init__(self):
            super().__init__(
                [
                    {
                        "title": "T",
                        "one_liner": "o",
                        "chapters": [{"title": "c", "summary": "s", "unit_ids": ["ms-0000"]}],
                    },
                ]
            )

    llm = CapturingLlm()
    ctx = await make_ctx(data_dir, llm)
    atomic_write_json(
        ctx.paths.merged,
        MergedTranscript(
            segments=[
                MergedSegment(
                    id="ms-0000", t0=0, t1=30, speaker="SPEAKER_00", text="falsch erkannt"
                )
            ],
            provenance=Provenance(engine="builtin"),
        ).model_dump(),
    )
    await ctx.db.add_edit(
        "e1", ctx.recording_id, "2026-08-08T13:00:00", "segment", "ms-0000", "text", "korrigiert"
    )
    await summarize.run_final(ctx)
    assert any("korrigiert" in call for call in llm.calls)
    assert all("falsch erkannt" not in call for call in llm.calls)


async def test_final_summary_generates_title(data_dir: Path) -> None:
    import json as json_mod

    from limitlesser.models import MergedSegment, MergedTranscript, Provenance

    llm = FakeLlm(
        [
            {
                "title": "Thema",
                "one_liner": "o",
                "chapters": [{"title": "c", "summary": "s", "unit_ids": ["ms-0000"]}],
            },
        ]
    )
    ctx = await make_ctx(data_dir, llm)
    atomic_write_json(
        ctx.paths.merged,
        MergedTranscript(
            segments=[MergedSegment(id="ms-0000", t0=0, t1=30, speaker="SPEAKER_00", text="hallo")],
            provenance=Provenance(engine="builtin"),
        ).model_dump(),
    )
    await summarize.run_final(ctx)
    rec = await ctx.db.get_recording(ctx.recording_id)
    assert rec.title == "Testtitel"
    meta = json_mod.loads(ctx.paths.meta.read_text())
    assert meta["title_source"] == "final"

    # user titles are never overwritten
    from limitlesser.stages import title as title_stage

    title_stage.set_title(ctx, "Mein eigener Titel", "user")
    await ctx.db.set_recording_fields(ctx.recording_id, title="Mein eigener Titel")
    await summarize.run_final(ctx)
    assert (await ctx.db.get_recording(ctx.recording_id)).title == "Mein eigener Titel"


@pytest.mark.parametrize(
    ("output_language", "language_name"),
    [("en", "English"), ("de", "German")],
)
async def test_preliminary_summary_uses_selected_output_language(
    data_dir: Path, output_language: str, language_name: str
) -> None:
    llm = FakeLlm(
        [
            {
                "title": "Topic",
                "one_liner": "One line",
                "chapters": [{"title": "Chapter", "summary": "Summary", "unit_ids": ["pb-0000"]}],
            }
        ]
    )
    ctx = await make_ctx(data_dir, llm, output_language=output_language)
    write_polish_blocks(ctx)

    await summarize.run_preliminary(ctx)

    assert f"write every generated text field in {language_name}" in llm.system_calls[0]
    path = ctx.paths.summary("preliminary", slugify(ctx.config.steps.summarize.model))
    summary = Summary.model_validate(json.loads(path.read_text()))
    assert summary.provenance.params["output_language"] == output_language


async def test_final_summary_overview_and_automatic_title_use_output_language(
    data_dir: Path,
) -> None:
    from limitlesser.stages import overview

    llm = FakeLlm(
        [
            {
                "title": "Thema",
                "one_liner": "Kurzfassung",
                "chapters": [
                    {"title": "Kapitel", "summary": "Zusammenfassung", "unit_ids": ["ms-0000"]}
                ],
            }
        ]
    )
    ctx = await make_ctx(data_dir, llm, output_language="de")
    atomic_write_json(
        ctx.paths.merged,
        MergedTranscript(
            segments=[
                MergedSegment(id="ms-0000", t0=0, t1=30, speaker="SPEAKER_00", text="Hello world")
            ],
            provenance=Provenance(engine="builtin"),
        ).model_dump(),
    )

    await summarize.run_final(ctx)
    await overview.run(ctx)

    assert len(llm.system_calls) == 3
    assert all(
        "write every generated text field in German" in system for system in llm.system_calls
    )
    final_path = ctx.paths.summary("final", slugify(ctx.config.steps.summarize.model))
    final_summary = Summary.model_validate(json.loads(final_path.read_text()))
    assert final_summary.provenance.params["output_language"] == "de"
    overview_path = ctx.paths.summary("overview", slugify(ctx.config.steps.overview.model))
    overview_data = json.loads(overview_path.read_text())
    assert overview_data["provenance"]["params"]["output_language"] == "de"


async def test_null_output_language_retains_legacy_automatic_language_rules(
    data_dir: Path,
) -> None:
    from limitlesser.stages import overview

    llm = FakeLlm(
        [
            {
                "title": "Topic",
                "one_liner": "Line",
                "chapters": [{"title": "Chapter", "summary": "Summary", "unit_ids": ["ms-0000"]}],
            }
        ]
    )
    ctx = await make_ctx(data_dir, llm)
    atomic_write_json(
        ctx.paths.merged,
        MergedTranscript(
            segments=[
                MergedSegment(id="ms-0000", t0=0, t1=30, speaker="SPEAKER_00", text="Hallo world")
            ],
            provenance=Provenance(engine="builtin"),
        ).model_dump(),
    )

    await summarize.run_final(ctx)
    await overview.run(ctx)

    assert "corresponding section" in llm.system_calls[0]
    assert "dominant language" in llm.system_calls[1]
    assert "dominant language" in llm.system_calls[2]
