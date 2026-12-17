---
title: Operational Pendant device trust
summary: Use a phone-local target after validated evidence without claiming cryptographic identity.
status: current
tags:
  - architecture
  - pendant
  - trust
decision: 21
date: 2026-08-15
decision_status: accepted
---

# ADR 0021: Operational Pendant device trust

## Context

CoreBluetooth supplies a phone-local UUID. Without a target, status and import can first select an unverified service candidate. Cleanup is destructive and must not use whichever candidate is connected.

## Decision

Treat the CoreBluetooth UUID as operational trust only. Remember it after validated status or a verified import batch. Allow nil-target status and import to first select an unverified service candidate. Require destructive cleanup to use the exact authorized UUID and reject a mismatch.

## Reasons

The transport can validate an operational response and retain a local target. It has no cryptographic identity, bond proof, portable ID, or attestation.

## Consequences

- **Benefit:** The app reconnects to a validated local target; **operational cost:** the UUID is phone-local and does not support portable trust.
- **Benefit:** Cleanup rejects mismatched candidates; **operational cost:** cleanup waits for the exact target and fresh status.

## Rejected alternatives

- Clean up whichever matching candidate is connected. Cleanup requires the exact authorized UUID.
- Treat a UUID and status as identity. The transport has no cryptographic identity or attestation.

## Related pages

- [Connection and device trust](../pendant/connection-and-device-trust.md)
- [Import, recovery, and cleanup](../pendant/import-recovery-and-cleanup.md)
- [Pairing status and limits](../pendant/pairing-status-and-limits.md)
- [Trust and privacy](../architecture/trust-and-privacy.md)
- [Identity](../concepts/identity.md)

## Evidence

- [Device status](../../ios/Limitlesser/Pendant/PendantDeviceStatus.swift)
- [Preferences](../../ios/Limitlesser/Pendant/PendantPreferences.swift)
- [Cleanup coordinator](../../ios/Limitlesser/Pendant/PendantCleanupCoordinator.swift)
- [Pendant central](../../Packages/PendantRecovery/Sources/PendantBLE/PendantCentral.swift)
