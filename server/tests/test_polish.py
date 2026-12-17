import json
from datetime import datetime
from pathlib import Path

import pytest

from limitlesser.config import PipelineConfig
from limitlesser.db import Database, RecordingRow
from limitlesser.models import LiveSegment, PolishBlock
from limitlesser.paths import RecordingPaths, append_jsonl, read_jsonl, slugify
from limitlesser.queue import BlockedError, JobContext, JobQueue
from limitlesser.stages import polish

REC = "20260808-120000-abc123"


def live_seg(i: int, t0: float, t1: float, text: str, final: bool = True) -> LiveSegment:
    return LiveSegment(
        id=f"ls-{i:04d}",
        t0=t0,
        t1=t1,
        text=text,
        final=final,
        engine="mac_stream:test",
        ts=datetime.now().isoformat(timespec="seconds"),
    )


class FakeLlm:
    def __init__(self, reply: str = "Cleaned text."):
        self.calls: list[dict] = []
        self.reply = reply

    async def chat_json(self, model, system, user, schema, num_ctx, temperature=0.1):
        self.calls.append({"model": model, "system": system, "user": user, "num_ctx": num_ctx})
        if "title" in schema.get("properties", {}):
            return {"title": "Arbeitstitel"}
        return {"text": self.reply}


async def make_ctx(data_dir: Path, llm, segments: list[LiveSegment], cfg=None) -> JobContext:
    db = await Database.open(data_dir / "t.db")
    await db.create_recording(
        RecordingRow(REC, "2026-08-08T12:00:00", "t", "processing", "de", "mac_stream", 100.0, None)
    )
    paths = RecordingPaths(data_dir, REC).ensure()
    for s in segments:
        append_jsonl(paths.live("mac_stream_test"), s.model_dump())
    config = cfg or PipelineConfig()
    queue = JobQueue(db, {}, data_dir, lambda: config)
    return JobContext(
        recording_id=REC,
        stage="polish",
        params={"llm": llm},
        paths=paths,
        db=db,
        config=config,
        queue=queue,
    )


async def test_polish_batches_and_skips_covered(data_dir: Path) -> None:
    segs = [
        live_seg(0, 0, 20, "wir wir hatten ähm hatten viel"),
        live_seg(1, 21, 44, "zu zu besprechen heute"),
        live_seg(2, 50, 70, "and then we we switched to English"),
        live_seg(3, 75, 90, "talking about the the project"),
    ]
    llm = FakeLlm()
    ctx = await make_ctx(data_dir, llm, segs)
    await polish.run(ctx)

    out_path = ctx.paths.polish(slugify(ctx.config.steps.polish.model))
    blocks = [PolishBlock.model_validate(o) for o in read_jsonl(out_path)]
    assert len(blocks) == 2  # 45s batching over 90s span
    assert blocks[0].source_segment_ids == ["ls-0000", "ls-0001"]
    assert blocks[1].source_segment_ids == ["ls-0002", "ls-0003"]
    assert blocks[0].prompt_version == polish.PROMPT_VERSION
    assert len(llm.calls) == 3  # 2 polish batches + 1 working-title generation
    # inputs preserved verbatim in prompt (no invention possible on our side)
    assert "wir wir hatten" in llm.calls[0]["user"]

    # working title stored from the first polished text
    import json as json_mod

    assert (await ctx.db.get_recording(REC)).title == "Arbeitstitel"
    assert json_mod.loads(ctx.paths.meta.read_text())["title_source"] == "prelim"

    # idempotent: second run adds no blocks; the working title refreshes once
    # more while the recording is young (blocks < 2 before the run — here 2,
    # so no further title call)
    await polish.run(ctx)
    assert len(read_jsonl(out_path)) == 2
    assert len(llm.calls) == 3


