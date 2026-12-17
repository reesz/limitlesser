"""SQLite persistence: recordings, jobs, edits, engine RTF stats."""

import asyncio
import json
import logging
import uuid
from contextlib import nullcontext
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path

import aiosqlite

log = logging.getLogger(__name__)


class SpeakerCollisionError(Exception):
    """Raised by reassign_user_data when both users already have a speaker
    with the same name — the caller must resolve the naming clash first."""

    def __init__(self, name: str):
        self.name = name
        super().__init__(f"both users have a speaker named {name!r} — rename one first")


DDL = """
CREATE TABLE IF NOT EXISTS live_activities (
    activity_id TEXT NOT NULL,
    recording_id TEXT NOT NULL,
    token TEXT NOT NULL,
    environment TEXT NOT NULL,
    expires_at REAL NOT NULL,
    fingerprint TEXT NOT NULL DEFAULT '',
    last_timestamp INTEGER NOT NULL DEFAULT 0,
    retry_at REAL NOT NULL DEFAULT 0,
    attempts INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (activity_id, recording_id)
);
CREATE TABLE IF NOT EXISTS recordings (
    id TEXT PRIMARY KEY,
    created_at TEXT NOT NULL,
    title TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL,
    language_hint TEXT,
    output_language TEXT,
    live_engine TEXT,
    duration_s REAL,
    device TEXT,
    folder_id TEXT
);
CREATE TABLE IF NOT EXISTS folders (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    created_at TEXT NOT NULL,
    icon TEXT NOT NULL DEFAULT 'folder'
);
CREATE TABLE IF NOT EXISTS jobs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    recording_id TEXT NOT NULL,
    stage TEXT NOT NULL,
    state TEXT NOT NULL DEFAULT 'pending',
    attempts INTEGER NOT NULL DEFAULT 0,
    params TEXT,
    blocked_reason TEXT,
    error TEXT,
    created_at TEXT NOT NULL,
    started_at TEXT,
    finished_at TEXT,
    UNIQUE(recording_id, stage)
);
CREATE TABLE IF NOT EXISTS edits (
    id TEXT PRIMARY KEY,
    recording_id TEXT NOT NULL,
    ts TEXT NOT NULL,
    target_type TEXT NOT NULL,
    target_id TEXT NOT NULL,
    field TEXT NOT NULL,
    value TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS engine_stats (
    stage TEXT NOT NULL,
    engine TEXT NOT NULL,
    model TEXT NOT NULL,
    ema_rtf REAL NOT NULL,
    samples INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(stage, engine, model)
);
CREATE TABLE IF NOT EXISTS speakers (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    created_at TEXT NOT NULL,
    color TEXT
);
CREATE TABLE IF NOT EXISTS recording_speakers (
    recording_id TEXT NOT NULL,
    label TEXT NOT NULL,
    speaker_id TEXT,
    similarity REAL,
    embedding TEXT,
    duration_s REAL NOT NULL DEFAULT 0,
    PRIMARY KEY(recording_id, label)
);
CREATE TABLE IF NOT EXISTS speaker_samples (
    id TEXT PRIMARY KEY,
    speaker_id TEXT NOT NULL,
    recording_id TEXT NOT NULL,
    label TEXT NOT NULL,
    embedding TEXT NOT NULL,
    duration_s REAL NOT NULL,
    weak INTEGER NOT NULL DEFAULT 0,
    device TEXT,
    created_at TEXT NOT NULL,
    UNIQUE(recording_id, label)
);
CREATE TABLE IF NOT EXISTS speaker_rejections (
    recording_id TEXT NOT NULL,
    label TEXT NOT NULL,
    speaker_id TEXT NOT NULL,
    created_at TEXT NOT NULL,
    PRIMARY KEY(recording_id, label, speaker_id)
);
CREATE TABLE IF NOT EXISTS recording_embeddings (
    recording_id TEXT PRIMARY KEY,
    model TEXT NOT NULL,
    vector TEXT NOT NULL,
    updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS chapter_embeddings (
    recording_id TEXT NOT NULL,
    chapter_id TEXT NOT NULL,
    model TEXT NOT NULL,
    vector TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    PRIMARY KEY(recording_id, chapter_id)
);
CREATE TABLE IF NOT EXISTS users (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    key_hash TEXT NOT NULL UNIQUE,
    display_name TEXT NOT NULL DEFAULT '',
    is_admin INTEGER NOT NULL DEFAULT 0,
    steps_json TEXT,
    created_at TEXT NOT NULL,
    last_seen_at TEXT
);
"""

RECORDING_FIELDS = (
    "title",
    "status",
    "language_hint",
    "output_language",
    "live_engine",
    "duration_s",
    "device",
    "folder_id",
)

USER_FIELDS = ("display_name", "steps_json")


@dataclass
class RecordingRow:
    id: str
    created_at: str
    title: str
    status: str
    language_hint: str | None
    live_engine: str | None
    duration_s: float | None
    device: str | None
    folder_id: str | None = None
    user_id: int | None = None
    output_language: str | None = None


@dataclass
class JobRow:
    id: int
    recording_id: str
    stage: str
    state: str
    attempts: int
    params: dict
    blocked_reason: str | None
    error: str | None
    created_at: str
    started_at: str | None
    finished_at: str | None


@dataclass
class EditRow:
    id: str
    recording_id: str
    ts: str
    target_type: str
    target_id: str
    field: str
    value: str
    anchor_t0: float | None = None


def _now() -> str:
    return datetime.now().isoformat(timespec="seconds")


V1_MIN_VOICE_SECONDS = 12.0  # DiarizationStep.min_voice_seconds default at migration time


