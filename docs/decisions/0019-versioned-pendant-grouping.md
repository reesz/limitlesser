---
title: Versioned Pendant grouping and source identity
summary: Use physical session grouping and immutable source evidence for recovery and cleanup.
status: current
tags:
  - architecture
  - pendant
  - grouping
decision: 19
date: 2026-08-15
decision_status: accepted
---

# ADR 0019: Versioned Pendant grouping and source identity

## Context

Older imports grouped completed voice-activity chunks. Current evidence can identify complete physical start and stop sessions. Receipts and cleanup need immutable ordered source evidence.

## Decision

Use `physicalSessionsV2` for current complete physical start/stop sessions. Keep `completedVADChunksV1` for legacy replay. Treat exact ordered source keys as immutable receipt and cleanup evidence. Accept corrected sources and settle markers before retiring superseded sources. Repair is implemented. A source key is evidence identity, not a cryptographic device ID.

## Reasons

Versioned grouping keeps old receipts replayable while current physical evidence is more precise. Immutable keys stop repairs from changing cleanup evidence.

## Consequences

- **Benefit:** Current imports follow physical sessions and legacy receipts remain replayable; **operational cost:** more than one grouping version is supported.
- **Benefit:** Corrections preserve evidence and marker continuity; **operational cost:** corrected sources wait for acceptance and settled markers before retirement.

## Rejected alternatives

- Use voice-activity chunks as current semantic grouping. They remain the legacy path only.
- Overwrite receipt source keys during repair. Ordered keys are immutable evidence.
- Delete legacy sources early. Repair preserves them until corrected sources and markers settle.

## Related pages

- [Decoding, grouping, and highlights](../pendant/decoding-grouping-and-highlights.md)
- [Import, recovery, and cleanup](../pendant/import-recovery-and-cleanup.md)
- [Data flow](../architecture/data-flow.md)
- [Recording lifecycle](../concepts/recording-lifecycle.md)
- [Offline synchronization](../concepts/offline-sync.md)

## Evidence

- [Recording session extractor](../../Packages/PendantRecovery/Sources/PendantCapture/RecordingSessionExtractor.swift)
- [Import receipt](../../ios/Limitlesser/Pendant/PendantImportReceipt.swift)
- [Import reconciliation](../../ios/Limitlesser/Pendant/PendantImportReconciliationCoordinator.swift)
- [Highlight backfill](../../ios/Limitlesser/Pendant/PendantHighlightBackfillCoordinator.swift)
