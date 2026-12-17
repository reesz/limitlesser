import asyncio
import sqlite3
from pathlib import Path

import aiosqlite
import pytest

from limitlesser.db import Database, RecordingRow, SpeakerCollisionError

DEPS = {"transcode": [], "final_asr": ["transcode"], "polish": []}


@pytest.fixture()
async def db(data_dir: Path):
    d = await Database.open(data_dir / "test.db")
    yield d
    await d.close()


def rec(rec_id: str = "20260808-120000-abc123") -> RecordingRow:
    return RecordingRow(
        id=rec_id,
        created_at="2026-08-08T12:00:00",
        title="Test",
        status="recording",
        language_hint="de",
        live_engine="mac_stream",
        duration_s=None,
        device="test-device",
        output_language="de",
    )


async def test_recording_roundtrip(db: Database) -> None:
    await db.create_recording(rec())
    row = await db.get_recording("20260808-120000-abc123")
    assert row is not None
    assert row.title == "Test"
    assert row.status == "recording"
    assert row.output_language == "de"

    await db.set_recording_fields("20260808-120000-abc123", status="processing", duration_s=12.5)
    row = await db.get_recording("20260808-120000-abc123")
    assert row.status == "processing"
    assert row.duration_s == 12.5

    listed = await db.list_recordings(all_users=True)
    assert [r.id for r in listed] == ["20260808-120000-abc123"]
    assert await db.list_recordings(status="ready", all_users=True) == []


async def test_open_migrates_legacy_recordings_to_nullable_output_language(tmp_path: Path) -> None:
    path = tmp_path / "legacy.db"
    connection = sqlite3.connect(path)
    connection.execute(
        """CREATE TABLE recordings (
            id TEXT PRIMARY KEY,
            created_at TEXT NOT NULL,
            title TEXT NOT NULL DEFAULT '',
            status TEXT NOT NULL,
            language_hint TEXT,
            live_engine TEXT,
            duration_s REAL,
            device TEXT,
            folder_id TEXT,
            user_id INTEGER
        )"""
    )
    connection.execute(
        "INSERT INTO recordings VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        ("legacy", "2026-08-08T12:00:00", "Legacy", "ready", "de", "none", 10, None, None, None),
    )
    connection.commit()
    connection.close()

    db = await Database.open(path)
    row = await db.get_recording("legacy")
    assert row is not None
    assert row.output_language is None

    await db.set_recording_fields("legacy", output_language="en")
    assert (await db.get_recording("legacy")).output_language == "en"


async def test_claim_respects_deps_and_is_exclusive(db: Database) -> None:
    await db.create_recording(rec())
    await db.upsert_job("20260808-120000-abc123", "transcode")
    await db.upsert_job("20260808-120000-abc123", "final_asr")

    job = await db.claim_next_job(DEPS)
    assert job is not None and job.stage == "transcode"
    assert job.state == "running"

    assert await db.claim_next_job(DEPS) is None  # final_asr blocked by dep; transcode running

    await db.finish_job(job.id, "done")
    job2 = await db.claim_next_job(DEPS)
    assert job2 is not None and job2.stage == "final_asr"


async def test_upsert_job_reenqueues(db: Database) -> None:
    await db.create_recording(rec())
    jid = await db.upsert_job("20260808-120000-abc123", "polish", params={"model": "a"})
    job = await db.claim_next_job(DEPS)
    await db.finish_job(job.id, "failed", error="boom")

    jid2 = await db.upsert_job("20260808-120000-abc123", "polish", params={"model": "b"})
    assert jid2 == jid
    job = await db.get_job(jid)
    assert job.state == "pending"
    assert job.params == {"model": "b"}
    assert job.error is None


async def test_blocked_and_unblock(db: Database) -> None:
    await db.create_recording(rec())
    await db.upsert_job("20260808-120000-abc123", "polish")
    job = await db.claim_next_job(DEPS)
    await db.finish_job(job.id, "blocked", blocked_reason="model missing")
    assert (await db.get_job(job.id)).blocked_reason == "model missing"

    await db.unblock_jobs()
    assert (await db.get_job(job.id)).state == "pending"


async def test_reset_running_jobs(db: Database) -> None:
    await db.create_recording(rec())
    await db.upsert_job("20260808-120000-abc123", "transcode")
    await db.claim_next_job(DEPS)
    await db.reset_running_jobs()
    job = (await db.jobs_for_recording("20260808-120000-abc123"))[0]
    assert job.state == "pending"


