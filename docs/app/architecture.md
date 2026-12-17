---
title: iOS app architecture
summary: App composition, startup order, persistent storage, and boundaries between interface, recording, networking, and sync.
status: current
tags:
  - ios
  - architecture
  - storage
---

# iOS app architecture

## Purpose

The app is the local capture and display client. It keeps local evidence needed to upload and show recordings. The Mac server processes completed audio and publishes the current timeline.

## Behavior

**Current:** One app model creates and owns settings, network clients, discovery, permissions, local storage, synchronization, Pendant recovery coordinators, local speaker photos, and the recorder.

**Current:** The recorder lives for the app lifetime. Minimizing the recording screen leaves an active recording available through the mini recorder bar. Closing a paused recording leaves a draft in the library. A Live Activity can show elapsed time, working title, and preliminary chapter count during capture.

**Current:** The app declares audio and Bluetooth-central background modes. The widget extension supplies the recording Live Activity.

**Current:** Startup starts Bonjour discovery, refreshes permission state, and starts synchronization. It then resumes pending Pendant highlight backfill; checks durable import state so the interface can offer a later resume; runs highlight backfill again; resumes grouping repair; resumes pending cleanup; and starts eligible automatic cleanup. It does not start a Pendant import by itself.

**Current:** The shared SwiftData container lets interface lists observe saved data while synchronization writes it, so saved changes reach the interface immediately.

**Current:** The app first attempts a durable SwiftData store. If this fails, it uses an in-memory store. Pendant import is disabled in that fallback because it needs durable local evidence.

**Current:** The main interface is a library split view. Views own presentation and user input. Coordinators own recording, playback, and device workflows. Network clients issue HTTP and WebSocket requests. The sync engine owns durable outbox work and mirror refreshes. SwiftData entities store local state.

## Failure and recovery

**Current:** Capture failure stops the attempted recording and deletes a just-created remote row when possible. Failure of live transcription does not stop audio capture.

**Limit:** Paused recordings persist across launches. Audio captured since the last saved pause may be lost if the app is force-quit during recording.

**Limit:** The in-memory fallback can show the interface but cannot preserve queued work across relaunch.

## Related pages

- [Recording lifecycle](../concepts/recording-lifecycle.md)
- [Offline synchronization](../concepts/offline-sync.md)
- [Recording and live transcription](recording-and-live-transcription.md)
- [Offline sync and storage](offline-sync-and-storage.md)
- [Development, testing, and release](development-testing-and-release.md)
- [ADR 0001: Local iOS app and Mac server](../decisions/0001-local-ios-app-and-mac-server.md)

## Source map

- [App entry and root view](../../ios/Limitlesser/LimitlesserApp.swift)
- [Composition and startup](../../ios/Limitlesser/AppModel.swift)
- [Local entities and store support](../../ios/Limitlesser/Store/Entities.swift)
- [Server data transfer objects](../../ios/Limitlesser/Models/DTOs.swift)
- [Recorder](../../ios/Limitlesser/Recording/RecordingCoordinator.swift)
- [Sync engine](../../ios/Limitlesser/Store/SyncEngine.swift)
- [Library interface](../../ios/Limitlesser/UI/LibraryView.swift)
