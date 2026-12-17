---
title: Local iOS app and Mac server
summary: Keep capture and local display in the native iOS app, with final processing on one local Mac server.
status: current
tags:
  - architecture
  - ios
  - server
decision: 1
date: 2026-08-15
decision_status: accepted
---

# Local iOS app and Mac server

## Context

Recording must continue when the server cannot be reached. Final processing needs the local server pipeline and its stored artifacts.

## Decision

Use a native iOS app for capture, local audio, cached display data, and delivery work. Use one local Mac FastAPI server for shared recording state and final processing.

## Reasons

This keeps capture available offline and keeps final audio processing on the configured local machine. The split also supports an offline local identifier that is changed to a server identifier after delivery.

## Consequences

- Benefit: Capture can continue without a server and final processing remains local. Operational cost: The user must set up and reach a Mac server, and the app and server keep separate stores.

## Rejected alternatives

- Do all live transcription on the iOS device. The implementation instead supports both on-device live work and a Mac-server live session, so on-device-only behavior is not the selected system boundary.
- Require an online recording identifier before capture. The offline local-identifier handoff is implemented, so online-only capture is not selected.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Data flow](../architecture/data-flow.md)
- [Trust and privacy](../architecture/trust-and-privacy.md)
- [Recording lifecycle](../concepts/recording-lifecycle.md)
- [Offline synchronization](../concepts/offline-sync.md)
- [iOS app architecture](../app/architecture.md)
- [iOS recording and live transcription](../app/recording-and-live-transcription.md)
- [Server architecture](../server/architecture.md)

## Evidence

- [App composition](../../ios/Limitlesser/AppModel.swift) and [recording coordinator](../../ios/Limitlesser/Recording/RecordingCoordinator.swift) show native capture and local state.
- [Sync engine](../../ios/Limitlesser/Store/SyncEngine.swift), [server application](../../server/src/limitlesser/api/app.py), and [pipeline](../../server/src/limitlesser/pipeline.py) show the handoff and server processing.
