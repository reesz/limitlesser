import json
from pathlib import Path

from limitlesser.config import PipelineConfig
from limitlesser.db import Database, RecordingRow
from limitlesser.models import (
    Diarization,
    DiarSegment,
    FinalSegment,
    FinalTranscript,
    Provenance,
    Word,
)
from limitlesser.paths import RecordingPaths, atomic_write_json
from limitlesser.queue import JobContext, JobQueue
from limitlesser.stages.final_asr import artifact_slug
from limitlesser.stages.merge import merge_words_speakers, run


def make_final(words: list[tuple[str, float, float]]) -> FinalTranscript:
    return FinalTranscript(
        segments=[
            FinalSegment(
                id="fs-0000",
                t0=words[0][1],
                t1=words[-1][2],
                text=" ".join(w for w, _, _ in words),
                words=[Word(w=w, t0=a, t1=b) for w, a, b in words],
            )
        ],
        provenance=Provenance(engine="parakeet_mlx", model="v3"),
    )


def test_two_speakers_alternating() -> None:
    final = make_final(
        [("hallo", 0.0, 0.5), ("welt", 0.6, 1.0), ("hi", 5.0, 5.4), ("there", 5.5, 6.0)]
    )
    diar = Diarization(
        segments=[
            DiarSegment(t0=0.0, t1=4.0, speaker="SPEAKER_00"),
            DiarSegment(t0=4.0, t1=10.0, speaker="SPEAKER_01"),
        ],
        num_speakers=2,
        provenance=Provenance(engine="senko"),
    )
    merged = merge_words_speakers(final, diar)
    assert [s.speaker for s in merged.segments] == ["SPEAKER_00", "SPEAKER_01"]
    assert merged.segments[0].text == "hallo welt"
    assert merged.segments[1].text == "hi there"
    assert merged.segments[0].id == "ms-0000"


def test_gap_split_same_speaker() -> None:
    final = make_final([("eins", 0.0, 0.5), ("zwei", 5.0, 5.5)])
    diar = Diarization(
        segments=[DiarSegment(t0=0.0, t1=10.0, speaker="SPEAKER_00")],
        num_speakers=1,
        provenance=Provenance(engine="senko"),
    )
    merged = merge_words_speakers(final, diar)
    assert len(merged.segments) == 2  # >2 s gap splits even without speaker change


def test_word_outside_all_segments_gets_nearest() -> None:
    final = make_final([("späterwort", 12.0, 12.5)])
    diar = Diarization(
        segments=[DiarSegment(t0=0.0, t1=4.0, speaker="SPEAKER_07")],
        num_speakers=1,
        provenance=Provenance(engine="senko"),
    )
    merged = merge_words_speakers(final, diar)
    assert merged.segments[0].speaker == "SPEAKER_07"


def test_no_diarization_defaults_speaker() -> None:
    final = make_final([("solo", 0.0, 0.4)])
    diar = Diarization(segments=[], num_speakers=0, provenance=Provenance(engine="senko"))
    merged = merge_words_speakers(final, diar)
    assert merged.segments[0].speaker == "SPEAKER_00"


def test_segment_without_words_uses_text_span() -> None:
    final = FinalTranscript(
        segments=[FinalSegment(id="fs-0000", t0=0.0, t1=2.0, text="ganzer satz", words=[])],
        provenance=Provenance(engine="mlx_whisper", model="turbo"),
    )
    diar = Diarization(
        segments=[DiarSegment(t0=0.0, t1=3.0, speaker="SPEAKER_01")],
        num_speakers=1,
        provenance=Provenance(engine="senko"),
    )
    merged = merge_words_speakers(final, diar)
    assert merged.segments[0].text == "ganzer satz"
    assert merged.segments[0].speaker == "SPEAKER_01"


