---
title: Local mirror and durable outbox
summary: Keep a persistent app mirror and ordered delivery work, including local-to-server identifier remapping.
status: current
tags:
  - sync
  - offline
  - storage
decision: 3
date: 2026-08-15
decision_status: accepted
---

# Local mirror and durable outbox

## Context

The app can capture and change local data while its configured server is unavailable. Server identifiers are not known for every offline recording.

## Decision

Store a SwiftData mirror and durable ordered outbox in the app. Create offline recordings with local identifiers, then remap rows and queued work to the server identifier after server creation succeeds.

## Reasons

The mirror keeps saved library and timeline data available. Durable ordered work preserves the create, audio, live-text, finish, edit, and highlight handoff across app restarts.

## Consequences

- Benefit: Offline capture and queued delivery survive restart and reconnect. Operational cost: Identifier remapping, idempotent server requests, stale cache handling, and deletion convergence need explicit handling.

## Rejected alternatives

- Use online immediate session delivery as the only app-to-server handoff. The historical design required recording away from the Mac and chose a cached phone client with an offline outbox and local identifier handoff.

## Related pages

- [Offline synchronization](../concepts/offline-sync.md)
- [Recording lifecycle](../concepts/recording-lifecycle.md)
- [Data flow](../architecture/data-flow.md)
- [iOS offline synchronization and storage](../app/offline-sync-and-storage.md)
- [Server recording lifecycle](../server/recording-lifecycle.md)

## Evidence

- [Local entities](../../ios/Limitlesser/Store/Entities.swift), [sync engine](../../ios/Limitlesser/Store/SyncEngine.swift), and [app composition](../../ios/Limitlesser/AppModel.swift) show persistent mirror and outbox behavior.
- [Recording API](../../server/src/limitlesser/api/recordings.py) provides idempotent creation and remote deletion behavior.
