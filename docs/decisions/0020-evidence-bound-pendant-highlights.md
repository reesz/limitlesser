---
title: Evidence-bound Pendant highlights
summary: Create stable imported highlights only from verified short-press evidence in a valid physical range.
status: current
tags:
  - architecture
  - pendant
  - highlights
decision: 20
date: 2026-08-15
decision_status: accepted
---

# ADR 0020: Evidence-bound Pendant highlights

## Context

Imported highlights need repeat-safe identity and final encoded-audio time. Button evidence can be in retained audio or removed silence. Durable registration must support retry, backfill, moves, and tombstones.

## Decision

Create a highlight only from a verified short press inside a valid physical range. Use a stable `ph-` SHA-256 evidence key. Project from exact Opus durations to retained audio or a compressed-silence seam, the join where removed silence leaves no audio. Register, backfill, and reconcile durably with idempotent server work, moves, and tombstones. This is implemented.

## Reasons

The same retained evidence must make the same marker through retries. Opus duration is the audio-time authority. The evidence key is not device identity or absolute physical truth.

## Consequences

- **Benefit:** Retries and backfill create one stable highlight; **operational cost:** durable marker state and idempotent work add storage and reconciliation.
- **Benefit:** Placement follows the encoded timeline; **operational cost:** a press outside verified physical evidence is withheld.

## Rejected alternatives

- Treat every status value of one as a highlight. The decoder requires verified short-press evidence and has no double-press claim.
- Use random or timestamp-only identifiers. The key is bound to retained evidence.
- Place markers from wall-clock or voice-activity time. Projection uses Opus durations and physical ranges.

## Related pages

- [Decoding, grouping, and highlights](../pendant/decoding-grouping-and-highlights.md)
- [Import, recovery, and cleanup](../pendant/import-recovery-and-cleanup.md)
- [Highlights](../concepts/highlights.md)

## Evidence

- [Button evidence](../../Packages/PendantRecovery/Sources/PendantCapture/PendantButtonEvidence.swift)
- [Recording session extractor](../../Packages/PendantRecovery/Sources/PendantCapture/RecordingSessionExtractor.swift)
- [Recording artifact writer](../../Packages/PendantRecovery/Sources/PendantCapture/PendantRecordingArtifactWriter.swift)
- [Highlight backfill](../../ios/Limitlesser/Pendant/PendantHighlightBackfillCoordinator.swift)
- [Local sync engine](../../ios/Limitlesser/Store/SyncEngine.swift)
- [Local highlight entities](../../ios/Limitlesser/Store/Entities.swift)
- [Highlight persistence](../../server/src/limitlesser/highlights.py)
- [Highlight API](../../server/src/limitlesser/api/recordings.py)
