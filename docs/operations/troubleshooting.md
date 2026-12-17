---
title: Troubleshooting
summary: Safe checks and recovery limits for offline work, models, identity, uploads, events, and Pendant recovery.
status: current
tags:
  - operations
  - troubleshooting
  - safety
---

# Troubleshooting

## App offline or stale

Check that the configured server URL is reachable and that the app still presents the expected account key. The app keeps a local mirror and durable outbox, so it can display older information while offline. Reconnect or request a new sync pass; do not delete local audio merely because a remote row is not visible.

Events are lossy refresh hints. If library or detail data is stale, reconnect the event socket and refetch the relevant REST resource. Do not treat receipt of an event as proof that a full state change was delivered.

If an account key changed or was lost, the server sees a new user. Existing data is not automatically recovered by a new key. Check the original key and active server before creating new recordings.

## Upload and processing

Retry a failed upload through the app. The local outbox retains create, audio, live, finish, edit, and highlight work. An upload offset response of `416` means the client requested bytes beyond the server's accepted length; query or use the server-confirmed position and resume. A `422` means the request or completed audio is invalid and needs correction, not blind retry.

For blocked jobs, inspect `/v1/health` and local logs. Start the configured local LLM service and pull its models when required. ASR and diarization may need first-use downloads. `pyannote` remains unavailable even when selected; choose Senko. A failed job has an error and may be retried after its cause is fixed.

## Pendant limits

Discovery, import, and cleanup can fail independently. Preserve the local capture bundle, active-import sidecar, receipt, and cleanup journal. Import is copy-first and can resume from retained evidence without radio access. Do not assume an acknowledgement cleared pages; only the verified cleanup state confirms that outcome.

There is no supported pairing, enrollment, migration, bond export, or bond removal. Never reset, unpair, forget, or experiment on the only working Pendant. Do not use manual BLE writes, firmware tools, or MCU Manager.

## Evidence and simulator limits

Export a bounded diagnostic report when it is enough. A full `.pendantcapture` or developer ZIP can contain audio and raw evidence, so treat it as sensitive. Preserve it before sharing and use an approved secure transfer.

Simulator tests use fixtures. They cannot prove real microphone behavior or on-device speech recognition.

## Related pages

- [Offline synchronization](../concepts/offline-sync.md)
- [Server pipeline and jobs](../server/pipeline-and-jobs.md)
- [Server API and events](../server/api-and-events.md)
- [Pendant diagnostics and privacy](../pendant/diagnostics-and-privacy.md)
- [Pendant pairing status and limits](../pendant/pairing-status-and-limits.md)

## Source map

- [Sync engine](../../ios/Limitlesser/Store/SyncEngine.swift)
- [Events socket](../../ios/Limitlesser/Networking/EventsSocket.swift)
- [Job queue](../../server/src/limitlesser/queue.py)
- [Server routes](../../server/src/limitlesser/api/recordings.py)
- [Pendant import coordinator](../../ios/Limitlesser/Pendant/PendantImportCoordinator.swift)
- [Pendant diagnostics](../../ios/Limitlesser/Pendant/PendantImportHistoryView.swift)
