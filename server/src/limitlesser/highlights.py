"""Process-safe, crash-safe persistence for recording highlights."""

from __future__ import annotations

import fcntl
import json
import os
import re
import stat
import uuid
from contextlib import contextmanager, suppress
from dataclasses import dataclass
from datetime import datetime
from decimal import ROUND_HALF_UP, Decimal, InvalidOperation
from pathlib import Path

CLIENT_HIGHLIGHT_ID = re.compile(r"ph-[0-9a-f]{64}")


class HighlightConflict(Exception):
    """A client highlight exists at a different canonical timestamp."""


class HighlightNotFound(Exception):
    """A requested non-idempotent highlight target does not exist."""


class HighlightPathError(ValueError):
    """A highlight path is not a safe regular file in its recording directory."""


@dataclass(frozen=True)
class HighlightMutation:
    row: dict | None
    mutated: bool


def canonical_milliseconds(value: int | float | Decimal) -> int:
    """Convert seconds to integer milliseconds without binary-float rounding."""
    try:
        decimal_value = Decimal(str(value))
    except (InvalidOperation, ValueError) as error:
        raise ValueError("highlight time must be a finite number") from error
    if not decimal_value.is_finite():
        raise ValueError("highlight time must be a finite number")
    return int((decimal_value * 1000).quantize(Decimal("1"), rounding=ROUND_HALF_UP))


def validate_client_highlight_id(value: str) -> str:
    if CLIENT_HIGHLIGHT_ID.fullmatch(value) is None:
        raise ValueError("client_highlight_id must be ph- followed by 64 lowercase hex characters")
    return value


