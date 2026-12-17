---
title: Server recording lifecycle
summary: Server-side creation, audio intake, final processing, and removal of a recording.
status: current
tags:
  - server
  - recording
  - lifecycle
---

# Server recording lifecycle

## Purpose

This page describes the server half of the shared [recording lifecycle](../concepts/recording-lifecycle.md).

## Behavior

**Current:** Creating a recording with a client recording identifier is idempotent for the same owner. Repeating the request returns the existing record. The same identifier owned by somebody else conflicts. The server writes a metadata file and creates the recording directory.

**Current:** Audio upload accepts an integer byte offset. It serializes uploads for one recording. An offset beyond the stored length is rejected. At an accepted offset, the server seeks, writes the request body, and truncates the file after the new end. A completed Ogg upload, or non-MP4 bytes placed in the M4A slot, is normalized to canonical AAC/M4A before final work is queued.

**Current:** A completed upload performs normalization when needed, then may queue final processing. `/finish` queues live work and either queues processing when the canonical M4A path exists or sets the recording to `awaiting_audio`.

**Current:** Finished uploaded live segments are appended to their engine's live-text file. They can drive preliminary work before final audio processing. The session WebSocket is a live bridge; the app also has an offline handoff of create, audio, live text, and finish requests.

**Current:** A `pause` frame flushes the Mac live engine’s pending text and ends the socket with a `stopped` acknowledgement. The recording remains open. On resume, the app sends a new `start` frame for the same recording with a zero-based `part` number and the previous audio duration in `offset_s`. The server uses these to keep segment IDs distinct and timestamps continuous across connections.

**Current:** Deleting a recording deletes its database row and jobs, then removes its recording directory.

## Important rules

**Limit:** Byte-offset resume is a delivery mechanism, not a digest or integrity protocol. It does not prove that the bytes at an already accepted offset are the same bytes as a previous request.

**Limit:** `/finish` only checks whether the canonical M4A path exists. It does not share the upload lock and does not prove that upload completion or normalization finished. A partial or concurrent upload can therefore make `/finish` enqueue final work too early.

**Limit:** Deletion does not cancel or lock an already-running stage. A stage that already has its paths and starts writing can race with directory removal. Do not treat a successful delete response as a guarantee that no in-flight worker will touch that path afterwards.

**Current:** The recording status is calculated from jobs after processing is queued. It can be `recording`, `awaiting_audio`, `processing`, `ready`, or `error`.

## Failure and recovery

**Current:** Invalid or undecodable completed audio returns an error rather than entering final processing. A gap request returns a range error.

**Current:** If a phone stops before audio arrives, later complete upload can move the record from `awaiting_audio` to processing without another finish request.

**Limit:** The server accepts Pendant-related recording and highlight handoff only through the same normal recording and highlight APIs. It does not expose a separate Pendant transport endpoint.

## Related pages

- [Pipeline and jobs](pipeline-and-jobs.md)
- [Storage and artifacts](storage-and-artifacts.md)
- [Offline synchronization](../concepts/offline-sync.md)
- [iOS recording and live transcription](../app/recording-and-live-transcription.md)
- [ADR 0002: Captured audio is authoritative](../decisions/0002-captured-audio-is-authoritative.md)
- [ADR 0003: Local mirror and durable outbox](../decisions/0003-local-mirror-and-durable-outbox.md)
- [ADR 0004: SQLite control and file artifacts](../decisions/0004-sqlite-control-and-file-artifacts.md)
- [ADR 0005: Persistent dependency-aware jobs](../decisions/0005-persistent-dependency-aware-jobs.md)
- [ADR 0014: Normalize completed audio](../decisions/0014-normalize-completed-audio.md)

## Source map

- [Recording API](../../server/src/limitlesser/api/recordings.py)
- [Pipeline lifecycle methods](../../server/src/limitlesser/pipeline.py)
- [Audio normalization](../../server/src/limitlesser/audio.py)
- [Upload concurrency tests](../../server/tests/test_audio_upload_concurrency.py)