async def test_engine_stat_ema(db: Database) -> None:
    assert await db.get_engine_stat("final_asr", "parakeet_mlx", "v3") is None
    await db.update_engine_stat("final_asr", "parakeet_mlx", "v3", 0.5)
    assert await db.get_engine_stat("final_asr", "parakeet_mlx", "v3") == pytest.approx(0.5)
    await db.update_engine_stat("final_asr", "parakeet_mlx", "v3", 1.0, alpha=0.3)
    assert await db.get_engine_stat("final_asr", "parakeet_mlx", "v3") == pytest.approx(0.65)


async def test_edits_ordering(db: Database) -> None:
    await db.create_recording(rec())
    await db.add_edit(
        "e1", "20260808-120000-abc123", "2026-08-08T12:01:00", "topic", "tp-1", "title", "A"
    )
    await db.add_edit(
        "e2", "20260808-120000-abc123", "2026-08-08T12:02:00", "topic", "tp-1", "title", "B"
    )
    edits = await db.edits_for_recording("20260808-120000-abc123")
    assert [e.value for e in edits] == ["A", "B"]


async def test_users_create_first_claims_legacy(db):
    # legacy rows: one NULL-owner recording, folder, speaker
    await db.create_recording(
        RecordingRow("r1", "2026-08-09T10:00:00", "t", "done", None, None, None, None)
    )
    await db.create_folder("fo-1", "Work", "folder")
    await db.create_speaker("sp-1", "Alex")

    first = await db.get_or_create_user("hash-a")
    assert first["is_admin"] == 1
    assert (await db.get_recording("r1")).user_id == first["id"]
    assert (await db.get_folder("fo-1"))["user_id"] == first["id"]
    assert (await db.get_speaker("sp-1"))["user_id"] == first["id"]

    second = await db.get_or_create_user("hash-b")
    assert second["is_admin"] == 0
    assert second["id"] != first["id"]
    # idempotent: same hash returns same user
    assert (await db.get_or_create_user("hash-a"))["id"] == first["id"]


async def test_user_fields_and_reassign(db):
    a = await db.get_or_create_user("hash-a")
    b = await db.get_or_create_user("hash-b")
    await db.set_user_fields(a["id"], display_name="Pat", steps_json='{"x": 1}')
    got = await db.get_user(a["id"])
    assert got["display_name"] == "Pat" and got["steps_json"] == '{"x": 1}'

    await db.create_recording(
        RecordingRow(
            "r2", "2026-08-09T10:00:00", "t", "done", None, None, None, None, user_id=a["id"]
        )
    )
    await db.reassign_user_data(a["id"], b["id"])
    assert (await db.get_recording("r2")).user_id == b["id"]


async def test_list_recordings_scoped(db):
    a = await db.get_or_create_user("hash-a")
    b = await db.get_or_create_user("hash-b")
    await db.create_recording(
        RecordingRow(
            "ra", "2026-08-09T10:00:00", "t", "done", None, None, None, None, user_id=a["id"]
        )
    )
    await db.create_recording(
        RecordingRow(
            "rb", "2026-08-09T11:00:00", "t", "done", None, None, None, None, user_id=b["id"]
        )
    )
    assert [r.id for r in await db.list_recordings(user_id=a["id"])] == ["ra"]
    assert [r.id for r in await db.list_recordings(user_id=b["id"])] == ["rb"]
    assert len(await db.list_recordings(all_users=True)) == 2
    assert await db.list_recordings(user_id=None) == []  # no NULL-owner leak


async def test_reassign_unknown_user_raises(db):
    a = await db.get_or_create_user("hash-a")
    with pytest.raises(ValueError):
        await db.reassign_user_data(a["id"], 999999)
    with pytest.raises(ValueError):
        await db.reassign_user_data(999999, a["id"])


async def test_reassign_same_user_is_noop(db):
    a = await db.get_or_create_user("hash-a")
    await db.create_recording(
        RecordingRow(
            "r3", "2026-08-09T10:00:00", "t", "done", None, None, None, None, user_id=a["id"]
        )
    )
    await db.reassign_user_data(a["id"], a["id"])  # no-op, must not raise
    assert (await db.get_recording("r3")).user_id == a["id"]