class HighlightStore:
    """The sole persistence boundary for a recording's highlight JSONL."""

    def __init__(self, path: Path, lock_path: Path | None = None):
        self.path = path
        self.lock_path = lock_path or path.with_name(f".{path.name}.lock")
        if self.lock_path.parent != self.path.parent or self.lock_path.name == self.path.name:
            raise HighlightPathError("highlight lock must be a distinct sibling of the data file")

    def list(self) -> list[dict]:
        return self._read_rows(require_stable_entry=False)

    def create(
        self, t: int | float | Decimal, *, client_highlight_id: str | None = None
    ) -> HighlightMutation:
        milliseconds = canonical_milliseconds(t)
        if client_highlight_id is not None:
            validate_client_highlight_id(client_highlight_id)
        with self._exclusive_lock() as directory_fd:
            rows = self._read_rows(directory_fd)
            if client_highlight_id is not None:
                for row in rows:
                    if row.get("client_highlight_id") != client_highlight_id:
                        continue
                    if canonical_milliseconds(row["t"]) != milliseconds:
                        raise HighlightConflict(client_highlight_id)
                    return HighlightMutation(row=dict(row), mutated=False)
            existing_ids = {row["id"] for row in rows}
            row_id = self._new_server_id(existing_ids)
            row = {
                "id": row_id,
                "t": self._seconds(milliseconds),
                "ts": datetime.now().isoformat(timespec="seconds"),
            }
            if client_highlight_id is not None:
                row["client_highlight_id"] = client_highlight_id
            rows.append(row)
            self._write_rows(rows, directory_fd)
            return HighlightMutation(row=dict(row), mutated=True)

    def delete(self, highlight_id: str) -> HighlightMutation:
        imported = CLIENT_HIGHLIGHT_ID.fullmatch(highlight_id) is not None
        with self._exclusive_lock() as directory_fd:
            rows = self._read_rows(directory_fd)
            key = "client_highlight_id" if imported else "id"
            for index, row in enumerate(rows):
                if row.get(key) != highlight_id:
                    continue
                removed = rows.pop(index)
                self._write_rows(rows, directory_fd)
                return HighlightMutation(row=dict(removed), mutated=True)
            if imported:
                return HighlightMutation(row=None, mutated=False)
            raise HighlightNotFound(highlight_id)

    def update(
        self,
        client_highlight_id: str,
        *,
        expected_t: int | float | Decimal,
        t: int | float | Decimal,
    ) -> HighlightMutation:
        validate_client_highlight_id(client_highlight_id)
        expected_milliseconds = canonical_milliseconds(expected_t)
        target_milliseconds = canonical_milliseconds(t)
        with self._exclusive_lock() as directory_fd:
            rows = self._read_rows(directory_fd)
            for index, row in enumerate(rows):
                if row.get("client_highlight_id") != client_highlight_id:
                    continue
                current_milliseconds = canonical_milliseconds(row["t"])
                if current_milliseconds == target_milliseconds:
                    return HighlightMutation(row=dict(row), mutated=False)
                if current_milliseconds != expected_milliseconds:
                    raise HighlightConflict(client_highlight_id)
                updated = {**row, "t": self._seconds(target_milliseconds)}
                rows[index] = updated
                self._write_rows(rows, directory_fd)
                return HighlightMutation(row=dict(updated), mutated=True)
            raise HighlightNotFound(client_highlight_id)

    @contextmanager
    def _exclusive_lock(self):
        directory_fd = self._open_directory(create=True)
        assert directory_fd is not None
        try:
            lock_fd = self._open_lock_at(directory_fd)
        except BaseException:
            os.close(directory_fd)
            raise
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX)
            try:
                yield directory_fd
            finally:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
        finally:
            os.close(lock_fd)
            os.close(directory_fd)

    def _read_rows(
        self, directory_fd: int | None = None, *, require_stable_entry: bool = True
    ) -> list[dict]:
        owned_directory_fd = directory_fd is None
        if directory_fd is None:
            directory_fd = self._open_directory(create=False)
            if directory_fd is None:
                return []
        data_fd = None
        rows = []
        try:
            data_fd = self._open_regular_at(
                directory_fd,
                self.path.name,
                os.O_RDONLY,
                missing_ok=True,
                require_stable_entry=require_stable_entry,
            )
            if data_fd is None:
                return []
            with os.fdopen(data_fd, encoding="utf-8") as data_file:
                data_fd = None
                for line in data_file:
                    if not line.strip():
                        continue
                    row = json.loads(line)
                    self._validate_row(row)
                    rows.append(row)
        except HighlightPathError:
            raise
        except (OSError, UnicodeDecodeError, json.JSONDecodeError, TypeError, ValueError) as error:
            raise ValueError(f"malformed highlight file: {self.path}") from error
        finally:
            if data_fd is not None:
                os.close(data_fd)
            if owned_directory_fd:
                os.close(directory_fd)
        return rows

    @staticmethod
    def _validate_row(row) -> None:
        if not isinstance(row, dict) or not isinstance(row.get("id"), str) or "t" not in row:
            raise ValueError("invalid highlight row")
        timestamp = row["t"]
        if isinstance(timestamp, bool) or not isinstance(timestamp, (int, float)):
            raise ValueError("highlight time must be a JSON number")
        canonical_milliseconds(timestamp)
        client_id = row.get("client_highlight_id")
        if client_id is not None:
            if not isinstance(client_id, str):
                raise ValueError("invalid client highlight id")
            validate_client_highlight_id(client_id)

    def _write_rows(self, rows: list[dict], directory_fd: int) -> None:
        temporary = f".{self.path.name}.{uuid.uuid4().hex}"
        fd = self._open_regular_at(
            directory_fd,
            temporary,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL,
            mode=0o600,
        )
        assert fd is not None
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as output:
                fd = None
                for row in rows:
                    output.write(json.dumps(row, ensure_ascii=False) + "\n")
                output.flush()
                os.fsync(output.fileno())
            os.replace(
                temporary,
                self.path.name,
                src_dir_fd=directory_fd,
                dst_dir_fd=directory_fd,
            )
            os.fsync(directory_fd)
        except BaseException:
            if fd is not None:
                os.close(fd)
            with suppress(FileNotFoundError):
                os.unlink(temporary, dir_fd=directory_fd)
            raise

    def _open_directory(self, *, create: bool) -> int | None:
        if create:
            self.path.parent.mkdir(parents=True, exist_ok=True)
        flags = os.O_RDONLY | os.O_CLOEXEC | os.O_DIRECTORY | os.O_NOFOLLOW
        try:
            directory_fd = os.open(self.path.parent, flags)
        except FileNotFoundError:
            if not create:
                return None
            raise
        except OSError as error:
            raise HighlightPathError(
                f"highlight directory must not be a symlink: {self.path.parent}"
            ) from error
        if not stat.S_ISDIR(os.fstat(directory_fd).st_mode):
            os.close(directory_fd)
            raise HighlightPathError(f"highlight parent is not a directory: {self.path.parent}")
        return directory_fd

    def _open_lock_at(self, directory_fd: int) -> int:
        name = self.lock_path.name
        flags = os.O_RDWR | os.O_APPEND
        try:
            created = HighlightStore._open_regular_at(
                directory_fd,
                name,
                flags | os.O_CREAT | os.O_EXCL,
                mode=0o600,
            )
            assert created is not None
            return created
        except FileExistsError:
            existing = HighlightStore._open_regular_at(directory_fd, name, flags)
            assert existing is not None
            return existing

    @staticmethod
    def _open_regular_at(
        directory_fd: int,
        name: str,
        flags: int,
        *,
        mode: int = 0o600,
        missing_ok: bool = False,
        require_stable_entry: bool = True,
    ) -> int | None:
        safe_flags = flags | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK
        try:
            fd = os.open(name, safe_flags, mode, dir_fd=directory_fd)
        except FileExistsError:
            raise
        except FileNotFoundError:
            if missing_ok:
                return None
            raise
        except OSError as error:
            raise HighlightPathError(f"highlight file must not be a symlink: {name}") from error
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            os.close(fd)
            raise HighlightPathError(f"highlight file must be regular: {name}")
        if not require_stable_entry:
            return fd
        try:
            entry = os.stat(name, dir_fd=directory_fd, follow_symlinks=False)
        except OSError as error:
            os.close(fd)
            raise HighlightPathError(f"highlight file changed while opening: {name}") from error
        opened = os.fstat(fd)
        if (entry.st_dev, entry.st_ino) != (opened.st_dev, opened.st_ino):
            os.close(fd)
            raise HighlightPathError(f"highlight file changed while opening: {name}")
        return fd

    @staticmethod
    def _new_server_id(existing_ids: set[str]) -> str:
        while True:
            candidate = f"hl-{uuid.uuid4().hex[:8]}"
            if candidate not in existing_ids:
                return candidate

    @staticmethod
    def _seconds(milliseconds: int) -> float:
        return float(Decimal(milliseconds) / Decimal(1000))
