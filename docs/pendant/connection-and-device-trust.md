---
title: Pendant connection and device trust
summary: How the app finds a Pendant, limits status checks, and records operational trust.
status: current
tags:
  - pendant
  - bluetooth
  - trust
---

# Pendant connection and device trust

## Behavior

**Current:** GATT is Bluetooth's list of services and characteristics. The
custom GATT service is `632DE001-604C-446B-A80F-7963E950F3FB`.
Its transmit characteristic is `632DE002-604C-446B-A80F-7963E950F3FB`; its
receive characteristic is `632DE003-604C-446B-A80F-7963E950F3FB`. The optional
battery service is `180F`, with level characteristic `2A19`.

**Current:** The phone persists the CoreBluetooth peripheral UUID only on that
phone. A saved UUID is an exact target. Without one, discovery may select the
first custom-service candidate. The app remembers it only after a valid
operational status response.

**Current:** One app-wide BLE operation gate serializes Pendant operations.

## Status checks and limits

**Current:** A status check is active. It allows only `getDeviceStatus` and an
optional battery read. It never changes mode, drains pages, or sends an
acknowledgement. Cleanup requires the exact verified peripheral UUID and a
response-capable transmit characteristic.

**Limit:** A UUID and valid response give operational trust only. They are not
cryptographic identity, bond proof, portable identity, or attestation.

## Related pages

- [Capture and verification](capture-and-verification.md)
- [Import, recovery, and cleanup](import-recovery-and-cleanup.md)
- [Pairing status and limits](pairing-status-and-limits.md)
- [Identity](../concepts/identity.md)
- [ADR 0015: Single owner and capability-scoped BLE](../decisions/0015-single-owner-capability-scoped-ble.md)
- [ADR 0021: Operational Pendant device trust](../decisions/0021-operational-pendant-device-trust.md)
- [ADR 0022: Defer Pendant pairing experiments](../decisions/0022-defer-pendant-pairing-experiments.md)

## Source map

- [BLE identifiers](../../Packages/PendantRecovery/Sources/PendantProtocol/BLEIdentifiers.swift)
- [Commands](../../Packages/PendantRecovery/Sources/PendantProtocol/Commands.swift)
- [Pendant central](../../Packages/PendantRecovery/Sources/PendantBLE/PendantCentral.swift)
- [Device status](../../ios/Limitlesser/Pendant/PendantDeviceStatus.swift)
- [Operation gate](../../ios/Limitlesser/Pendant/PendantBLEOperationGate.swift)
- [Preferences](../../ios/Limitlesser/Pendant/PendantPreferences.swift)
