---
title: System overview
summary: Responsibilities of the iOS app, local Mac server, and optional Pendant.
status: current
tags:
  - architecture
  - ios
  - server
  - pendant
---

# System overview

## Purpose

Limitlesser has a native iOS app and a server that runs on a Mac. A Pendant can optionally capture recordings for later import. The app discovers or is configured with a server on the local network.

## Behavior

**Current:** The app records microphone audio into a local M4A file. That local audio is the authoritative audio copy while recording and before upload completes.

**Current:** The Mac server stores recordings, accepts uploads, runs final transcription and generated-content work, and returns a timeline for the app to display. The server owns the shared recording state after upload.

**Current:** The app keeps a local mirror of library rows, timelines, queued work, and Pendant recovery evidence. It can show saved timeline data while the server cannot be reached.

**Current:** A Pendant import first writes a durable local capture bundle. The bundle and its verification evidence are the recovery evidence for data copied from the Pendant. Audio is only registered for upload after the local copy is processed.

## Important rules

- Audio capture is separate from live transcription. A live-text failure does not stop audio capture.
- The app is the display owner. It assembles cached and server timeline data for the user.
- The server processing queue owns dependency order and recording completion status.
- Pendant copying is non-destructive. Import does not acknowledge or delete Pendant pages.

## Limits and unknowns

**Limit:** The server is a local service, not a hosted account service.

**Limit:** A failed durable local app store falls back to in-memory storage. Pendant import is unavailable in that state because it needs durable local evidence.

## Related pages

- [Data flow](data-flow.md)
- [Trust and privacy](trust-and-privacy.md)
- [Recording lifecycle](../concepts/recording-lifecycle.md)
- [Identity](../concepts/identity.md)
- [Offline synchronization](../concepts/offline-sync.md)
- [ADR 0001: Local iOS app and Mac server](../decisions/0001-local-ios-app-and-mac-server.md)
- [ADR 0015: Single owner and capability-scoped BLE](../decisions/0015-single-owner-capability-scoped-ble.md)

## Source map

- [Project entry point](../../README.md)
- [App composition](../../ios/Limitlesser/AppModel.swift)
- [Recording coordinator](../../ios/Limitlesser/Recording/RecordingCoordinator.swift)
- [Sync engine](../../ios/Limitlesser/Store/SyncEngine.swift)
- [Server application](../../server/src/limitlesser/api/app.py)
- [Pipeline](../../server/src/limitlesser/pipeline.py)
- [Pendant import coordinator](../../ios/Limitlesser/Pendant/PendantImportCoordinator.swift)
- [Non-destructive Pendant importer](../../Packages/PendantRecovery/Sources/PendantBLE/NonDestructivePendantImporter.swift)
