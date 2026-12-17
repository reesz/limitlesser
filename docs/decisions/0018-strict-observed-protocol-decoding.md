---
title: Strict observed Pendant protocol decoding
summary: Decode only observed shapes while retaining unknown complete evidence as diagnostics.
status: current
tags:
  - architecture
  - pendant
  - protocol
decision: 18
date: 2026-08-15
decision_status: accepted
---

# ADR 0018: Strict observed Pendant protocol decoding

## Context

Wire messages contain audio, boundaries, button envelopes, and unrecognized siblings. Broad guesses can turn malformed data into audio or a gesture. Historical diagnostics found allowlist and recursive hidden-audio false positives.

## Decision

Accept only exact observed audio, boundary, and button shapes. Malformed recognized audio fails closed. Complete unknown siblings remain opaque diagnostics and raw evidence. The accepted grammar has no double-press form.

## Reasons

Observed-shape decoding limits meaning to tested evidence. Opaque evidence remains reviewable without invented meaning.

## Consequences

- **Benefit:** Unobserved variants do not become recordings or highlights; **operational cost:** unknown variants are withheld until understood.
- **Benefit:** Diagnostics retain reviewable evidence; **operational cost:** they are sensitive and need bounded handling.

## Rejected alternatives

- Accept generic nested fields that look like audio. Historical evidence showed recursive hidden-audio false positives.
- Decode a button from a broad status value. The decoder requires the full observed shape and rejects double-press forms.
- Drop complete unknown siblings. Opaque diagnostics allow later review.

## Related pages

- [Decoding, grouping, and highlights](../pendant/decoding-grouping-and-highlights.md)
- [Diagnostics and privacy](../pendant/diagnostics-and-privacy.md)

## Evidence

- [Pendant messages](../../Packages/PendantRecovery/Sources/PendantProtocol/PendantMessages.swift)
- [Button events](../../Packages/PendantRecovery/Sources/PendantProtocol/PendantButtonEvents.swift)
- [Button envelope candidates](../../Packages/PendantRecovery/Sources/PendantProtocol/PendantButtonEnvelopeCandidate.swift)
- [Wire codec](../../Packages/PendantRecovery/Sources/PendantProtocol/WireCodec.swift)
