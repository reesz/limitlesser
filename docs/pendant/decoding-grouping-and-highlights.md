---
title: Pendant decoding grouping and highlights
summary: Strict evidence decoding, recording grouping, and stable imported highlight identity.
status: current
tags:
  - pendant
  - decoding
  - highlights
---

# Pendant decoding grouping and highlights

## Decoding and grouping

**Current:** The decoder accepts only observed wire shapes. Ambiguous audio fails
closed. Unknown sibling fields remain opaque diagnostics rather than receiving
invented meanings.

**Current:** Audio extraction keeps Opus packets, a compressed audio format,
and voice-activity boundaries. The current `physicalSessionsV2` grouping uses
physical button sessions: one complete long-press recording becomes one
recording. The legacy `completedVADChunksV1` grouping uses completed
voice-activity chunks. Replay must match the exact ordered source keys.

**Limit:** A source key identifies retained evidence for repeat-safe import. It
is not cryptographic device identity.

## Button evidence and highlights

**Current:** The accepted grammar contains only observed short-press and
long-press forms. Only verified short presses become highlights. There is no
accepted double-press grammar.

**Current:** An imported highlight ID is a stable `ph-` SHA-256 evidence key.
Its projection is an exact audio position or a compressed-silence seam, including
leading or trailing seams.

## Related pages

- [Capture and verification](capture-and-verification.md)
- [Import, recovery, and cleanup](import-recovery-and-cleanup.md)
- [Highlights](../concepts/highlights.md)
- [ADR 0018: Strict observed protocol decoding](../decisions/0018-strict-observed-protocol-decoding.md)
- [ADR 0019: Versioned Pendant grouping](../decisions/0019-versioned-pendant-grouping.md)
- [ADR 0020: Evidence-bound Pendant highlights](../decisions/0020-evidence-bound-pendant-highlights.md)

## Source map

- [Pendant messages](../../Packages/PendantRecovery/Sources/PendantProtocol/PendantMessages.swift)
- [Protocol commands](../../Packages/PendantRecovery/Sources/PendantProtocol/Commands.swift)
- [Strict wire decoder](../../Packages/PendantRecovery/Sources/PendantProtocol/WireCodec.swift)
- [Notification fragment reassembler](../../Packages/PendantRecovery/Sources/PendantProtocol/FragmentReassembler.swift)
- [Button events](../../Packages/PendantRecovery/Sources/PendantProtocol/PendantButtonEvents.swift)
- [Button envelope candidates](../../Packages/PendantRecovery/Sources/PendantProtocol/PendantButtonEnvelopeCandidate.swift)
- [Recording session extractor](../../Packages/PendantRecovery/Sources/PendantCapture/RecordingSessionExtractor.swift)
- [Button evidence](../../Packages/PendantRecovery/Sources/PendantCapture/PendantButtonEvidence.swift)
- [Recording artifact writer](../../Packages/PendantRecovery/Sources/PendantCapture/PendantRecordingArtifactWriter.swift)
- [Pendant command-line entry point](../../Packages/PendantRecovery/Sources/pendant-tool/main.swift)
- [Pendant command-line commands](../../Packages/PendantRecovery/Sources/pendant-tool/CommandLine.swift)
