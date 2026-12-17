---
title: Defer Pendant pairing experiments
summary: Do not add or experiment with pairing while the only working Pendant must be protected.
status: current
tags:
  - architecture
  - pendant
  - pairing
decision: 22
date: 2026-08-15
decision_status: accepted
---

# ADR 0022: Defer Pendant pairing experiments

## Context

The sole working Pendant must be protected. Pairing, enrollment, credential binding, bond management, bond export or removal, phone migration, and fresh-device acceptance are not implemented. The historical pairing document is a research blueprint.

## Decision

Defer pairing experiments. Do not reset, unpair, forget, reset Bluetooth or network state, invalidate bonds, send unknown, firmware, enrollment, or erase writes, or use MCU Manager. There is no implemented migration path. Security Manager Protocol (SMP), hardware security module (HSM), and cloud enrollment hypotheses remain Unknown.

## Reasons

The product supports operational connection and recovery, not pairing management. Experiments can remove access to the only evidence source without a supported restoration path.

## Consequences

- **Benefit:** The sole device is protected from destructive pairing changes; **operational cost:** there is no supported migration or fresh-device acceptance.
- **Benefit:** Unverified enrollment claims stay out of current behavior; **operational cost:** users have no documented recovery process for lost pairing state.

## Rejected alternatives

- Reset, unpair, forget, or invalidate a bond on the sole device. The current safety rule prohibits this.
- Send unknown, firmware, enrollment, or erase writes, or use MCU Manager. No safe recovery path is established.
- Present SMP, HSM, or cloud enrollment ideas as implemented. They remain historical hypotheses.

## Related pages

- [Pairing status and limits](../pendant/pairing-status-and-limits.md)
- [Connection and device trust](../pendant/connection-and-device-trust.md)
- [Trust and privacy](../architecture/trust-and-privacy.md)
- [Identity](../concepts/identity.md)

## Evidence

- [Pendant central](../../Packages/PendantRecovery/Sources/PendantBLE/PendantCentral.swift)
- [Device status](../../ios/Limitlesser/Pendant/PendantDeviceStatus.swift)
