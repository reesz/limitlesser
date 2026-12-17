---
title: Single owner and capability-scoped Pendant Bluetooth operations
summary: Serialize all Pendant Bluetooth work and grant each operation only its required authority.
status: current
tags:
  - architecture
  - pendant
  - bluetooth
  - safety
decision: 15
date: 2026-08-15
decision_status: accepted
---

# ADR 0015: Single owner and capability-scoped Pendant Bluetooth operations

## Context

Pendant status, import, and cleanup share one app-wide Bluetooth admission domain. They can otherwise overlap and send commands in an unsafe order. A status probing operation is active: it sends the known read-like status command and can optionally read the battery. Import can set time and recording mode before it copies pages. Cleanup alone may acknowledge copied pages for deletion.

## Decision

Use one app-wide BLE admission owner, the `PendantBLEOperationGate`, to serialize Pendant operations. Status, import, and cleanup use separate operation-owned centrals. Give them separate, capability-scoped operation interfaces. Status permits only device status and an optional battery read. Import has acknowledgement structurally disabled. Cleanup alone has the ACK capability.

## Reasons

The app has one radio path to one optional device. A shared admission owner orders access without treating a status probe as passive or an import as read-only. Narrow interfaces make a deletion acknowledgement unavailable to the ordinary copy path.

## Consequences

- **Benefit:** Commands have one order and import cannot acknowledge pages; **operational cost:** operations serialize and callers use special-purpose interfaces.
- **Benefit:** Status checks remain limited to their known commands; **operational cost:** a status check can still write and needs the same safety review as other radio work.

## Rejected alternatives

- Let independent status, import, and cleanup operations connect concurrently. Separate operation-owned centrals still share the app-wide admission gate and need ordered ownership.
- Expose one generic capability that includes acknowledgement. The implemented import drain is acknowledgement-disabled and cleanup has a separate path.
- Give import ACK authority. This would combine copying with destructive cleanup.

## Related pages

- [Connection and device trust](../pendant/connection-and-device-trust.md)
- [Import, recovery, and cleanup](../pendant/import-recovery-and-cleanup.md)
- [System overview](../architecture/system-overview.md)

## Evidence

- [App composition](../../ios/Limitlesser/AppModel.swift)
- [Operation gate](../../ios/Limitlesser/Pendant/PendantBLEOperationGate.swift)
- [Device status](../../ios/Limitlesser/Pendant/PendantDeviceStatus.swift)
- [Pendant central](../../Packages/PendantRecovery/Sources/PendantBLE/PendantCentral.swift)
- [Non-destructive importer](../../Packages/PendantRecovery/Sources/PendantBLE/NonDestructivePendantImporter.swift)
- [Flash drain coordinator](../../Packages/PendantRecovery/Sources/PendantBLE/FlashDrainCoordinator.swift)
