"""Process-safe highlight persistence contracts."""

import json
import multiprocessing
import os
import threading
from pathlib import Path

import pytest

from limitlesser.highlights import (
    HighlightConflict,
    HighlightNotFound,
    HighlightStore,
    canonical_milliseconds,
)

CLIENT_A = "ph-" + "a" * 64
CLIENT_B = "ph-" + "b" * 64


def _create_worker(path: str, barrier, queue, client_id: str, t: float) -> None:
    store = HighlightStore(Path(path))
    barrier.wait()
    try:
        result = store.create(t, client_highlight_id=client_id)
        queue.put((result.row, result.mutated))
    except BaseException as error:  # pragma: no cover - asserted in parent
        queue.put((type(error).__name__, str(error)))


def _delete_worker(path: str, barrier, queue, client_id: str) -> None:
    store = HighlightStore(Path(path))
    barrier.wait()
    try:
        result = store.delete(client_id)
        queue.put((result.row, result.mutated))
    except BaseException as error:  # pragma: no cover - asserted in parent
        queue.put((type(error).__name__, str(error)))


def _update_worker(
    path: str,
    barrier,
    queue,
    client_id: str,
    expected_t: float,
    target_t: float,
) -> None:
    store = HighlightStore(Path(path))
    barrier.wait()
    try:
        result = store.update(client_id, expected_t=expected_t, t=target_t)
        queue.put(("ok", result.row, result.mutated))
    except HighlightConflict:
        queue.put(("conflict", target_t))
    except BaseException as error:  # pragma: no cover - asserted in parent
        queue.put((type(error).__name__, str(error)))


def _run_creates(path: Path, client_id: str, t: float, count: int = 2) -> list:
    context = multiprocessing.get_context("spawn")
    barrier = context.Barrier(count)
    queue = context.Queue()
    processes = [
        context.Process(target=_create_worker, args=(str(path), barrier, queue, client_id, t))
        for _ in range(count)
    ]
    for process in processes:
        process.start()
    results = [queue.get(timeout=10) for _ in processes]
    for process in processes:
        process.join(timeout=10)
        assert process.exitcode == 0
    return results


def test_decodes_legacy_rows_without_client_id(tmp_path: Path) -> None:
    path = tmp_path / "highlights.jsonl"
    path.write_text('{"id":"hl-old","t":1.25,"ts":"2025-01-01T00:00:00"}\n')

    assert HighlightStore(path).list() == [{"id": "hl-old", "t": 1.25, "ts": "2025-01-01T00:00:00"}]


@pytest.mark.parametrize(
    ("seconds", "milliseconds"),
    [(0.0005, 1), (0.0015, 2), (1.2345, 1235), (2.6755, 2676)],
)
def test_canonical_milliseconds_uses_decimal_half_up(seconds: float, milliseconds: int) -> None:
    assert canonical_milliseconds(seconds) == milliseconds


def test_manual_duplicate_creates_distinct_random_server_ids(tmp_path: Path) -> None:
    store = HighlightStore(tmp_path / "highlights.jsonl")

    first = store.create(1.2345)
    second = store.create(1.2345)

    assert first.mutated and second.mutated
    assert first.row["id"].startswith("hl-")
    assert second.row["id"].startswith("hl-")
    assert first.row["id"] != second.row["id"]
    assert [row["t"] for row in store.list()] == [1.235, 1.235]
    assert all("client_highlight_id" not in row for row in store.list())


def test_imported_create_retry_and_conflict(tmp_path: Path) -> None:
    store = HighlightStore(tmp_path / "highlights.jsonl")

    created = store.create(4.0004, client_highlight_id=CLIENT_A)
    retried = store.create(4.0, client_highlight_id=CLIENT_A)

    assert created.mutated is True
    assert retried.mutated is False
    assert retried.row == created.row
    assert created.row["client_highlight_id"] == CLIENT_A
    assert len(store.list()) == 1
    with pytest.raises(HighlightConflict):
        store.create(4.001, client_highlight_id=CLIENT_A)
    assert store.list() == [created.row]


def test_imported_delete_is_idempotent_but_legacy_missing_delete_is_not(tmp_path: Path) -> None:
    store = HighlightStore(tmp_path / "highlights.jsonl")
    imported = store.create(2, client_highlight_id=CLIENT_A).row
    manual = store.create(3).row

    first = store.delete(CLIENT_A)
    repeated = store.delete(CLIENT_A)

    assert first.mutated is True and first.row == imported
    assert repeated.mutated is False and repeated.row is None
    assert store.list() == [manual]
    with pytest.raises(HighlightNotFound):
        store.delete("hl-missing")


