---
title: Stable timestamp highlights
summary: Preserve highlights by timestamp and give imported Pendant markers durable evidence-based client identities.
status: current
tags:
  - highlights
  - pendant
  - sync
decision: 13
date: 2026-08-15
decision_status: accepted
---

# Stable timestamp highlights

## Context

Chapters and transcript text can change after regeneration. Imported Pendant marker delivery also needs durable retry, move, and delete behavior.

## Decision

Define a highlight by its timestamp and resolve its current chapter and transcript context from the current timeline. Use imported `ph-` evidence identities with integer-millisecond times and durable marker, outbox, tombstone, and move state. Keep manually created highlights as server identifiers.

## Reasons

Timestamp meaning survives generated-content replacement. Stable imported identities let repeated delivery distinguish the same marker from a conflicting time.

## Consequences

- Benefit: Highlights keep their meaning through regeneration and imported delivery can resume after interruption. Operational cost: Current context can change, and imported markers need special durable state for tombstones and two-step moves.

## Rejected alternatives

- Save a fixed chapter or transcript attachment as the highlight meaning. The server resolves this context from the current timeline.
- Treat every repeated imported create as a new highlight. The same identity and millisecond time is idempotent, while the same identity with a different time conflicts.

## Related pages

- [Highlights](../concepts/highlights.md)
- [Timeline and edits](../concepts/timeline-and-edits.md)
- [Offline synchronization](../concepts/offline-sync.md)
- [iOS offline synchronization and storage](../app/offline-sync-and-storage.md)
- [Server storage and artifacts](../server/storage-and-artifacts.md)

## Evidence

- [Highlight storage](../../server/src/limitlesser/highlights.py), [recording API](../../server/src/limitlesser/api/recordings.py), [local entities](../../ios/Limitlesser/Store/Entities.swift), and [sync engine](../../ios/Limitlesser/Store/SyncEngine.swift) show timestamp resolution, idempotency, and durable imported-marker state.
- [Pendant highlight backfill](../../ios/Limitlesser/Pendant/PendantHighlightBackfillCoordinator.swift) shows evidence-based imported identifiers.
