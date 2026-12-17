---
title: Offline synchronization
summary: The local mirror, durable ordered outbox, and convergence with the Mac server.
status: current
tags:
  - concept
  - sync
  - offline
---

# Offline synchronization

## Behavior

**Current:** The app keeps a local persistent mirror of recordings and cached timelines. It runs a sync cycle about every ten seconds and when queued work is added.

**Current:** The durable outbox sends ordinary recording work in order: create, audio, live transcript, finish, then edits and highlights. A local recording can be created offline. When creation succeeds, the app changes its local identifier and queued work to the server identifier, including linked Pendant evidence.

**Current:** The app probes configured server addresses in order. It normally prefers the local-network address, uses a reachable fallback such as Tailscale when needed, and returns to the preferred address when it becomes healthy again.

**Current:** Audio upload is resumable. The app sends chunks and resumes from the server's accepted byte count. The server is authoritative for the library and recording timeline.

**Current:** WebSocket events are refresh hints. The app does not merge event payloads into data; it refreshes the relevant library and timeline instead.

## Failure and recovery

**Current:** Failed upload work remains durable and is retried by later sync cycles. The app can also request an immediate new sync pass for selected recordings that still have queued work. Server-side edits resolve as the last saved value for the same field when the timeline overlay is assembled.

**Current:** After a successful remote library refresh, the app prunes non-local mirror rows that are absent from the active server's list. This also removes a stale mirror after a remote deletion. Mirrors of other configured servers remain hidden while another server is active.

**Limit:** This remote-list pruning does not complete a failed delete request for a server-backed recording. That deletion must succeed remotely before the app removes its local row.

**Limit:** A queued change is not shared until a server accepts it. A local view can therefore be newer or older than server data during an outage.

**Current:** Pendant-imported recordings carry retained source evidence through
the local outbox. Page deletion is not ordinary synchronization; it is the
separate verified cleanup path.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Server API and events](../server/api-and-events.md)
- [Data flow](../architecture/data-flow.md)
- [Trust and privacy](../architecture/trust-and-privacy.md)
- [Recording lifecycle](recording-lifecycle.md)
- [Timeline and edits](timeline-and-edits.md)
- [Highlights](highlights.md)
- [iOS offline synchronization and storage](../app/offline-sync-and-storage.md)
- [iOS app architecture](../app/architecture.md)
- [Pendant import, recovery, and cleanup](../pendant/import-recovery-and-cleanup.md)
- [ADR 0001: Local iOS app and Mac server](../decisions/0001-local-ios-app-and-mac-server.md)
- [ADR 0003: Local mirror and durable outbox](../decisions/0003-local-mirror-and-durable-outbox.md)
- [ADR 0007: Events are refresh hints](../decisions/0007-events-are-refresh-hints.md)
- [ADR 0013: Stable timestamp highlights](../decisions/0013-stable-timestamp-highlights.md)
- [ADR 0017: Separate import from cleanup](../decisions/0017-separate-import-from-cleanup.md)
- [ADR 0019: Versioned Pendant grouping](../decisions/0019-versioned-pendant-grouping.md)

## Source map

- [Sync engine](../../ios/Limitlesser/Store/SyncEngine.swift)
- [Local entities](../../ios/Limitlesser/Store/Entities.swift)
- [Server connection settings](../../ios/Limitlesser/Config/ServerConfig.swift)
- [Recording API](../../server/src/limitlesser/api/recordings.py)