def test_update_is_idempotent_and_rejects_stale_expected_time(tmp_path: Path) -> None:
    store = HighlightStore(tmp_path / "highlights.jsonl")
    original = store.create(1, client_highlight_id=CLIENT_A).row

    updated = store.update(CLIENT_A, expected_t=1, t=2.0004)
    retried = store.update(CLIENT_A, expected_t=1, t=2)

    assert updated.mutated is True
    assert updated.row == {**original, "t": 2.0}
    assert retried.mutated is False and retried.row == updated.row
    with pytest.raises(HighlightConflict):
        store.update(CLIENT_A, expected_t=1, t=3)
    with pytest.raises(HighlightNotFound):
        store.update(CLIENT_B, expected_t=1, t=2)


def test_mutations_fail_closed_on_malformed_existing_jsonl(tmp_path: Path) -> None:
    path = tmp_path / "highlights.jsonl"
    original = b'{"id":"hl-ok","t":1}\nnot-json\n'
    path.write_bytes(original)
    store = HighlightStore(path)

    for mutation in (
        lambda: store.create(2),
        lambda: store.delete("hl-ok"),
        lambda: store.update(CLIENT_A, expected_t=1, t=2),
    ):
        with pytest.raises(ValueError, match="malformed highlight file"):
            mutation()
        assert path.read_bytes() == original


@pytest.mark.parametrize("invalid_t", ["1.25", True, False, None])
def test_known_timestamp_must_be_a_json_number(tmp_path: Path, invalid_t) -> None:
    path = tmp_path / "highlights.jsonl"
    original = (json.dumps({"id": "hl-invalid", "t": invalid_t}) + "\n").encode()
    path.write_bytes(original)
    store = HighlightStore(path)

    with pytest.raises(ValueError, match="malformed highlight file"):
        store.list()
    with pytest.raises(ValueError, match="malformed highlight file"):
        store.create(2)
    assert path.read_bytes() == original


def test_data_file_symlink_fails_closed_without_reading_or_replacing_target(tmp_path: Path) -> None:
    outside = tmp_path / "outside.jsonl"
    original = b'{"id":"hl-outside","t":1}\n'
    outside.write_bytes(original)
    path = tmp_path / "highlights.jsonl"
    path.symlink_to(outside)
    store = HighlightStore(path)

    with pytest.raises(ValueError, match="symlink"):
        store.list()
    with pytest.raises(ValueError, match="symlink"):
        store.create(2)
    assert path.is_symlink()
    assert outside.read_bytes() == original


def test_lock_file_symlink_fails_closed_without_mutating_data(tmp_path: Path) -> None:
    path = tmp_path / "highlights.jsonl"
    original = b'{"id":"hl-old","t":1}\n'
    path.write_bytes(original)
    lock_path = tmp_path / ".highlights.jsonl.lock"
    lock_path.symlink_to(path)

    with pytest.raises(ValueError, match="symlink"):
        HighlightStore(path, lock_path).create(2)
    assert lock_path.is_symlink()
    assert path.read_bytes() == original


def test_lock_file_must_be_a_regular_sibling_of_data_file(tmp_path: Path) -> None:
    path = tmp_path / "recording" / "highlights.jsonl"
    outside_lock = tmp_path / ".highlights.jsonl.lock"

    with pytest.raises(ValueError, match="sibling"):
        HighlightStore(path, outside_lock).create(2)
    assert not path.exists()
    assert not outside_lock.exists()


def test_lock_file_must_be_distinct_from_data_file(tmp_path: Path) -> None:
    path = tmp_path / "highlights.jsonl"
    original = b'{"id":"hl-old","t":1}\n'
    path.write_bytes(original)

    with pytest.raises(ValueError, match="distinct sibling"):
        HighlightStore(path, path).create(2)
    assert path.read_bytes() == original


