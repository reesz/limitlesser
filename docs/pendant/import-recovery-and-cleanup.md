---
title: Pendant import recovery and cleanup
summary: Copy-first import, radio-free recovery, receipts, and the separate destructive cleanup phase.
status: current
tags:
  - pendant
  - import
  - cleanup
  - recovery
---

# Pendant import recovery and cleanup

## Import and recovery

**Current:** Import copies pages into a local capture bundle before registering
ordinary recordings. Its drain is structurally acknowledgement-disabled. Import
does not delete pages.

**Current:** The active-import sidecar, a small local recovery record, is
written before Bluetooth transport. Retained bundle evidence lets recovery
validate, promote, and submit work without radio access. Receipts retain
evidence: capture identity, range, storage state, ordered source keys,
diagnostics, and cleanup state.

**Current:** For each recording, the app first saves its local imported source,
recording, outbox work, and highlights. It then upserts the receipt in a
separate save. This is not one atomic transaction. If the app stops between
them, the retained sidecar and capture bundle let recovery find, verify, and
resume the import. History supports grouping repair, source tombstones that
stop a deleted source from returning, and highlight backfill that recovers
imported highlights later. Repair creates corrected sources, waits for
acceptance, then retires superseded ones. A user deletion blocks repair.

## Separate cleanup

**Important rule:** Import does not delete pages. Cleanup is a separate destructive phase.

**Current:** Cleanup alone can send deletion acknowledgement. It requires
backend acceptance, exact verified authorization, the exact peripheral UUID, and
fresh compatible status. It persists the cleanup attempt and `sending` before
the acknowledgement.

**Current:** It then records `awaitingConfirmation` and checks status again.
Only a status showing the authorized pages are gone changes it to `cleaned`.
An acknowledgement alone does not prove pages were cleared.

**Current:** States are `retained`, `eligible`, `sending`,
`awaitingConfirmation`, `cleaned`, `failed`, and `outcomeUncertain`.
Failure after a possible acknowledgement is `outcomeUncertain`.

## Related pages

- [Capture and verification](capture-and-verification.md)
- [Decoding, grouping, and highlights](decoding-grouping-and-highlights.md)
- [Offline synchronization](../concepts/offline-sync.md)
- [Recording lifecycle](../concepts/recording-lifecycle.md)
- [Highlights](../concepts/highlights.md)
- [ADR 0015: Single owner and capability-scoped BLE](../decisions/0015-single-owner-capability-scoped-ble.md)
- [ADR 0016: Durable capture before interpretation](../decisions/0016-durable-capture-before-interpretation.md)
- [ADR 0017: Separate import from cleanup](../decisions/0017-separate-import-from-cleanup.md)
- [ADR 0019: Versioned Pendant grouping](../decisions/0019-versioned-pendant-grouping.md)
- [ADR 0020: Evidence-bound Pendant highlights](../decisions/0020-evidence-bound-pendant-highlights.md)
- [ADR 0021: Operational Pendant device trust](../decisions/0021-operational-pendant-device-trust.md)

## Source map

- [Non-destructive importer](../../Packages/PendantRecovery/Sources/PendantBLE/NonDestructivePendantImporter.swift)
- [Capture session](../../ios/Limitlesser/Pendant/PendantCaptureSession.swift)
- [Active import sidecar](../../ios/Limitlesser/Pendant/PendantActiveImport.swift)
- [Import coordinator](../../ios/Limitlesser/Pendant/PendantImportCoordinator.swift)
- [Import receipt](../../ios/Limitlesser/Pendant/PendantImportReceipt.swift)
- [Reconciliation coordinator](../../ios/Limitlesser/Pendant/PendantImportReconciliationCoordinator.swift)
- [Cleanup coordinator](../../ios/Limitlesser/Pendant/PendantCleanupCoordinator.swift)
- [Cleanup journal](../../ios/Limitlesser/Pendant/PendantCleanupJournal.swift)
- [Highlight backfill](../../ios/Limitlesser/Pendant/PendantHighlightBackfillCoordinator.swift)