async def test_polish_ignores_volatile_and_empty(data_dir: Path) -> None:
    segs = [live_seg(0, 0, 5, "final text"), live_seg(1, 5, 8, "volatile tail", final=False)]
    llm = FakeLlm()
    ctx = await make_ctx(data_dir, llm, segs)
    await polish.run(ctx)
    assert "final text" in llm.calls[0]["user"]
    assert "volatile tail" not in llm.calls[0]["user"]


async def test_polish_disabled_skips(data_dir: Path) -> None:
    cfg = PipelineConfig()
    cfg.steps.polish.enabled = False
    llm = FakeLlm()
    ctx = await make_ctx(data_dir, llm, [live_seg(0, 0, 5, "text")], cfg=cfg)
    await polish.run(ctx)
    assert llm.calls == []


async def test_polish_blocked_on_missing_model(data_dir: Path) -> None:
    from limitlesser.engines.llm import ModelMissingError

    class MissingLlm:
        async def chat_json(self, *a, **kw):
            raise ModelMissingError("qwen", "ollama")

    ctx = await make_ctx(data_dir, MissingLlm(), [live_seg(0, 0, 5, "text")])
    with pytest.raises(BlockedError):
        await polish.run(ctx)


@pytest.mark.slow
async def test_polish_live_german_cleanup(data_dir: Path) -> None:
    from limitlesser.engines.llm import LlmClient

    segs = [
        live_seg(0, 0, 10, "wir haben ähm wir haben damals im im Studio gearbeitet gearbeitet"),
        live_seg(1, 10, 20, "und und das war eine eine sehr gute Zeit für für uns alle"),
    ]
    llm = LlmClient(PipelineConfig().llm)
    ctx = await make_ctx(data_dir, llm, segs)
    await polish.run(ctx)
    blocks = [
        PolishBlock.model_validate(o)
        for o in read_jsonl(ctx.paths.polish(slugify(ctx.config.steps.polish.model)))
    ]
    assert len(blocks) == 1
    text = blocks[0].text
    print("\nPOLISHED:", text)
    assert 0 < len(text) < 200
    assert "ähm" not in text.lower()
    assert "gearbeitet gearbeitet" not in text
    # stays German, no translation
    assert any(w in text for w in ("wir", "Wir", "Studio", "Zeit"))
    # timings recorded
    timings = json.loads(ctx.paths.timings.read_text())
    assert "polish" in timings["stages"]


async def test_title_refreshes_once_at_two_minutes_coverage(data_dir: Path) -> None:
    llm = FakeLlm()
    early = [live_seg(0, 0, 20, "erster teil"), live_seg(1, 21, 40, "noch mehr text")]
    ctx = await make_ctx(data_dir, llm, early)
    await polish.run(ctx)
    title_calls = [c for c in llm.calls if c["user"].startswith("Transcript:")]
    assert len(title_calls) == 1  # first working title

    # more audio arrives, but still under the 2-minute mark → no refresh
    from limitlesser.paths import append_jsonl as append

    append(ctx.paths.live("mac_stream_test"), live_seg(2, 45, 90, "mittelteil").model_dump())
    await polish.run(ctx)
    title_calls = [c for c in llm.calls if c["user"].startswith("Transcript:")]
    assert len(title_calls) == 1

    # coverage crosses ~2 minutes → exactly one refresh, from the fuller text
    append(ctx.paths.live("mac_stream_test"), live_seg(3, 95, 130, "später teil").model_dump())
    await polish.run(ctx)
    title_calls = [c for c in llm.calls if c["user"].startswith("Transcript:")]
    assert len(title_calls) == 2
    # the refresh sees more polished blocks than the first generation did
    assert title_calls[-1]["user"].count("Cleaned text.") > title_calls[0]["user"].count(
        "Cleaned text."
    )

    # and never again after that
    append(ctx.paths.live("mac_stream_test"), live_seg(4, 135, 200, "viel später").model_dump())
    await polish.run(ctx)
    title_calls = [c for c in llm.calls if c["user"].startswith("Transcript:")]
    assert len(title_calls) == 2
