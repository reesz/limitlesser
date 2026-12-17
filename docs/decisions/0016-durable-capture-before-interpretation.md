---
title: Durable Pendant capture before interpretation
summary: Preserve and verify copied Pendant evidence before ordinary recordings are registered or cleanup is allowed.
status: current
tags:
  - architecture
  - pendant
  - capture
decision: 16
date: 2026-08-15
decision_status: accepted
---

# ADR 0016: Durable Pendant capture before interpretation

## Context

Pendant pages become ordinary recordings after Bluetooth copying. Interrupted work must recover without radio access, and cleanup must not rely on an incomplete copy.

## Decision

Activate the sidecar and capture bundle before transport. For each page, append page data, frames, and pending-ledger evidence. Synchronize all three, then read back and verify each written range; only then append, synchronize, read back, and verify the durable-ledger transition. A pending marker records copied evidence before its durable ledger marker. Verify the retained bundle before ordinary registration or cleanup authorization. Retain the bundle and sidecar for radio-free recovery.

## Reasons

Durable evidence comes before registration and destructive cleanup. Verification checks retained consistency; it does not prove origin, attestation, or the truth of captured speech.

## Consequences

- **Benefit:** Recovery can continue without radio access; **operational cost:** it needs disk reads and writes, storage, and a durable local store.
- **Benefit:** Cleanup depends on verified retained evidence; **operational cost:** registration and cleanup wait for durable work and preserve sensitive evidence.

## Rejected alternatives

- Register extracted recordings before durable capture verification. The sidecar, bundle, ledger, and verifier use the opposite order.
- Authorize cleanup from copied page counts alone. Verified cleanup requires retained exact evidence.
- Discard the bundle after extraction. Reconciliation and backfill use it for radio-free recovery.

## Related pages

- [Capture and verification](../pendant/capture-and-verification.md)
- [Import, recovery, and cleanup](../pendant/import-recovery-and-cleanup.md)
- [Data flow](../architecture/data-flow.md)
- [Trust and privacy](../architecture/trust-and-privacy.md)
- [Recording lifecycle](../concepts/recording-lifecycle.md)

## Evidence

- [Capture session](../../ios/Limitlesser/Pendant/PendantCaptureSession.swift)
- [Active import sidecar](../../ios/Limitlesser/Pendant/PendantActiveImport.swift)
- [Capture bundle writer](../../Packages/PendantRecovery/Sources/PendantCapture/CaptureBundleWriter.swift)
- [Capture bundle storage](../../Packages/PendantRecovery/Sources/PendantCapture/CaptureBundleStorage.swift)
- [Page ledger](../../Packages/PendantRecovery/Sources/PendantCapture/PageLedger.swift)
- [Bundle verifier](../../Packages/PendantRecovery/Sources/PendantCapture/BundleVerifier.swift)