@pytest.mark.parametrize("concurrent_commit", [False, True])
async def test_reassign_speaker_name_collision_rolls_back(db, monkeypatch, concurrent_commit):
    a = await db.get_or_create_user("hash-a")
    b = await db.get_or_create_user("hash-b")
    await db.create_speaker("sp-a", "Alex", user_id=a["id"])
    await db.create_speaker("sp-b", "alex", user_id=b["id"])  # case-insensitive collision
    await db.create_folder("fo-a", "Work", user_id=a["id"])
    await db.create_recording(
        RecordingRow(
            "r4", "2026-08-09T10:00:00", "t", "done", None, None, None, None, user_id=a["id"]
        )
    )
    if concurrent_commit:
        # A background job can commit the shared connection between awaits.
        execute = db._conn.execute

        async def execute_then_commit(sql, *args, **kwargs):
            cursor = await execute(sql, *args, **kwargs)
            if sql.startswith("UPDATE"):
                await db._conn.commit()
            return cursor

        monkeypatch.setattr(db._conn, "execute", execute_then_commit)

    with pytest.raises(SpeakerCollisionError, match="Alex"):
        await db.reassign_user_data(a["id"], b["id"])
    # A rejected transfer leaves every owner intact.
    assert (await db.get_recording("r4")).user_id == a["id"]
    assert (await db.get_folder("fo-a"))["user_id"] == a["id"]
    assert (await db.get_speaker("sp-a"))["user_id"] == a["id"]
    assert (await db.get_speaker("sp-b"))["user_id"] == b["id"]


async def test_speaker_names_unique_per_user_not_globally(db):
    a = await db.get_or_create_user("hash-a")
    b = await db.get_or_create_user("hash-b")
    await db.create_speaker("sp-a1", "Alex", user_id=a["id"])
    # two different users CAN each have a speaker with the same name
    await db.create_speaker("sp-b1", "Alex", user_id=b["id"])
    assert (await db.get_speaker("sp-a1"))["name"] == "Alex"
    assert (await db.get_speaker("sp-b1"))["name"] == "Alex"
    # the same user cannot: unique index violation (case-insensitive)
    with pytest.raises(aiosqlite.IntegrityError):
        await db.create_speaker("sp-a2", "alex", user_id=a["id"])


async def test_get_admin_user(db):
    assert await db.get_admin_user() is None
    first = await db.get_or_create_user("hash-a")
    assert (await db.get_admin_user())["id"] == first["id"]
    await db.get_or_create_user("hash-b")  # non-admin, doesn't change the answer
    assert (await db.get_admin_user())["id"] == first["id"]


async def test_get_or_create_user_concurrent_same_hash(db):
    # Two coroutines racing to create a user for the same brand-new hash
    # (e.g. several parallel first-launch requests) must not raise a
    # UNIQUE-constraint IntegrityError — the loser should just see the
    # winner's row.
    results = await asyncio.gather(
        db.get_or_create_user("hash-race"), db.get_or_create_user("hash-race")
    )
    assert results[0]["id"] == results[1]["id"]
    assert len(await db.list_users()) == 1


async def test_chapter_embeddings_roundtrip(db: Database) -> None:
    await db.create_recording(rec("r1"))
    await db.replace_chapter_embeddings("r1", "embeddinggemma", {"ch-1-1": [1.0, 0.0]})
    assert await db.chapter_embeddings_for_recording("r1") == {"ch-1-1": [1.0, 0.0]}
    # replace semantics: old chapter ids vanish (regeneration renumbers them)
    await db.replace_chapter_embeddings("r1", "embeddinggemma", {"ch-2-1": [0.0, 1.0]})
    assert await db.chapter_embeddings_for_recording("r1") == {"ch-2-1": [0.0, 1.0]}
    # cascade on recording delete
    await db.delete_recording("r1")
    assert await db.chapter_embeddings_for_recording("r1") == {}


async def test_count_recordings_and_job_state_counts(db: Database) -> None:
    assert await db.count_recordings() == 0
    assert await db.job_state_counts() == {}

    await db.create_recording(rec("20260812-100000-aaaaaa"))
    await db.create_recording(rec("20260812-110000-bbbbbb"))
    assert await db.count_recordings() == 2

    await db.upsert_job("20260812-100000-aaaaaa", "transcode")
    await db.upsert_job("20260812-100000-aaaaaa", "polish")
    claimed = await db.claim_next_job(DEPS)
    assert claimed is not None and claimed.state == "running"
    failed_id = await db.upsert_job("20260812-110000-bbbbbb", "transcode")
    await db.finish_job(failed_id, "failed", error="boom")

    assert await db.job_state_counts() == {"running": 1, "pending": 1, "failed": 1}