def test_list_accepts_open_regular_snapshot_replaced_by_concurrent_writer(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    path = tmp_path / "highlights.jsonl"
    store = HighlightStore(path)
    store.create(1, client_highlight_id=CLIENT_A)
    reader_opened = threading.Event()
    writer_replaced = threading.Event()
    original_open = os.open
    original_replace = os.replace
    rows = []
    errors = []

    def coordinated_open(name, flags, mode=0o777, *, dir_fd=None):
        fd = original_open(name, flags, mode, dir_fd=dir_fd)
        if threading.current_thread().name == "highlight-reader" and name == path.name:
            reader_opened.set()
            if not writer_replaced.wait(timeout=2):
                os.close(fd)
                raise TimeoutError("writer did not replace the opened snapshot")
        return fd

    def coordinated_replace(source, destination, **kwargs):
        original_replace(source, destination, **kwargs)
        writer_replaced.set()

    monkeypatch.setattr("limitlesser.highlights.os.open", coordinated_open)
    monkeypatch.setattr("limitlesser.highlights.os.replace", coordinated_replace)

    def read_snapshot() -> None:
        try:
            rows.extend(store.list())
        except BaseException as error:  # pragma: no cover - asserted in parent
            errors.append(error)

    def replace_snapshot() -> None:
        try:
            store.update(CLIENT_A, expected_t=1, t=2)
        except BaseException as error:  # pragma: no cover - asserted in parent
            errors.append(error)

    reader = threading.Thread(target=read_snapshot, name="highlight-reader")
    reader.start()
    assert reader_opened.wait(timeout=1)
    writer = threading.Thread(target=replace_snapshot, name="highlight-writer")
    writer.start()
    reader.join(timeout=3)
    writer.join(timeout=3)

    assert not reader.is_alive() and not writer.is_alive()
    assert errors == []
    assert [row["t"] for row in rows] == [1.0]
    assert [row["t"] for row in store.list()] == [2.0]


def test_mutations_preserve_unrelated_rows_and_fields(tmp_path: Path) -> None:
    path = tmp_path / "highlights.jsonl"
    unrelated = {"id": "hl-old", "t": 9.5, "ts": "old", "future": {"kept": True}}
    path.write_text(json.dumps(unrelated) + "\n")
    store = HighlightStore(path)

    store.create(1, client_highlight_id=CLIENT_A)
    store.update(CLIENT_A, expected_t=1, t=2)
    store.delete(CLIENT_A)

    assert store.list() == [unrelated]


def test_pre_replace_failure_leaves_original_and_removes_temporary_file(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    path = tmp_path / "highlights.jsonl"
    path.write_text('{"id":"hl-old","t":1,"ts":"old"}\n')
    original = path.read_bytes()

    def fail_replace(source, destination, **kwargs) -> None:
        raise OSError("simulated pre-replace failure")

    monkeypatch.setattr("limitlesser.highlights.os.replace", fail_replace)

    with pytest.raises(OSError, match="simulated pre-replace failure"):
        HighlightStore(path).create(2)
    assert path.read_bytes() == original
    assert sorted(item.name for item in tmp_path.iterdir()) == [
        ".highlights.jsonl.lock",
        "highlights.jsonl",
    ]


def test_identical_concurrent_creates_yield_one_row_and_one_server_id(tmp_path: Path) -> None:
    path = tmp_path / "highlights.jsonl"

    results = _run_creates(path, CLIENT_A, 1.2345)

    assert all(not isinstance(result[0], str) for result in results), results
    assert {row["id"] for row, _mutated in results} == {HighlightStore(path).list()[0]["id"]}
    assert sorted(mutated for _row, mutated in results) == [False, True]
    assert len(HighlightStore(path).list()) == 1


def test_concurrent_create_delete_preserves_unrelated_rows(tmp_path: Path) -> None:
    path = tmp_path / "highlights.jsonl"
    store = HighlightStore(path)
    unrelated = store.create(7).row
    store.create(2, client_highlight_id=CLIENT_A)
    context = multiprocessing.get_context("spawn")
    barrier = context.Barrier(2)
    queue = context.Queue()
    create = context.Process(target=_create_worker, args=(str(path), barrier, queue, CLIENT_B, 3))
    delete = context.Process(target=_delete_worker, args=(str(path), barrier, queue, CLIENT_A))

    create.start()
    delete.start()
    results = [queue.get(timeout=10), queue.get(timeout=10)]
    create.join(timeout=10)
    delete.join(timeout=10)

    assert create.exitcode == delete.exitcode == 0
    assert all(not isinstance(result[0], str) for result in results)
    rows = store.list()
    assert unrelated in rows
    assert {row.get("client_highlight_id") for row in rows} == {None, CLIENT_B}


def test_competing_expected_value_updates_have_one_winner(tmp_path: Path) -> None:
    path = tmp_path / "highlights.jsonl"
    store = HighlightStore(path)
    store.create(1, client_highlight_id=CLIENT_A)
    context = multiprocessing.get_context("spawn")
    barrier = context.Barrier(2)
    queue = context.Queue()
    processes = [
        context.Process(
            target=_update_worker,
            args=(str(path), barrier, queue, CLIENT_A, 1, target),
        )
        for target in (2, 3)
    ]

    for process in processes:
        process.start()
    results = [queue.get(timeout=10), queue.get(timeout=10)]
    for process in processes:
        process.join(timeout=10)
        assert process.exitcode == 0

    assert sorted(result[0] for result in results) == ["conflict", "ok"]
    assert store.list()[0]["t"] in (2.0, 3.0)
