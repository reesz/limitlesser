---
title: Pendant capture and verification
summary: The durable capture bundle, its verification rules, and the cleanup authorization boundary.
status: current
tags:
  - pendant
  - capture
  - verification
---

# Pendant capture and verification

## Capture bundle

**Current:** A `.pendantcapture` holds a manifest, event journal, raw
notifications and writes, Opus frames, flash pages and ledger, integrity
inventory, and diagnostics. It can contain audio and raw Bluetooth evidence.

**Current:** Each binary record ends with a CRC32 checksum. This is a short
check that detects damage within that record. The reader rejects a record whose
checksum does not match. Verification reports structural or checksum corruption
separately from higher-level evidence checks.

**Current:** Records append. The writer synchronizes, reads each written range
back, and checks its SHA-256 digest. Flash-page data and derived frames are
written before pending ledger evidence, then synchronized and verified before
the ledger entry becomes durable. The ledger provides the contiguous durable
watermark.

**Current:** A clean close writes SHA-256 inventory data and a sealed clean
manifest. An interrupted capture keeps checkpoint fingerprints and a receipt
that can support recovery. Recovery repairs valid recorded prefixes.

## Verification and acknowledgement

**Current:** Verification checks the retained structure, journal, ledger, pages,
and digests. It proves internal consistency, not hardware identity, firmware
origin, a Bluetooth bond, device attestation, or the truth of captured speech.

**Current:** An acknowledgement watermark cannot exceed durable contiguous pages.
Exact cleanup authorization needs the verified capture, original storage state,
exact page range, peripheral UUID, and ordered source keys.

**Important rule:** Ordinary import never deletes Pendant pages. Only separate
cleanup can send a deletion acknowledgement.

## Related pages

- [Import, recovery, and cleanup](import-recovery-and-cleanup.md)
- [Trust and privacy](../architecture/trust-and-privacy.md)
- [ADR 0016: Durable capture before interpretation](../decisions/0016-durable-capture-before-interpretation.md)
- [ADR 0017: Separate import from cleanup](../decisions/0017-separate-import-from-cleanup.md)

## Source map

- [Bundle writer](../../Packages/PendantRecovery/Sources/PendantCapture/CaptureBundleWriter.swift)
- [Bundle storage](../../Packages/PendantRecovery/Sources/PendantCapture/CaptureBundleStorage.swift)
- [Binary record codec](../../Packages/PendantRecovery/Sources/PendantCapture/BinaryRecordCodec.swift)
- [Bundle verifier](../../Packages/PendantRecovery/Sources/PendantCapture/BundleVerifier.swift)
- [Page ledger](../../Packages/PendantRecovery/Sources/PendantCapture/PageLedger.swift)
- [Checkpoint receipt](../../Packages/PendantRecovery/Sources/PendantCapture/CheckpointReceipt.swift)
- [Capture target invariants](../../Packages/PendantRecovery/Sources/PendantCapture/PendantCaptureTarget.swift)
- [Verified capture](../../Packages/PendantRecovery/Sources/PendantCapture/VerifiedFlashCapture.swift)
- [Verified cleanup](../../Packages/PendantRecovery/Sources/PendantCapture/VerifiedPendantCleanup.swift)
