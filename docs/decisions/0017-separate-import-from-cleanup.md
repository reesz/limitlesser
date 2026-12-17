---
title: Separate Pendant import from cleanup
summary: Copy and register Pendant evidence before a distinct verified cleanup phase.
status: current
tags:
  - architecture
  - pendant
  - cleanup
decision: 17
date: 2026-08-15
decision_status: accepted
---

# ADR 0017: Separate Pendant import from cleanup

## Context

Import is copy-first and may set time or mode, so it is not radio-read-only. An acknowledgement can delete pages and needs a separate safety boundary.

## Decision

Keep import acknowledgement-disabled. Cleanup alone requires backend acceptance, exact verified authorization, range, source keys, UUID, and fresh status. Persist `sending` before ACK. After ACK, persist `awaitingConfirmation` before the status query. A failed status query or a status that does not show clearance remains `awaitingConfirmation`, which means confirmation is still pending. ACK alone is not proof. A thrown failure after ACK may have been issued becomes `outcomeUncertain`, which means the result cannot be safely confirmed.

## Reasons

Copying, registration, and deletion have different failure recovery. Retained receipts and bundles let import and cleanup retry independently.

## Consequences

- **Benefit:** Interrupted imports leave pages recoverable; **operational cost:** copied pages use device space until eligible cleanup.
- **Benefit:** Cleanup has exact authorization and confirmation evidence; **operational cost:** it needs backend acceptance, fresh status, durable state, and can remain outcomeUncertain.

## Rejected alternatives

- Send ACK or delete during import. The implemented importer is acknowledgement-disabled.
- Treat ACK as clean. The cleanup state machine requires post-ACK status confirmation.
- Delete through a broad watermark. Authorization retains exact range, source keys, storage state, and UUID.

## Related pages

- [Capture and verification](../pendant/capture-and-verification.md)
- [Import, recovery, and cleanup](../pendant/import-recovery-and-cleanup.md)
- [Data flow](../architecture/data-flow.md)
- [Recording lifecycle](../concepts/recording-lifecycle.md)
- [Offline synchronization](../concepts/offline-sync.md)

## Evidence

- [Import coordinator](../../ios/Limitlesser/Pendant/PendantImportCoordinator.swift)
- [Import receipt](../../ios/Limitlesser/Pendant/PendantImportReceipt.swift)
- [Cleanup coordinator](../../ios/Limitlesser/Pendant/PendantCleanupCoordinator.swift)
- [Cleanup journal](../../ios/Limitlesser/Pendant/PendantCleanupJournal.swift)
- [Non-destructive importer](../../Packages/PendantRecovery/Sources/PendantBLE/NonDestructivePendantImporter.swift)
