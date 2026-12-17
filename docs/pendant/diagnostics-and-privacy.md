---
title: Pendant diagnostics and privacy
summary: Bounded diagnostics, sensitive capture evidence, and the limits of clearing history.
status: current
tags:
  - pendant
  - diagnostics
  - privacy
---

# Pendant diagnostics and privacy

## Diagnostics

**Current:** The button report is bounded and redacted. It keeps verified
envelope details and truncated hex, but excludes page payloads, audio packets,
and bundle paths.

**Current:** A full `.pendantcapture` is sensitive. It can contain audio, raw
Bluetooth notifications and writes, flash pages, event records, and diagnostics.

**Current:** The recovery tool can verify and export a capture. Private fixtures
support protocol work without a real Pendant.

## History and limits

**Current:** Clearing history hides the list. It does not delete recordings,
retained bundles, receipts, or cleanup safety evidence.

**Limit:** A report is not a full capture. Bundle verification demonstrates
internal consistency, not attestation or proof of the original physical event.

## Related pages

- [Capture and verification](capture-and-verification.md)
- [Import, recovery, and cleanup](import-recovery-and-cleanup.md)
- [Trust and privacy](../architecture/trust-and-privacy.md)
- [ADR 0018: Strict observed protocol decoding](../decisions/0018-strict-observed-protocol-decoding.md)

## Source map

- [Opaque diagnostics summary](../../Packages/PendantRecovery/Sources/PendantCapture/OpaqueDiagnosticsSummary.swift)
- [Button evidence report](../../Packages/PendantRecovery/Sources/PendantCapture/PendantButtonEvidenceReport.swift)
- [Bundle verifier](../../Packages/PendantRecovery/Sources/PendantCapture/BundleVerifier.swift)
- [Audio exporter](../../Packages/PendantRecovery/Sources/PendantCapture/AudioExporter.swift)
- [Import history view](../../ios/Limitlesser/Pendant/PendantImportHistoryView.swift)
- [Vendoring record](../../Packages/PendantRecovery/VENDORING.md)