async def test_merge_stage_collapses_labels_linked_to_same_registered_speaker(
    data_dir: Path,
) -> None:
    db = await Database.open(data_dir / "db.sqlite")
    try:
        rec_id = "rec-linked-labels"
        await db.create_recording(
            RecordingRow(
                rec_id,
                "2026-08-11T12:00:00",
                "Test",
                "processing",
                "de",
                "none",
                None,
                None,
            )
        )
        await db.create_speaker("sp-pat", "Pat")
        await db.upsert_recording_speaker(
            rec_id,
            "SPEAKER_02",
            embedding=[1.0, 0.0],
            duration_s=1.0,
            speaker_id="sp-pat",
        )
        await db.upsert_recording_speaker(
            rec_id,
            "SPEAKER_01",
            embedding=[0.99, 0.01],
            duration_s=1.0,
            speaker_id="sp-pat",
        )
        await db.upsert_recording_speaker(
            rec_id,
            "SPEAKER_03",
            embedding=[0.0, 1.0],
            duration_s=1.0,
        )

        config = PipelineConfig()
        paths = RecordingPaths(data_dir, rec_id).ensure()
        final = make_final([("eins", 0.1, 0.4), ("zwei", 1.1, 1.4), ("drei", 2.1, 2.4)])
        diar = Diarization(
            segments=[
                DiarSegment(t0=0.0, t1=1.0, speaker="SPEAKER_02"),
                DiarSegment(t0=1.0, t1=2.0, speaker="SPEAKER_01"),
                DiarSegment(t0=2.0, t1=3.0, speaker="SPEAKER_03"),
            ],
            num_speakers=3,
            provenance=Provenance(engine="senko"),
        )
        atomic_write_json(
            paths.final(artifact_slug(config.steps.final_asr.engine, config.steps.final_asr.model)),
            final.model_dump(),
        )
        atomic_write_json(paths.diarization(config.steps.diarization.engine), diar.model_dump())

        queue = JobQueue(db, {}, data_dir, lambda: config)
        await run(
            JobContext(
                recording_id=rec_id,
                stage="merge",
                params={},
                paths=paths,
                db=db,
                config=config,
                queue=queue,
            )
        )

        merged = json.loads(paths.merged.read_text())
        assert [(segment["speaker"], segment["text"]) for segment in merged["segments"]] == [
            ("SPEAKER_01", "eins zwei"),
            ("SPEAKER_03", "drei"),
        ]
    finally:
        await db.close()


async def test_merge_stage_stores_speech_density_per_voice(data_dir: Path) -> None:
    """The fake transcript has one two-word paragraph per voice: fragments by
    the rule's count, but too few paragraphs to be suspected as noise."""
    from fakes import FakeAsr, FakeDiarEngine
    from limitlesser.config import PipelineConfig
    from limitlesser.paths import RecordingPaths, atomic_write_json
    from limitlesser.queue import JobContext
    from limitlesser.stages import merge as merge_stage

    db = await Database.open(data_dir / "db.sqlite")
    try:
        rec_id = "rec-stats"
        await db.create_recording(
            RecordingRow(
                rec_id, "2026-08-11T12:00:00", "Test", "processing", "de", "none", 2.5, None
            )
        )
        paths = RecordingPaths(data_dir, rec_id).ensure()
        final = FakeAsr().transcribe_file(paths.audio_wav16k, "m")
        atomic_write_json(paths.final("parakeet-mlx-m"), final.model_dump())
        diar = FakeDiarEngine().diarize(paths.audio_wav16k).diarization
        atomic_write_json(paths.diarization("senko"), diar.model_dump())
        for label in ("SPEAKER_00", "SPEAKER_01"):
            await db.upsert_recording_speaker(rec_id, label, embedding=[1.0, 0.0], duration_s=1.0)
        ctx = JobContext(rec_id, "merge", {}, paths, db, PipelineConfig(), None)
        await merge_stage.run(ctx)
        rows = {r["label"]: r for r in await db.recording_speakers(rec_id)}
        assert rows["SPEAKER_00"]["paragraphs"] == 1
        assert rows["SPEAKER_00"]["fragment_share"] == 1.0
        assert rows["SPEAKER_00"]["words_per_second"] > 0
        assert rows["SPEAKER_00"]["suspect_noise"] is False
    finally:
        await db.close()