async def test_speaker_identity_migration_from_v1_rows(data_dir) -> None:
    """A v1 database: confirmed links become samples, auto links are cleared."""
    import json

    path = data_dir / "legacy.db"
    con = sqlite3.connect(path)
    con.executescript(
        """
        CREATE TABLE recordings(id TEXT PRIMARY KEY, created_at TEXT NOT NULL,
          title TEXT NOT NULL DEFAULT '', status TEXT NOT NULL, language_hint TEXT,
          output_language TEXT, live_engine TEXT, duration_s REAL, device TEXT,
          folder_id TEXT, user_id INTEGER);
        CREATE TABLE speakers(id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at TEXT NOT NULL,
          color TEXT, user_id INTEGER);
        CREATE TABLE recording_speakers(recording_id TEXT NOT NULL, label TEXT NOT NULL,
          speaker_id TEXT, similarity REAL, embedding TEXT, duration_s REAL NOT NULL DEFAULT 0,
          PRIMARY KEY(recording_id, label));
        CREATE TABLE edits(id TEXT PRIMARY KEY, recording_id TEXT NOT NULL, ts TEXT NOT NULL,
          target_type TEXT NOT NULL, target_id TEXT NOT NULL, field TEXT NOT NULL,
          value TEXT NOT NULL);
        INSERT INTO recordings VALUES ('r1','2026-08-08T12:00:00','t','done','de','de','none',
          60,'iPhone',NULL,33);
        INSERT INTO speakers VALUES ('sp-pat','Pat','2026-08-08T12:00:00',NULL,33);
        INSERT INTO speakers VALUES ('sp-alex','Alex','2026-08-08T12:00:00',NULL,33);
        """
    )
    emb = json.dumps([1.0, 0.0, 0.0])
    con.execute(
        "INSERT INTO recording_speakers VALUES ('r1','SPEAKER_01','sp-pat',1.0,?,47.6)", (emb,)
    )
    con.execute(
        "INSERT INTO recording_speakers VALUES ('r1','SPEAKER_02','sp-alex',1.0,?,4.6)", (emb,)
    )
    con.execute(
        "INSERT INTO recording_speakers VALUES ('r1','SPEAKER_03','sp-alex',0.65,?,30.0)", (emb,)
    )
    con.execute(
        "INSERT INTO edits VALUES ('ed-1','r1','2026-08-08T12:00:00','segment','ms-0003',"
        "'speaker','SPEAKER_02')"
    )
    con.commit()
    con.close()

    for _ in range(2):  # idempotent
        db = await Database.open(path)
        try:
            samples = await db.speaker_samples_for_owner(33)
            assert sorted((s["speaker_id"], s["weak"]) for s in samples) == [
                ("sp-alex", 1),
                ("sp-pat", 0),
            ]
            rows = {r["label"]: r for r in await db.recording_speaker_rows("r1")}
            assert rows["SPEAKER_01"]["origin"] == "human"
            assert rows["SPEAKER_01"]["speaker_id"] == "sp-pat"
            assert rows["SPEAKER_03"]["speaker_id"] is None and rows["SPEAKER_03"]["origin"] is None
            assert [e.anchor_t0 for e in await db.edits_for_recording("r1")] == [None]
            assert [e.id for e in await db.edits_missing_anchor()] == ["ed-1"]
        finally:
            await db.close()


