---
title: Data flow
summary: How recordings and Pendant imports become visible timelines.
status: current
tags:
  - architecture
  - data-flow
  - recording
---

# Data flow

## Behavior

An ordinary recording starts with local audio capture. If the server is reachable, the app creates a server recording and can send audio-derived live transcript updates over a server-backed recording session connection. When recording stops, the app saves the local M4A file and queues audio and completion work.

If the server is unavailable, the app uses a local recording identifier. It preserves audio and any finished live segments in its durable outbox. When a server becomes reachable, it creates the server record, changes the local identifier to the server identifier, uploads the audio in resumable chunks, then finishes the recording.

The server starts final processing after completed audio arrives. It builds a final transcript, speaker turns, a merged transcript, generated content, and a timeline response. The app refreshes its local mirror after queued work or server events and can cache the detailed timeline.

A Pendant import copies device pages into a local capture bundle, restores normal device mode, verifies the bundle, extracts recordings, writes local audio, and queues each recording for the same upload path.

```mermaid
flowchart LR
  A[App microphone or Pendant] --> B[Local audio or capture bundle]
  B --> C[Durable app outbox]
  C --> D[Mac server recording and audio]
  D --> E[Processing artifacts]
  E --> F[Server timeline]
  F --> G[Cached app timeline]
```

## Failure and recovery

**Current:** An audio upload can resume from the number of bytes already stored by the server. The app retains queued work until it succeeds or is deliberately removed.

**Current:** Server events cause refreshes. They are not a complete history, so the app also performs regular refreshes and refetches.

**Limit:** The visible local cache can be older than the server until a refresh succeeds.

## Related pages

- [System overview](system-overview.md)
- [Recording lifecycle](../concepts/recording-lifecycle.md)
- [Processing pipeline](../concepts/processing-pipeline.md)
- [Offline synchronization](../concepts/offline-sync.md)
- [ADR 0001: Local iOS app and Mac server](../decisions/0001-local-ios-app-and-mac-server.md)
- [ADR 0002: Captured audio is authoritative](../decisions/0002-captured-audio-is-authoritative.md)
- [ADR 0003: Local mirror and durable outbox](../decisions/0003-local-mirror-and-durable-outbox.md)
- [ADR 0007: Events are refresh hints](../decisions/0007-events-are-refresh-hints.md)
- [ADR 0016: Durable capture before interpretation](../decisions/0016-durable-capture-before-interpretation.md)
- [ADR 0017: Separate import from cleanup](../decisions/0017-separate-import-from-cleanup.md)
- [ADR 0019: Versioned Pendant grouping](../decisions/0019-versioned-pendant-grouping.md)

## Source map

- [Recording coordinator](../../ios/Limitlesser/Recording/RecordingCoordinator.swift)
- [Sync engine](../../ios/Limitlesser/Store/SyncEngine.swift)
- [Recording API](../../server/src/limitlesser/api/recordings.py)
- [Pipeline](../../server/src/limitlesser/pipeline.py)
- [Pendant capture session](../../ios/Limitlesser/Pendant/PendantCaptureSession.swift)
- [Bundle verification](../../Packages/PendantRecovery/Sources/PendantCapture/BundleVerifier.swift)
