---
title: iOS offline synchronization and storage
summary: SwiftData mirror entities, durable queued work, guarded refreshes, resumable uploads, and local file locations.
status: current
tags:
  - ios
  - sync
  - storage
---

# iOS offline synchronization and storage

## Purpose

The app stores enough local state to display a mirror and retry normal recording delivery after network loss.

## Behavior

**Current:** SwiftData stores recording rows, cached timelines, durable outbox items, and Pendant recovery entities. Recording rows carry server scope, local-audio path, upload progress, and cached detail. The outbox stores create, audio, live text, finish, edits, and highlights.

**Current:** The sync loop runs about every ten seconds and whenever new work requests a pass. It probes ordered server addresses, reconnects events after host changes, drains the outbox, then refreshes the library.

**Current:** For ordinary recording work, the outbox order is create, audio, live text, finish, edits, then highlights. A failed recording item blocks later ordinary items for that recording until a later cycle retries it. Upload progress and failures remain locally visible.

**Current:** Audio uploads resume from the server-confirmed byte count and use 4 MiB chunks. A local recording is remapped to its server identifier after creation; queued work and linked Pendant evidence move with it.

**Current:** The generated-output language is captured into recording-create work. Legacy queued work without a valid value resolves and stores it before the request, so a settings change cannot alter a later retry for that recording.

**Current:** Events are hints. An event triggers library and timeline refresh rather than merging the event payload into local data. The event socket is recreated when the active server changes.

## Important rules

**Current:** Mirror rows are server scoped. A completed list or timeline request writes only if its captured server key and base URL still match the active configuration. A timeline response also needs the latest request number for that server and recording; the app assigns a new number when it starts a timeline request and discards an older response. These guards prevent stale cross-server writes.

**Current:** A successful library refresh prunes stale non-local rows for the active server. It preserves other-server mirrors while they are inactive.

**Current:** A local-only recording can be deleted without a server. A server-backed deletion calls the server first and removes local state only after remote success or a remote not-found response.

## Failure and recovery

**Current:** Failed upload and edit work stays in the durable outbox for later cycles. A user can request a new sync pass for selected pending uploads.

**Limit:** Server-backed recording deletion is not queued offline. If its remote delete fails, the local row remains and the user must retry.

**Limit:** Cached detail can be older than the server until a successful refresh replaces it.

**Current:** Local audio files are under the app Application Support `Recordings` directory. SwiftData uses its application container store. Pendant capture bundles and related sidecars use separate app recovery locations and rules.

## Related pages

- [Offline synchronization](../concepts/offline-sync.md)
- [Recording lifecycle](../concepts/recording-lifecycle.md)
- [Languages](../concepts/languages.md)
- [Highlights](../concepts/highlights.md)
- [App architecture](architecture.md)
- [ADR 0003: Local mirror and durable outbox](../decisions/0003-local-mirror-and-durable-outbox.md)
- [ADR 0007: Events are refresh hints](../decisions/0007-events-are-refresh-hints.md)
- [ADR 0013: Stable timestamp highlights](../decisions/0013-stable-timestamp-highlights.md)

## Source map

- [Sync engine](../../ios/Limitlesser/Store/SyncEngine.swift)
- [Local entities and storage locations](../../ios/Limitlesser/Store/Entities.swift)
- [Server configuration and server key](../../ios/Limitlesser/Config/ServerConfig.swift)
- [HTTP API client and resumable upload](../../ios/Limitlesser/Networking/APIClient.swift)
- [Events socket](../../ios/Limitlesser/Networking/EventsSocket.swift)