async def _migrate_speaker_identity_v1(conn) -> None:
    """v1 → v2 registry: human-confirmed links (similarity 1.0) become
    samples; automatic links are dropped (they drifted; v2 re-evaluates them
    from stored windows once the recording is re-diarized or relabelled)."""
    cur = await conn.execute(
        "SELECT rs.recording_id, rs.label, rs.speaker_id, rs.embedding, rs.duration_s, r.device"
        " FROM recording_speakers rs LEFT JOIN recordings r ON r.id = rs.recording_id"
        " WHERE rs.speaker_id IS NOT NULL AND rs.similarity = 1.0"
    )
    now = _now()
    for row in await cur.fetchall():
        await conn.execute(
            "UPDATE recording_speakers SET origin='human' WHERE recording_id=? AND label=?",
            (row["recording_id"], row["label"]),
        )
        if row["embedding"] is None:
            continue
        duration = row["duration_s"] or 0.0
        await conn.execute(
            "INSERT OR IGNORE INTO speaker_samples"
            " (id, speaker_id, recording_id, label, embedding, duration_s, weak, device,"
            " created_at) VALUES (?,?,?,?,?,?,?,?,?)",
            (
                f"ss-{uuid.uuid4().hex[:8]}",
                row["speaker_id"],
                row["recording_id"],
                row["label"],
                row["embedding"],
                duration,
                int(duration < V1_MIN_VOICE_SECONDS),
                row["device"],
                now,
            ),
        )
    await conn.execute(
        "UPDATE recording_speakers SET speaker_id=NULL, similarity=NULL, origin=NULL"
        " WHERE speaker_id IS NOT NULL AND (similarity IS NULL OR similarity < 1.0)"
    )


def _rec(row: aiosqlite.Row) -> RecordingRow:
    return RecordingRow(**dict(row))


def _job(row: aiosqlite.Row) -> JobRow:
    d = dict(row)
    d["params"] = json.loads(d["params"]) if d["params"] else {}
    return JobRow(**d)


