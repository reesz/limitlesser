---
title: Recording lifecycle
summary: How one recording moves from capture to ready content or deletion.
status: current
tags:
  - concept
  - recording
  - lifecycle
---

# Recording lifecycle

## Purpose

A recording is one audio session and its related text, generated content, and user changes.

## Behavior

**Current:** The app creates a local audio file when recording starts. When possible, it also creates a server recording. A recording can therefore begin with a local identifier and later receive its server identifier.

**Current:** Stopping records local audio, queues unfinished network work, and marks the server record as awaiting audio when no completed upload exists. Completed audio starts processing. A record becomes ready when all queued processing stages finish; a terminal stage failure makes it an error.

**Current:** The normal app can request regeneration of generated content. That creates new user-requested generation work while user edits remain overlay records. The normal app can cancel only that user-requested generation work, not the initial processing pipeline.

**Current:** A local-only recording can be deleted from local storage. A server-backed recording is removed from local storage only after its remote delete request succeeds, or the server confirms that it is already absent. Its server files are removed with the server record.

## Important rules

**Current:** Local audio is authoritative for capture and upload. Live text is provisional and must not replace the audio record.

**Current:** Files below the server recording directory are removed with the recording; copied Pendant data has separate recovery and cleanup rules.

**Current:** A Pendant import copies recovery evidence before it creates ordinary
recordings. Import does not delete Pendant pages; its separate cleanup phase
has its own authorization and confirmation rules.

## Failure and recovery

**Current:** A recording can remain locally queued while the server is unavailable. Audio smaller than the app's minimum upload threshold is not uploaded.

**Limit:** A failed remote delete leaves a server-backed recording in the local mirror. The user must retry the deletion after the server can accept it; the app does not queue a server-backed delete in the ordinary outbox.

**Limit:** A ready library row does not guarantee that its detailed timeline is currently available from the server; the app may use a cache or show an unavailable state.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Server recording lifecycle](../server/recording-lifecycle.md)
- [Data flow](../architecture/data-flow.md)
- [Transcripts](transcripts.md)
- [Processing pipeline](processing-pipeline.md)
- [Offline synchronization](offline-sync.md)
- [iOS recording and live transcription](../app/recording-and-live-transcription.md)
- [iOS offline synchronization and storage](../app/offline-sync-and-storage.md)
- [Pendant import, recovery, and cleanup](../pendant/import-recovery-and-cleanup.md)
- [ADR 0001: Local iOS app and Mac server](../decisions/0001-local-ios-app-and-mac-server.md)
- [ADR 0002: Captured audio is authoritative](../decisions/0002-captured-audio-is-authoritative.md)
- [ADR 0003: Local mirror and durable outbox](../decisions/0003-local-mirror-and-durable-outbox.md)
- [ADR 0014: Normalize completed audio](../decisions/0014-normalize-completed-audio.md)
- [ADR 0016: Durable capture before interpretation](../decisions/0016-durable-capture-before-interpretation.md)
- [ADR 0017: Separate import from cleanup](../decisions/0017-separate-import-from-cleanup.md)
- [ADR 0019: Versioned Pendant grouping](../decisions/0019-versioned-pendant-grouping.md)

## Source map

- [Recording coordinator](../../ios/Limitlesser/Recording/RecordingCoordinator.swift)
- [Sync engine](../../ios/Limitlesser/Store/SyncEngine.swift)
- [Pipeline](../../server/src/limitlesser/pipeline.py)
- [Recording API](../../server/src/limitlesser/api/recordings.py)
