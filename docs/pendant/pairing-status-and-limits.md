---
title: Pendant pairing status and limits
summary: The absent pairing feature, unknown pairing hypotheses, and protected-device safety rules.
status: current
tags:
  - pendant
  - pairing
  - safety
---

# Pendant pairing status and limits

## Current behavior

**Not implemented:** There is no pairing, enrollment, credential binding, bond
export or removal, or supported phone migration. The app cannot create, copy,
inspect, or remove a Bluetooth bond.

**Current:** Status and import use a saved peripheral UUID or a newly discovered
custom-service candidate. The app remembers a candidate only after a valid
status response or a verified import batch.

**Current:** Cleanup always uses the exact verified peripheral UUID in its
authorization. It rejects a different connected device. These operations are
not a pairing system.

## Facts, hypotheses, and safety

**Current:** The only implemented trust record is a phone-local peripheral UUID
remembered after a valid operational response.

**Unknown:** The reviewed source does not show how a new phone pairs, whether
enrollment is required, or whether credentials are portable.

**Important rule:** Never reset, unpair, forget, or experiment on the only
working Pendant. Do not reset Bluetooth or network state, invalidate a bond,
send unknown, firmware, enrollment, erase, or destructive writes, or use MCU
Manager.

## Related pages

- [Connection and device trust](connection-and-device-trust.md)
- [Identity](../concepts/identity.md)
- [Trust and privacy](../architecture/trust-and-privacy.md)
- [ADR 0021: Operational Pendant device trust](../decisions/0021-operational-pendant-device-trust.md)
- [ADR 0022: Defer Pendant pairing experiments](../decisions/0022-defer-pendant-pairing-experiments.md)

## Source map

- [Pendant central](../../Packages/PendantRecovery/Sources/PendantBLE/PendantCentral.swift)
- [Device status](../../ios/Limitlesser/Pendant/PendantDeviceStatus.swift)
- [Preferences](../../ios/Limitlesser/Pendant/PendantPreferences.swift)