class Database:
    def __init__(self, conn: aiosqlite.Connection):
        self._conn = conn
        # get_or_create_user does check-then-insert; aiosqlite serializes the
        # underlying SQL onto one worker thread but does NOT serialize our
        # Python-level await points, and INSERT/commit are separate awaits,
        # so two coroutines can interleave a read-then-write on this single
        # shared connection/transaction. A lock makes the whole sequence
        # atomic without touching transaction state (rollback() would be
        # unsafe here — it operates on the connection's one shared
        # transaction and would also discard a concurrent writer's
        # not-yet-committed row).
        self._user_lock = asyncio.Lock()

    @classmethod
    async def open(cls, path: Path | str) -> "Database":
        conn = await aiosqlite.connect(path)
        conn.row_factory = aiosqlite.Row
        await conn.execute("PRAGMA journal_mode=WAL")
        await conn.execute("PRAGMA foreign_keys=ON")
        await conn.executescript(DDL)
        cur = await conn.execute("PRAGMA table_info(speakers)")
        if "color" not in [r["name"] for r in await cur.fetchall()]:
            await conn.execute("ALTER TABLE speakers ADD COLUMN color TEXT")
        cur = await conn.execute("PRAGMA table_info(recordings)")
        recording_columns = {r["name"] for r in await cur.fetchall()}
        if "folder_id" not in recording_columns:
            await conn.execute("ALTER TABLE recordings ADD COLUMN folder_id TEXT")
        if "output_language" not in recording_columns:
            await conn.execute("ALTER TABLE recordings ADD COLUMN output_language TEXT")
        cur = await conn.execute("PRAGMA table_info(folders)")
        if "icon" not in [r["name"] for r in await cur.fetchall()]:
            await conn.execute("ALTER TABLE folders ADD COLUMN icon TEXT NOT NULL DEFAULT 'folder'")
        for table in ("recordings", "folders", "speakers"):
            cur = await conn.execute(f"PRAGMA table_info({table})")
            if "user_id" not in [r["name"] for r in await cur.fetchall()]:
                await conn.execute(f"ALTER TABLE {table} ADD COLUMN user_id INTEGER")
        await conn.execute("CREATE INDEX IF NOT EXISTS idx_recordings_user ON recordings(user_id)")
        # speaker names are unique per user now, not per server
        await conn.execute("DROP INDEX IF EXISTS idx_speakers_name")
        await conn.execute(
            "CREATE UNIQUE INDEX IF NOT EXISTS idx_speakers_user_name"
            " ON speakers(user_id, name COLLATE NOCASE)"
        )
        # Speaker identity v2: suggestions, window agreement, link origin,
        # timestamp-anchored segment edits. The data migration runs once, on
        # the open that adds the `origin` column.
        cur = await conn.execute("PRAGMA table_info(recording_speakers)")
        voice_columns = {r["name"] for r in await cur.fetchall()}
        first_v2_open = "origin" not in voice_columns
        for column, ddl in (
            ("suggested_speaker_id", "TEXT"),
            ("suggested_similarity", "REAL"),
            ("agreement", "REAL"),
            ("origin", "TEXT"),
            # Speech-density statistics from the merge stage ("Noise?" hint)
            # and the user's answer to that hint.
            ("paragraphs", "INTEGER"),
            ("words_per_second", "REAL"),
            ("fragment_share", "REAL"),
            ("noise_kept", "INTEGER NOT NULL DEFAULT 0"),
        ):
            if column not in voice_columns:
                await conn.execute(f"ALTER TABLE recording_speakers ADD COLUMN {column} {ddl}")
        cur = await conn.execute("PRAGMA table_info(edits)")
        if "anchor_t0" not in [r["name"] for r in await cur.fetchall()]:
            await conn.execute("ALTER TABLE edits ADD COLUMN anchor_t0 REAL")
        if first_v2_open:
            await _migrate_speaker_identity_v1(conn)
        await conn.commit()
        return cls(conn)

    async def close(self) -> None:
        await self._conn.close()

    # -- recordings ---------------------------------------------------------

    async def create_recording(self, rec: RecordingRow) -> None:
        await self._conn.execute(
            "INSERT INTO recordings(id, created_at, title, status, language_hint, live_engine,"
            " duration_s, device, user_id, output_language) VALUES (?,?,?,?,?,?,?,?,?,?)",
            (
                rec.id,
                rec.created_at,
                rec.title,
                rec.status,
                rec.language_hint,
                rec.live_engine,
                rec.duration_s,
                rec.device,
                rec.user_id,
                rec.output_language,
            ),
        )
        await self._conn.commit()

    async def get_recording(self, rec_id: str) -> RecordingRow | None:
        cur = await self._conn.execute("SELECT * FROM recordings WHERE id=?", (rec_id,))
        row = await cur.fetchone()
        return _rec(row) if row else None

    async def list_recordings(
        self,
        status: str | None = None,
        since: str | None = None,
        limit: int = 100,
        user_id: int | None = None,
        all_users: bool = False,
    ) -> list[RecordingRow]:
        sql, args = "SELECT * FROM recordings", []
        conds = []
        if not all_users:
            if user_id is None:
                return []
            conds.append("user_id=?")
            args.append(user_id)
        if status:
            conds.append("status=?")
            args.append(status)
        if since:
            conds.append("created_at>=?")
            args.append(since)
        if conds:
            sql += " WHERE " + " AND ".join(conds)
        sql += " ORDER BY created_at DESC LIMIT ?"
        args.append(limit)
        cur = await self._conn.execute(sql, args)
        return [_rec(r) for r in await cur.fetchall()]

    async def set_recording_fields(self, rec_id: str, **kw) -> None:
        unknown = set(kw) - set(RECORDING_FIELDS)
        if unknown:
            raise ValueError(f"unknown recording fields: {unknown}")
        cols = ", ".join(f"{k}=?" for k in kw)
        await self._conn.execute(f"UPDATE recordings SET {cols} WHERE id=?", (*kw.values(), rec_id))
        await self._conn.commit()

    async def set_recording_status(self, rec_id: str, status: str) -> None:
        await self.set_recording_fields(rec_id, status=status)

    async def delete_job(self, job_id: int) -> None:
        """Remove a job row entirely — the stage vanishes from the timeline,
        leaving whatever artifact existed before (cancelled regenerations)."""
        await self._conn.execute("DELETE FROM jobs WHERE id=?", (job_id,))
        await self._conn.commit()

    async def delete_recording(self, rec_id: str) -> None:
        await self._conn.execute("DELETE FROM recordings WHERE id=?", (rec_id,))
        await self._conn.execute("DELETE FROM jobs WHERE recording_id=?", (rec_id,))
        await self._conn.execute("DELETE FROM edits WHERE recording_id=?", (rec_id,))
        await self._conn.execute("DELETE FROM recording_speakers WHERE recording_id=?", (rec_id,))
        await self._conn.execute("DELETE FROM speaker_samples WHERE recording_id=?", (rec_id,))
        await self._conn.execute("DELETE FROM speaker_rejections WHERE recording_id=?", (rec_id,))
        await self._conn.execute("DELETE FROM recording_embeddings WHERE recording_id=?", (rec_id,))
        await self._conn.execute("DELETE FROM chapter_embeddings WHERE recording_id=?", (rec_id,))
        # Registry speakers no longer heard anywhere disappear with their
        # last recording (their voice fingerprints are gone anyway).
        await self._conn.execute(
            "DELETE FROM speakers WHERE id NOT IN"
            " (SELECT DISTINCT speaker_id FROM recording_speakers WHERE speaker_id IS NOT NULL)"
        )
        await self._prune_speaker_leftovers()
        await self._conn.commit()

    # -- users ---------------------------------------------------------------

    async def get_user(self, user_id: int) -> dict | None:
        cur = await self._conn.execute("SELECT * FROM users WHERE id=?", (user_id,))
        row = await cur.fetchone()
        return dict(row) if row else None

    async def get_user_by_hash(self, key_hash: str) -> dict | None:
        cur = await self._conn.execute("SELECT * FROM users WHERE key_hash=?", (key_hash,))
        row = await cur.fetchone()
        return dict(row) if row else None

    async def get_or_create_user(self, key_hash: str) -> dict:
        # Serialize the whole check-then-insert-then-commit sequence: this
        # connection has one shared transaction, so two interleaved
        # coroutines racing the same brand-new key_hash would otherwise both
        # pass the "not found" check, and whichever's INSERT lands second
        # would hit the UNIQUE constraint — see the lock's docstring in
        # __init__ for why recovering via rollback() is unsafe here (it
        # would also discard the winner's not-yet-committed row).
        async with self._user_lock:
            row = await self.get_user_by_hash(key_hash)
            if row:
                await self._conn.execute(
                    "UPDATE users SET last_seen_at=? WHERE id=?", (_now(), row["id"])
                )
                await self._conn.commit()
                return row
            # is_admin is decided inside the INSERT so two racing first
            # requests can't both become admin (single statement, and the
            # lock above rules out interleaving with another such INSERT).
            cur = await self._conn.execute(
                "INSERT INTO users(key_hash, display_name, is_admin, created_at, last_seen_at)"
                " VALUES (?, '',"
                " (SELECT CASE WHEN EXISTS(SELECT 1 FROM users) THEN 0 ELSE 1 END), ?, ?)",
                (key_hash, _now(), _now()),
            )
            user_id = cur.lastrowid
            user = await self.get_user(user_id)
            if user["is_admin"]:
                # The first real user inherits everything from the
                # single-user era.
                claimed = 0
                for table in ("recordings", "folders", "speakers"):
                    claim_cur = await self._conn.execute(
                        f"UPDATE {table} SET user_id=? WHERE user_id IS NULL", (user_id,)
                    )
                    if table == "recordings":
                        claimed = claim_cur.rowcount
                if claimed:
                    log.warning(
                        "first user %s (is_admin) claimed %d legacy recordings",
                        user_id,
                        claimed,
                    )
            await self._conn.commit()
            return user

    async def get_admin_user(self) -> dict | None:
        cur = await self._conn.execute("SELECT * FROM users WHERE is_admin=1 ORDER BY id LIMIT 1")
        row = await cur.fetchone()
        return dict(row) if row else None

    async def set_user_fields(self, user_id: int, **kw) -> None:
        unknown = set(kw) - set(USER_FIELDS)
        if unknown:
            raise ValueError(f"unknown user fields: {unknown}")
        cols = ", ".join(f"{k}=?" for k in kw)
        await self._conn.execute(f"UPDATE users SET {cols} WHERE id=?", (*kw.values(), user_id))
        await self._conn.commit()

    async def delete_recording_samples_and_rejections(self, rec_id: str) -> None:
        """Drop every fingerprint this recording contributed to a registry."""
        await self._conn.execute("DELETE FROM speaker_samples WHERE recording_id=?", (rec_id,))
        await self._conn.execute("DELETE FROM speaker_rejections WHERE recording_id=?", (rec_id,))
        await self._conn.commit()

    async def set_recording_owner(self, rec_id: str, user_id: int | None) -> None:
        """Move one recording to another user. The folder link is cleared —
        folders belong to the previous owner."""
        await self._conn.execute(
            "UPDATE recordings SET user_id=?, folder_id=NULL WHERE id=?", (user_id, rec_id)
        )
        await self._conn.commit()

    async def delete_user(self, user_id: int) -> None:
        """Remove a user and their per-user data. Callers must ensure the
        user owns no recordings any more."""
        await self._conn.execute(
            "DELETE FROM speaker_samples WHERE speaker_id IN"
            " (SELECT id FROM speakers WHERE user_id=?)",
            (user_id,),
        )
        await self._conn.execute(
            "DELETE FROM speaker_rejections WHERE speaker_id IN"
            " (SELECT id FROM speakers WHERE user_id=?)",
            (user_id,),
        )
        await self._conn.execute("DELETE FROM speakers WHERE user_id=?", (user_id,))
        await self._conn.execute("DELETE FROM folders WHERE user_id=?", (user_id,))
        await self._conn.execute("DELETE FROM users WHERE id=?", (user_id,))
        await self._conn.commit()

    async def list_users(self) -> list[dict]:
        cur = await self._conn.execute(
            "SELECT u.*, COUNT(r.id) AS recordings FROM users u"
            " LEFT JOIN recordings r ON r.user_id = u.id GROUP BY u.id ORDER BY u.id"
        )
        return [dict(r) for r in await cur.fetchall()]

    async def reassign_user_data(self, from_user_id: int, to_user_id: int) -> None:
        if from_user_id == to_user_id:
            return  # no-op — nothing to move
        # A background job can commit the shared connection between updates.
        # Give this transfer its own transaction. Private in-memory databases
        # are only accessible through their original connection.
        main = (await self._conn.execute_fetchall("PRAGMA database_list"))[0]
        path = main["file"]
        connection = aiosqlite.connect(path) if path else nullcontext(self._conn)
        async with connection as conn:
            await conn.execute("PRAGMA foreign_keys=ON")
            await conn.execute("BEGIN IMMEDIATE")
            try:
                for user_id in (from_user_id, to_user_id):
                    if not await conn.execute_fetchall(
                        "SELECT id FROM users WHERE id=?", (user_id,)
                    ):
                        raise ValueError(f"user {user_id} not found")
                collisions = await conn.execute_fetchall(
                    "SELECT a.name FROM speakers a JOIN speakers b"
                    " ON a.name = b.name COLLATE NOCASE"
                    " WHERE a.user_id=? AND b.user_id=? LIMIT 1",
                    (from_user_id, to_user_id),
                )
                if collisions:
                    raise SpeakerCollisionError(collisions[0][0])
                for table in ("speakers", "recordings", "folders"):
                    await conn.execute(
                        f"UPDATE {table} SET user_id=? WHERE user_id=?", (to_user_id, from_user_id)
                    )
                await conn.commit()
            except BaseException:
                await conn.rollback()
                raise

    # -- jobs ---------------------------------------------------------------

    async def upsert_job(self, recording_id: str, stage: str, params: dict | None = None) -> int:
        await self._conn.execute(
            "INSERT INTO jobs(recording_id, stage, state, params, created_at)"
            " VALUES (?,?, 'pending', ?, ?)"
            " ON CONFLICT(recording_id, stage) DO UPDATE SET"
            " state='pending', attempts=0, params=excluded.params,"
            " blocked_reason=NULL, error=NULL, started_at=NULL, finished_at=NULL",
            (recording_id, stage, json.dumps(params or {}), _now()),
        )
        await self._conn.commit()
        cur = await self._conn.execute(
            "SELECT id FROM jobs WHERE recording_id=? AND stage=?", (recording_id, stage)
        )
        return (await cur.fetchone())["id"]

    async def insert_jobs_if_missing(self, recording_id: str, stages: list[str]) -> list[str]:
        if not stages:
            return []
        placeholders = ",".join("(?,?, 'pending', ?, ?)" for _ in stages)
        values: list[str] = []
        created_at = _now()
        for stage in stages:
            values.extend((recording_id, stage, "{}", created_at))
        cur = await self._conn.execute(
            "INSERT INTO jobs(recording_id, stage, state, params, created_at) VALUES "
            f"{placeholders} ON CONFLICT(recording_id, stage) DO NOTHING RETURNING stage",
            values,
        )
        inserted = {row["stage"] for row in await cur.fetchall()}
        await self._conn.commit()
        return [stage for stage in stages if stage in inserted]

    async def get_job(self, job_id: int) -> JobRow | None:
        cur = await self._conn.execute("SELECT * FROM jobs WHERE id=?", (job_id,))
        row = await cur.fetchone()
        return _job(row) if row else None

    async def claim_next_job(self, stage_deps: dict[str, list[str]]) -> JobRow | None:
        cur = await self._conn.execute("SELECT * FROM jobs WHERE state='pending' ORDER BY id")
        pending = [_job(r) for r in await cur.fetchall()]
        for job in pending:
            deps = stage_deps.get(job.stage, [])
            if deps:
                placeholders = ",".join("?" for _ in deps)
                cur = await self._conn.execute(
                    f"SELECT COUNT(*) AS n FROM jobs WHERE recording_id=? AND state='done'"
                    f" AND stage IN ({placeholders})",
                    (job.recording_id, *deps),
                )
                if (await cur.fetchone())["n"] < len(deps):
                    continue
            cur = await self._conn.execute(
                "UPDATE jobs SET state='running', started_at=?, attempts=attempts+1"
                " WHERE id=? AND state='pending'",
                (_now(), job.id),
            )
            await self._conn.commit()
            if cur.rowcount == 1:
                return await self.get_job(job.id)
        return None

    async def finish_job(
        self,
        job_id: int,
        state: str,
        error: str | None = None,
        blocked_reason: str | None = None,
    ) -> None:
        await self._conn.execute(
            "UPDATE jobs SET state=?, error=?, blocked_reason=?, finished_at=? WHERE id=?",
            (state, error, blocked_reason, _now(), job_id),
        )
        await self._conn.commit()

    async def retry_job(self, job_id: int) -> None:
        await self._conn.execute(
            "UPDATE jobs SET state='pending', error=NULL, blocked_reason=NULL WHERE id=?",
            (job_id,),
        )
        await self._conn.commit()

    async def reset_running_jobs(self) -> None:
        await self._conn.execute("UPDATE jobs SET state='pending' WHERE state='running'")
        await self._conn.commit()

    async def unblock_jobs(self, recording_id: str | None = None) -> None:
        if recording_id:
            await self._conn.execute(
                "UPDATE jobs SET state='pending', blocked_reason=NULL"
                " WHERE state='blocked' AND recording_id=?",
                (recording_id,),
            )
        else:
            await self._conn.execute(
                "UPDATE jobs SET state='pending', blocked_reason=NULL WHERE state='blocked'"
            )
        await self._conn.commit()

    async def count_recordings(self) -> int:
        cur = await self._conn.execute("SELECT COUNT(*) AS n FROM recordings")
        return (await cur.fetchone())["n"]

    async def job_state_counts(self) -> dict[str, int]:
        cur = await self._conn.execute("SELECT state, COUNT(*) AS n FROM jobs GROUP BY state")
        return {row["state"]: row["n"] for row in await cur.fetchall()}

    async def list_jobs(self, state: str | None = None, limit: int = 200) -> list[JobRow]:
        if state:
            cur = await self._conn.execute(
                "SELECT * FROM jobs WHERE state=? ORDER BY id DESC LIMIT ?", (state, limit)
            )
        else:
            cur = await self._conn.execute("SELECT * FROM jobs ORDER BY id DESC LIMIT ?", (limit,))
        return [_job(r) for r in await cur.fetchall()]

    async def jobs_for_recording(self, rec_id: str) -> list[JobRow]:
        cur = await self._conn.execute(
            "SELECT * FROM jobs WHERE recording_id=? ORDER BY id", (rec_id,)
        )
        return [_job(r) for r in await cur.fetchall()]

    # -- edits --------------------------------------------------------------

    async def add_edit(
        self,
        edit_id: str,
        recording_id: str,
        ts: str,
        target_type: str,
        target_id: str,
        field: str,
        value: str,
        anchor_t0: float | None = None,
    ) -> None:
        await self._conn.execute(
            "INSERT OR REPLACE INTO edits(id, recording_id, ts, target_type, target_id, field,"
            " value, anchor_t0) VALUES (?,?,?,?,?,?,?,?)",
            (edit_id, recording_id, ts, target_type, target_id, field, value, anchor_t0),
        )
        await self._conn.commit()

    async def edits_for_recording(self, rec_id: str) -> list[EditRow]:
        cur = await self._conn.execute(
            "SELECT * FROM edits WHERE recording_id=? ORDER BY ts, rowid", (rec_id,)
        )
        return [EditRow(**dict(r)) for r in await cur.fetchall()]

    async def edits_missing_anchor(self) -> list[EditRow]:
        """Segment edits from before timestamp anchoring (backfilled at startup)."""
        cur = await self._conn.execute(
            "SELECT * FROM edits WHERE target_type='segment' AND anchor_t0 IS NULL"
            " ORDER BY recording_id, ts, rowid"
        )
        return [EditRow(**dict(r)) for r in await cur.fetchall()]

    async def set_edit_anchor(self, edit_id: str, anchor_t0: float) -> None:
        await self._conn.execute("UPDATE edits SET anchor_t0=? WHERE id=?", (anchor_t0, edit_id))
        await self._conn.commit()

    # -- engine stats -------------------------------------------------------

    async def update_engine_stat(
        self, stage: str, engine: str, model: str, rtf: float, alpha: float = 0.3
    ) -> None:
        current = await self.get_engine_stat(stage, engine, model)
        ema = rtf if current is None else alpha * rtf + (1 - alpha) * current
        await self._conn.execute(
            "INSERT INTO engine_stats(stage, engine, model, ema_rtf, samples) VALUES (?,?,?,?,1)"
            " ON CONFLICT(stage, engine, model) DO UPDATE SET ema_rtf=?, samples=samples+1",
            (stage, engine, model, ema, ema),
        )
        await self._conn.commit()

    async def get_engine_stat(self, stage: str, engine: str, model: str) -> float | None:
        cur = await self._conn.execute(
            "SELECT ema_rtf FROM engine_stats WHERE stage=? AND engine=? AND model=?",
            (stage, engine, model),
        )
        row = await cur.fetchone()
        return row["ema_rtf"] if row else None

    # -- speakers (recurring-speaker registry) ------------------------------

    async def create_speaker(self, speaker_id: str, name: str, user_id: int | None = None) -> None:
        await self._conn.execute(
            "INSERT INTO speakers(id, name, created_at, user_id) VALUES (?,?,?,?)",
            (speaker_id, name, datetime.now().isoformat(timespec="seconds"), user_id),
        )
        await self._conn.commit()

    async def get_speaker(self, speaker_id: str) -> dict | None:
        cur = await self._conn.execute("SELECT * FROM speakers WHERE id=?", (speaker_id,))
        row = await cur.fetchone()
        return dict(row) if row else None

    async def find_speaker_by_name(self, name: str, user_id: int | None) -> dict | None:
        # "IS" (not "=") so a NULL-owner pool still matches when user_id=None,
        # instead of "=" silently never matching NULL rows.
        cur = await self._conn.execute(
            "SELECT * FROM speakers WHERE name=? COLLATE NOCASE AND user_id IS ?", (name, user_id)
        )
        row = await cur.fetchone()
        return dict(row) if row else None

    async def rename_speaker(self, speaker_id: str, name: str) -> None:
        await self._conn.execute("UPDATE speakers SET name=? WHERE id=?", (name, speaker_id))
        await self._conn.commit()

    async def set_speaker_color(self, speaker_id: str, color: str | None) -> None:
        await self._conn.execute("UPDATE speakers SET color=? WHERE id=?", (color, speaker_id))
        await self._conn.commit()

    async def merge_speakers(self, source_id: str, target_id: str) -> None:
        """Fold one registry speaker into another (rename collisions): links,
        suggestions, samples and rejections all move to the target."""
        for table in ("recording_speakers", "speaker_samples"):
            await self._conn.execute(
                f"UPDATE {table} SET speaker_id=? WHERE speaker_id=?", (target_id, source_id)
            )
        await self._conn.execute(
            "UPDATE recording_speakers SET suggested_speaker_id=? WHERE suggested_speaker_id=?",
            (target_id, source_id),
        )
        await self._conn.execute(
            "INSERT OR IGNORE INTO speaker_rejections(recording_id, label, speaker_id, created_at)"
            " SELECT recording_id, label, ?, created_at FROM speaker_rejections WHERE speaker_id=?",
            (target_id, source_id),
        )
        await self._conn.execute("DELETE FROM speaker_rejections WHERE speaker_id=?", (source_id,))
        await self._conn.execute("DELETE FROM speakers WHERE id=?", (source_id,))
        await self._conn.commit()

    async def _prune_speaker_leftovers(self) -> None:
        """Samples, rejections and suggestions pointing at speakers that no
        longer exist (no commit — callers batch it)."""
        for table in ("speaker_samples", "speaker_rejections"):
            await self._conn.execute(
                f"DELETE FROM {table} WHERE speaker_id NOT IN (SELECT id FROM speakers)"
            )
        await self._conn.execute(
            "UPDATE recording_speakers SET suggested_speaker_id=NULL, suggested_similarity=NULL"
            " WHERE suggested_speaker_id IS NOT NULL"
            " AND suggested_speaker_id NOT IN (SELECT id FROM speakers)"
        )

    async def prune_orphan_speakers(self) -> None:
        """Registry speakers with no linked voice can never match again
        (their samples came from those links) — drop them."""
        await self._conn.execute(
            "DELETE FROM speakers WHERE id NOT IN"
            " (SELECT DISTINCT speaker_id FROM recording_speakers WHERE speaker_id IS NOT NULL)"
        )
        await self._prune_speaker_leftovers()
        await self._conn.commit()

    async def delete_speaker(self, speaker_id: str) -> None:
        await self._conn.execute(
            "UPDATE recording_speakers SET speaker_id=NULL, similarity=NULL, agreement=NULL,"
            " origin=NULL WHERE speaker_id=?",
            (speaker_id,),
        )
        await self._conn.execute("DELETE FROM speakers WHERE id=?", (speaker_id,))
        await self._prune_speaker_leftovers()
        await self._conn.commit()

    async def list_speakers(
        self, user_id: int | None = None, all_users: bool = False
    ) -> list[dict]:
        sql = (
            "SELECT s.id, s.name, s.created_at, s.color,"
            " COUNT(rs.recording_id) AS recordings,"
            " COALESCE(SUM(rs.duration_s), 0) AS total_s,"
            " (SELECT COUNT(*) FROM speaker_samples ss WHERE ss.speaker_id = s.id) AS samples"
            " FROM speakers s LEFT JOIN recording_speakers rs ON rs.speaker_id = s.id"
        )
        args: list = []
        if not all_users:
            if user_id is None:
                return []
            sql += " WHERE s.user_id=?"
            args.append(user_id)
        sql += " GROUP BY s.id ORDER BY s.name COLLATE NOCASE"
        cur = await self._conn.execute(sql, args)
        return [dict(r) for r in await cur.fetchall()]

    async def upsert_recording_speaker(
        self,
        recording_id: str,
        label: str,
        *,
        embedding: list[float] | None,
        duration_s: float,
        speaker_id: str | None = None,
        similarity: float | None = None,
        origin: str | None = None,
        agreement: float | None = None,
    ) -> None:
        """Insert or fully refresh a detected voice (any suggestion is
        cleared). Link survival across diarize re-runs is decided by the
        caller (speakers.register_recording verifies the label still sounds
        like the linked voice)."""
        await self._conn.execute(
            "INSERT INTO recording_speakers"
            " (recording_id, label, speaker_id, similarity, embedding, duration_s, origin,"
            " agreement) VALUES (?,?,?,?,?,?,?,?)"
            " ON CONFLICT(recording_id, label) DO UPDATE SET"
            " embedding=excluded.embedding, duration_s=excluded.duration_s,"
            " speaker_id=excluded.speaker_id, similarity=excluded.similarity,"
            " origin=excluded.origin, agreement=excluded.agreement,"
            " suggested_speaker_id=NULL, suggested_similarity=NULL",
            (
                recording_id,
                label,
                speaker_id,
                similarity,
                json.dumps(embedding) if embedding is not None else None,
                duration_s,
                origin,
                agreement,
            ),
        )
        await self._conn.commit()

    async def set_voice_state(
        self,
        recording_id: str,
        label: str,
        *,
        speaker_id: str | None,
        similarity: float | None,
        agreement: float | None,
        origin: str | None,
        suggested_speaker_id: str | None,
        suggested_similarity: float | None,
        only_automatic: bool = False,
    ) -> None:
        """The identification outcome for one voice, set atomically.

        `only_automatic` restricts the write to voices still in an automatic
        state (unassigned / auto / claim): identification decides from a
        snapshot and must not override a human link, a noise mark or a
        hide that landed while it was running."""
        guard = " AND (origin IS NULL OR origin IN ('auto', 'claim'))" if only_automatic else ""
        await self._conn.execute(
            "UPDATE recording_speakers SET speaker_id=?, similarity=?, agreement=?, origin=?,"
            " suggested_speaker_id=?, suggested_similarity=? WHERE recording_id=? AND label=?"
            + guard,
            (
                speaker_id,
                similarity,
                agreement,
                origin,
                suggested_speaker_id,
                suggested_similarity,
                recording_id,
                label,
            ),
        )
        await self._conn.commit()

    async def update_voice_fingerprint(
        self, recording_id: str, label: str, *, embedding: list[float], duration_s: float
    ) -> None:
        await self._conn.execute(
            "UPDATE recording_speakers SET embedding=?, duration_s=?"
            " WHERE recording_id=? AND label=?",
            (json.dumps(embedding), duration_s, recording_id, label),
        )
        await self._conn.commit()

    async def delete_recording_speaker(self, recording_id: str, label: str) -> None:
        await self._conn.execute(
            "DELETE FROM recording_speakers WHERE recording_id=? AND label=?", (recording_id, label)
        )
        await self._conn.execute(
            "DELETE FROM speaker_samples WHERE recording_id=? AND label=?", (recording_id, label)
        )
        await self._conn.execute(
            "DELETE FROM speaker_rejections WHERE recording_id=? AND label=?", (recording_id, label)
        )
        await self._conn.commit()

    async def get_recording_speaker(self, recording_id: str, label: str) -> dict | None:
        cur = await self._conn.execute(
            "SELECT * FROM recording_speakers WHERE recording_id=? AND label=?",
            (recording_id, label),
        )
        row = await cur.fetchone()
        return dict(row) if row else None

    _VOICE_VIEW_SQL = (
        "SELECT rs.recording_id, rs.label, rs.speaker_id, rs.similarity, rs.duration_s,"
        " rs.agreement, rs.origin, rs.suggested_speaker_id, rs.suggested_similarity,"
        " rs.paragraphs, rs.words_per_second, rs.fragment_share, rs.noise_kept,"
        " s.name, s.color, sg.name AS suggested_name,"
        " CASE WHEN rs.origin = 'noise' THEN 'noise'"
        " WHEN rs.origin = 'empty' THEN 'empty'"
        " WHEN rs.speaker_id IS NOT NULL THEN 'linked'"
        " WHEN rs.suggested_speaker_id IS NOT NULL THEN 'suggested'"
        " ELSE 'unassigned' END AS state"
        " FROM recording_speakers rs"
        " LEFT JOIN speakers s ON s.id = rs.speaker_id"
        " LEFT JOIN speakers sg ON sg.id = rs.suggested_speaker_id"
    )

    @staticmethod
    def _voice_view(row) -> dict:
        from limitlesser.speaker_rules import suspect_noise

        out = dict(row)
        # The fragment hint outranks a suggestion: a mixed leftover can match
        # someone's sample a little, and confirming that would pollute it.
        out["suspect_noise"] = bool(
            out["state"] in ("unassigned", "suggested")
            and not out["noise_kept"]
            and suspect_noise(out["paragraphs"], out["words_per_second"], out["fragment_share"])
        )
        return out

    async def recording_speakers(self, recording_id: str) -> list[dict]:
        """Voices of one recording as the API shows them: link, suggestion,
        agreement, speech density and a derived state (linked / suggested /
        noise / unassigned) plus the "Noise?" hint."""
        cur = await self._conn.execute(
            self._VOICE_VIEW_SQL + " WHERE rs.recording_id=? ORDER BY rs.label",
            (recording_id,),
        )
        return [self._voice_view(r) for r in await cur.fetchall()]

    async def get_recording_speaker_view(self, recording_id: str, label: str) -> dict | None:
        cur = await self._conn.execute(
            self._VOICE_VIEW_SQL + " WHERE rs.recording_id=? AND rs.label=?",
            (recording_id, label),
        )
        row = await cur.fetchone()
        return self._voice_view(row) if row else None

    async def update_voice_stats(
        self,
        recording_id: str,
        label: str,
        *,
        paragraphs: int,
        words_per_second: float,
        fragment_share: float,
    ) -> None:
        await self._conn.execute(
            "UPDATE recording_speakers SET paragraphs=?, words_per_second=?, fragment_share=?"
            " WHERE recording_id=? AND label=?",
            (paragraphs, words_per_second, fragment_share, recording_id, label),
        )
        await self._conn.commit()

    async def set_voice_noise(self, recording_id: str, label: str, noise: bool) -> None:
        """Mark a whole voice as silence / not a speaker (or restore it)."""
        if noise:
            await self._conn.execute(
                "UPDATE recording_speakers SET origin='noise', speaker_id=NULL, similarity=NULL,"
                " agreement=NULL, suggested_speaker_id=NULL, suggested_similarity=NULL"
                " WHERE recording_id=? AND label=?",
                (recording_id, label),
            )
        else:
            await self._conn.execute(
                "UPDATE recording_speakers SET origin=NULL WHERE recording_id=? AND label=?"
                " AND origin='noise'",
                (recording_id, label),
            )
        await self._conn.commit()

    async def set_voice_empty(self, recording_id: str, label: str, empty: bool) -> None:
        """A voice with no paragraph left in the transcript (all silenced or
        handed to others) is hidden as 'empty'; a paragraph given back revives it."""
        if empty:
            await self._conn.execute(
                "UPDATE recording_speakers SET origin='empty', speaker_id=NULL, similarity=NULL,"
                " agreement=NULL, suggested_speaker_id=NULL, suggested_similarity=NULL"
                " WHERE recording_id=? AND label=?"
                " AND (origin IS NULL OR origin IN ('auto', 'claim'))",
                (recording_id, label),
            )
        else:
            await self._conn.execute(
                "UPDATE recording_speakers SET origin=NULL WHERE recording_id=? AND label=?"
                " AND origin='empty'",
                (recording_id, label),
            )
        await self._conn.commit()

    async def set_noise_kept(self, recording_id: str, label: str, kept: bool) -> None:
        await self._conn.execute(
            "UPDATE recording_speakers SET noise_kept=? WHERE recording_id=? AND label=?",
            (int(kept), recording_id, label),
        )
        await self._conn.commit()

    async def recording_speaker_rows(self, recording_id: str) -> list[dict]:
        """Raw voice rows (embedding included) for identification."""
        cur = await self._conn.execute(
            "SELECT * FROM recording_speakers WHERE recording_id=? ORDER BY label",
            (recording_id,),
        )
        return [dict(r) for r in await cur.fetchall()]

    async def recordings_with_open_voices(self, user_id: int | None) -> list[str]:
        """Owner's recordings with at least one voice that automatic
        identification may still change (anything not linked by a human)."""
        cur = await self._conn.execute(
            "SELECT DISTINCT rs.recording_id FROM recording_speakers rs"
            " JOIN recordings r ON r.id = rs.recording_id"
            " WHERE r.user_id IS ?"
            " AND (rs.origin IS NULL OR rs.origin NOT IN ('human', 'noise', 'empty'))"
            " ORDER BY rs.recording_id",
            (user_id,),
        )
        return [r["recording_id"] for r in await cur.fetchall()]

    # -- speaker samples and rejections (identity v2) ------------------------

    async def add_speaker_sample(
        self,
        sample_id: str,
        speaker_id: str,
        recording_id: str,
        label: str,
        embedding: list[float],
        duration_s: float,
        *,
        weak: bool,
        device: str | None,
    ) -> None:
        """One human-confirmed fingerprint per voice; re-confirming replaces it."""
        await self._conn.execute(
            "INSERT INTO speaker_samples"
            " (id, speaker_id, recording_id, label, embedding, duration_s, weak, device,"
            " created_at) VALUES (?,?,?,?,?,?,?,?,?)"
            " ON CONFLICT(recording_id, label) DO UPDATE SET"
            " id=excluded.id, speaker_id=excluded.speaker_id, embedding=excluded.embedding,"
            " duration_s=excluded.duration_s, weak=excluded.weak, device=excluded.device,"
            " created_at=excluded.created_at",
            (
                sample_id,
                speaker_id,
                recording_id,
                label,
                json.dumps(embedding),
                duration_s,
                int(weak),
                device,
                _now(),
            ),
        )
        await self._conn.commit()

    async def speaker_samples_for_owner(self, user_id: int | None) -> list[dict]:
        """The matching pool: samples of exactly this owner (None = the
        NULL-owner pool, never everyone's)."""
        cur = await self._conn.execute(
            "SELECT ss.id, ss.speaker_id, ss.embedding, ss.weak FROM speaker_samples ss"
            " JOIN speakers s ON s.id = ss.speaker_id WHERE s.user_id IS ?"
            " ORDER BY ss.created_at, ss.id",
            (user_id,),
        )
        return [dict(r) for r in await cur.fetchall()]

    async def delete_speaker_samples_for_voice(self, recording_id: str, label: str) -> None:
        await self._conn.execute(
            "DELETE FROM speaker_samples WHERE recording_id=? AND label=?", (recording_id, label)
        )
        await self._conn.commit()

    async def add_speaker_rejection(self, recording_id: str, label: str, speaker_id: str) -> None:
        await self._conn.execute(
            "INSERT OR IGNORE INTO speaker_rejections(recording_id, label, speaker_id, created_at)"
            " VALUES (?,?,?,?)",
            (recording_id, label, speaker_id, _now()),
        )
        await self._conn.commit()

    async def rejections_for_recording(self, recording_id: str) -> dict[str, set[str]]:
        cur = await self._conn.execute(
            "SELECT label, speaker_id FROM speaker_rejections WHERE recording_id=?",
            (recording_id,),
        )
        out: dict[str, set[str]] = {}
        for r in await cur.fetchall():
            out.setdefault(r["label"], set()).add(r["speaker_id"])
        return out

    async def speakers_by_recording(
        self, user_id: int | None = None, all_users: bool = False
    ) -> dict[str, list[dict]]:
        """Named speakers per recording, for the library list and filtering."""
        sql = (
            "SELECT rs.recording_id, rs.label, rs.speaker_id, s.name, s.color"
            " FROM recording_speakers rs JOIN speakers s ON s.id = rs.speaker_id"
            " JOIN recordings r ON r.id = rs.recording_id"
        )
        args: list = []
        if not all_users:
            if user_id is None:
                return {}
            sql += " WHERE r.user_id=?"
            args.append(user_id)
        sql += " ORDER BY rs.recording_id, rs.label"
        cur = await self._conn.execute(sql, args)
        out: dict[str, list[dict]] = {}
        for r in await cur.fetchall():
            out.setdefault(r["recording_id"], []).append(
                {
                    "label": r["label"],
                    "speaker_id": r["speaker_id"],
                    "name": r["name"],
                    "color": r["color"],
                }
            )
        return out

    # -- folders --------------------------------------------------------------

    async def create_folder(
        self, folder_id: str, name: str, icon: str = "folder", user_id: int | None = None
    ) -> None:
        await self._conn.execute(
            "INSERT INTO folders(id, name, created_at, icon, user_id) VALUES (?,?,?,?,?)",
            (folder_id, name, datetime.now().isoformat(timespec="seconds"), icon, user_id),
        )
        await self._conn.commit()

    async def get_folder(self, folder_id: str) -> dict | None:
        cur = await self._conn.execute("SELECT * FROM folders WHERE id=?", (folder_id,))
        row = await cur.fetchone()
        return dict(row) if row else None

    async def rename_folder(self, folder_id: str, name: str) -> None:
        await self._conn.execute("UPDATE folders SET name=? WHERE id=?", (name, folder_id))
        await self._conn.commit()

    async def set_folder_icon(self, folder_id: str, icon: str) -> None:
        await self._conn.execute("UPDATE folders SET icon=? WHERE id=?", (icon, folder_id))
        await self._conn.commit()

    async def delete_folder(self, folder_id: str) -> None:
        await self._conn.execute(
            "UPDATE recordings SET folder_id=NULL WHERE folder_id=?", (folder_id,)
        )
        await self._conn.execute("DELETE FROM folders WHERE id=?", (folder_id,))
        await self._conn.commit()

    async def list_folders(self, user_id: int | None = None, all_users: bool = False) -> list[dict]:
        sql = (
            "SELECT f.id, f.name, f.created_at, f.icon, COUNT(r.id) AS recordings"
            " FROM folders f LEFT JOIN recordings r ON r.folder_id = f.id"
        )
        args: list = []
        if not all_users:
            if user_id is None:
                return []
            sql += " WHERE f.user_id=?"
            args.append(user_id)
        sql += " GROUP BY f.id ORDER BY f.name COLLATE NOCASE"
        cur = await self._conn.execute(sql, args)
        return [dict(r) for r in await cur.fetchall()]

    # -- recording embeddings (semantic search) ------------------------------

    async def upsert_recording_embedding(
        self, recording_id: str, model: str, vector: list[float]
    ) -> None:
        await self._conn.execute(
            "INSERT INTO recording_embeddings(recording_id, model, vector, updated_at)"
            " VALUES (?,?,?,?)"
            " ON CONFLICT(recording_id) DO UPDATE SET"
            " model=excluded.model, vector=excluded.vector, updated_at=excluded.updated_at",
            (recording_id, model, json.dumps(vector), _now()),
        )
        await self._conn.commit()

    # -- chapter embeddings (conversation tree, future cross-recording links) --

    async def replace_chapter_embeddings(
        self, recording_id: str, model: str, vectors: dict[str, list[float]]
    ) -> None:
        """Chapter ids change wholesale on regeneration, so replace, not upsert."""
        await self._conn.execute(
            "DELETE FROM chapter_embeddings WHERE recording_id=?", (recording_id,)
        )
        now = _now()
        await self._conn.executemany(
            "INSERT INTO chapter_embeddings(recording_id, chapter_id, model, vector, updated_at)"
            " VALUES (?,?,?,?,?)",
            [(recording_id, cid, model, json.dumps(v), now) for cid, v in vectors.items()],
        )
        await self._conn.commit()

    async def chapter_embeddings_for_recording(self, recording_id: str) -> dict[str, list[float]]:
        cur = await self._conn.execute(
            "SELECT chapter_id, vector FROM chapter_embeddings WHERE recording_id=?",
            (recording_id,),
        )
        return {r["chapter_id"]: json.loads(r["vector"]) for r in await cur.fetchall()}

    async def all_recording_embeddings(
        self, model: str, user_id: int | None = None, all_users: bool = False
    ) -> list[dict]:
        """Only vectors from the given model — cosine across models is noise."""
        sql = (
            "SELECT e.recording_id, e.vector FROM recording_embeddings e"
            " JOIN recordings r ON r.id = e.recording_id WHERE e.model=?"
        )
        args: list = [model]
        if not all_users:
            if user_id is None:
                return []
            sql += " AND r.user_id=?"
            args.append(user_id)
        cur = await self._conn.execute(sql, args)
        return [dict(r) for r in await cur.fetchall()]
