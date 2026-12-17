---
title: Backups and safe installation
summary: Conservative manual backup and one-time in-place installation rules for a sensitive iPhone recovery case.
status: current
tags:
  - operations
  - backup
  - ios
  - safety
---

# Backups and safe installation

## Scope and limit

This is a conservative manual sequence for an iPhone that may hold important app or Pendant evidence. The source does not provide a backup tool and cannot guarantee that an over-install preserves data. Identity, provisioning, device acceptance, and the actual installed app determine the outcome.

Do this only when the phone is unlocked and you have a verified build that is intended to preserve the existing container.

## Manual sequence

1. Identify the exact phone, installed app, bundle identifier, signing team, and current app version. Record enough facts to distinguish it from another device.
2. Copy the app's Application Support directory before installation. Include the SwiftData store and its `-wal` and `-shm` companions, `Recordings`, `PendantCaptures`, active-import sidecar and failure-history files, `PendantCleanupAttempts`, and local avatar files.
3. Record a manifest for that copy with names, sizes, and digests where available. Make an independent second manifest or copy, then compare it with the first one.
4. Seal the backup: retain both manifests and copies separately. Do not rely on a later app launch as backup verification.
5. Verify the replacement build's app bundle identifier, signing team, provisioning profile, target UDID, and code signature. Verify that the installed app is the intended app, not a similarly named package.
6. Perform exactly one in-place over-install. Do not retry with uninstalling or container cleanup between attempts.
7. Launch only while the phone is unlocked. Inspect the preserved state before any optional follow-up action.

## Explicitly excluded actions

Do not uninstall the app; clear the app container or data; erase or reset the phone; reset network or Bluetooth settings; unpair or remove a bond; reset the Pendant; use firmware tools, MCU Manager, manual Bluetooth operations, unknown writes, or the cleanup acknowledgement. These actions can destroy the only evidence or change device state.

Full capture bundles and ZIP exports are sensitive. Keep them out of untrusted sync locations and support tickets unless the recipient has a justified need and approved secure transfer.

## Related pages

- [Data and artifacts](../reference/data-and-artifacts.md)
- [Pendant import, recovery, and cleanup](../pendant/import-recovery-and-cleanup.md)
- [Pendant pairing status and limits](../pendant/pairing-status-and-limits.md)
- [Building and releasing iOS](building-and-releasing-ios.md)

## Source map

- [App storage support](../../ios/Limitlesser/Store/Entities.swift)
- [Pendant active-import sidecar](../../ios/Limitlesser/Pendant/PendantActiveImport.swift)
- [Pendant cleanup journal](../../ios/Limitlesser/Pendant/PendantCleanupJournal.swift)
- [iOS project identity](../../ios/project.yml)
- [Device deployment script](../../scripts/deploy-phone.sh)