async def test_voice_state_samples_rejections_and_cascade(db: Database) -> None:
    await db.create_recording(
        RecordingRow(
            "r1", "2026-08-08T12:00:00", "t", "done", "de", "none", 60.0, "iPhone", user_id=33
        )
    )
    await db.create_speaker("sp-pat", "Pat", 33)
    await db.create_speaker("sp-alex", "Alex", 33)
    await db.upsert_recording_speaker("r1", "SPEAKER_01", embedding=[1.0, 0.0], duration_s=20.0)
    await db.set_voice_state(
        "r1",
        "SPEAKER_01",
        speaker_id=None,
        similarity=0.8,
        agreement=0.5,
        origin=None,
        suggested_speaker_id="sp-pat",
        suggested_similarity=0.8,
    )
    row = (await db.recording_speakers("r1"))[0]
    assert (row["state"], row["suggested_name"], row["suggested_similarity"]) == (
        "suggested",
        "Pat",
        0.8,
    )
    assert await db.get_recording_speaker_view("r1", "SPEAKER_01") == row
    await db.add_speaker_sample(
        "ss-1", "sp-pat", "r1", "SPEAKER_01", [1.0, 0.0], 20.0, weak=False, device="iPhone"
    )
    await db.add_speaker_sample(
        "ss-2", "sp-pat", "r1", "SPEAKER_01", [0.9, 0.1], 21.0, weak=False, device="iPhone"
    )
    assert [s["embedding"] for s in await db.speaker_samples_for_owner(33)] == ["[0.9, 0.1]"]
    assert await db.speaker_samples_for_owner(None) == []
    assert (await db.list_speakers(33))[1]["samples"] == 1  # sorted by name: Alex, Pat
    await db.add_speaker_rejection("r1", "SPEAKER_01", "sp-alex")
    assert await db.rejections_for_recording("r1") == {"SPEAKER_01": {"sp-alex"}}
    assert await db.recordings_with_open_voices(33) == ["r1"]
    await db.merge_speakers("sp-alex", "sp-pat")
    assert await db.rejections_for_recording("r1") == {"SPEAKER_01": {"sp-pat"}}
    await db.update_voice_fingerprint("r1", "SPEAKER_01", embedding=[0.5, 0.5], duration_s=9.0)
    assert (await db.recording_speaker_rows("r1"))[0]["duration_s"] == 9.0
    await db.delete_speaker("sp-pat")
    assert await db.speaker_samples_for_owner(33) == []
    assert (await db.recording_speakers("r1"))[0]["suggested_speaker_id"] is None
    await db.delete_recording_speaker("r1", "SPEAKER_01")
    assert await db.recording_speakers("r1") == []


async def test_edit_anchor_round_trip(db: Database) -> None:
    await db.add_edit(
        "ed-1",
        "r1",
        "2026-08-08T12:00:00",
        "segment",
        "ms-0001",
        "speaker",
        "SPEAKER_02",
        anchor_t0=12.5,
    )
    await db.add_edit("ed-2", "r1", "2026-08-08T12:00:01", "segment", "ms-0002", "text", "x")
    assert [e.anchor_t0 for e in await db.edits_for_recording("r1")] == [12.5, None]
    await db.set_edit_anchor("ed-2", 20.0)
    assert await db.edits_missing_anchor() == []


async def test_noise_hint_needs_stats_and_respects_kept(db: Database) -> None:
    await db.create_recording(
        RecordingRow("r1", "2026-08-08T12:00:00", "t", "done", "de", "none", 60.0, "x", user_id=33)
    )
    await db.upsert_recording_speaker("r1", "SPEAKER_07", embedding=[1.0, 0.0], duration_s=60.0)
    assert (await db.recording_speakers("r1"))[0]["suspect_noise"] is False
    await db.update_voice_stats(
        "r1", "SPEAKER_07", paragraphs=51, words_per_second=1.51, fragment_share=0.69
    )
    assert (await db.recording_speakers("r1"))[0]["suspect_noise"] is True
    await db.set_noise_kept("r1", "SPEAKER_07", True)
    assert (await db.recording_speakers("r1"))[0]["suspect_noise"] is False
    await db.set_noise_kept("r1", "SPEAKER_07", False)
    await db.set_voice_noise("r1", "SPEAKER_07", True)
    row = (await db.recording_speakers("r1"))[0]
    assert row["state"] == "noise" and row["suspect_noise"] is False
    assert await db.recordings_with_open_voices(33) == []


async def test_noise_hint_outranks_a_suggestion(db: Database) -> None:
    await db.create_recording(
        RecordingRow("r1", "2026-08-08T12:00:00", "t", "done", "de", "none", 60.0, "x", user_id=33)
    )
    await db.create_speaker("sp-a", "Alex", 33)
    await db.upsert_recording_speaker("r1", "SPEAKER_07", embedding=[1.0, 0.0], duration_s=60.0)
    await db.update_voice_stats(
        "r1", "SPEAKER_07", paragraphs=51, words_per_second=1.51, fragment_share=0.69
    )
    await db.set_voice_state(
        "r1",
        "SPEAKER_07",
        speaker_id=None,
        similarity=None,
        agreement=0.2,
        origin=None,
        suggested_speaker_id="sp-a",
        suggested_similarity=0.8,
    )
    row = (await db.recording_speakers("r1"))[0]
    assert row["state"] == "suggested" and row["suspect_noise"] is True
    await db.set_voice_empty("r1", "SPEAKER_07", True)
    row = (await db.recording_speakers("r1"))[0]
    assert row["state"] == "empty" and row["suggested_speaker_id"] is None
    assert row["suspect_noise"] is False
