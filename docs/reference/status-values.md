---
title: Status values
summary: Raw recording, job, outbox, marker, import, cleanup, and repair values grouped by owner.
status: current
tags:
  - reference
  - status
  - recovery
---

# Status values

These namespaces are separate. Do not compare values from different groups as if they were one state machine.

## Server recording status

- `recording`: capture is still open on the server.
- `awaiting_audio`: finish arrived before canonical audio is available.
- `processing`: final work is queued or running.
- `ready`: processing has completed successfully.
- `error`: a final processing error is visible.

The app may also display local delivery values: `awaiting_upload` before a local-only recording is delivered, `uploading` while an outbox request is active, and `upload_error` after upload work fails. These are local display and retry signals, not server recording states.

## Server job status

- `pending`: durable work is waiting.
- `running`: the single worker has claimed the work.
- `blocked`: a known external prerequisite is missing.
- `done`: the job completed.
- `failed`: retries ended or cancellation recorded a failure message.

## Ordinary outbox kinds

`create`, `audio`, `live`, `finish`, `edit`, and `highlight` are ordinary local delivery work. Pendant recording import reuses create, audio, and finish after evidence is safely copied.

Pendant marker work is separate and is handled outside ordinary delivery ordering. Its four raw outbox kinds are `highlight_create`, `highlight_update`, `highlight_move`, and `highlight_delete`.

## Pendant marker states

`pending_create`, `submitted`, `moving`, `pending_delete`, `deleted_by_user`, and `conflicted` describe the durable imported-highlight ledger. A move also records `not_started`, `old_deleted`, or `target_created` as its move step.

## Pendant import, device, cleanup, and repair states

Import UI states are `idle`, `connecting`, `checking`, `downloading`, `restoring`, `verifying`, `submitting`, `completed`, and `failed`. Device-status states are `unidentified`, `idle`, `checking`, `connected`, `reachable`, and `failed`.

Capture-session progress is a narrower namespace: `connecting`, `checking`, `downloading`, `restoring`, and `verifying`. It reports copy and verification work before the import UI submits recordings.

Capture completion is another namespace: `open` is an active bundle; `clean` is a normally closed bundle; `interrupted` is a retained interrupted bundle that may support recovery; and `recovered` is a recovery-marked bundle. Normal local import requires a clean capture.

Cleanup states are `retained`, `eligible`, `sending`, `awaitingConfirmation`, `cleaned`, `failed`, and `outcomeUncertain`. Only `cleaned` follows a verification that the authorized pages are gone. A possible acknowledgement followed by failure is `outcomeUncertain`.

Grouping repair states are `registering`, `awaitingAcceptance`, `retiringSuperseded`, `completed`, and `failed`. They describe repair of retained import evidence; they are not server job states.

## Related pages

- [Recording lifecycle](../concepts/recording-lifecycle.md)
- [Server pipeline and jobs](../server/pipeline-and-jobs.md)
- [iOS offline sync and storage](../app/offline-sync-and-storage.md)
- [Pendant import, recovery, and cleanup](../pendant/import-recovery-and-cleanup.md)
- [Highlights](../concepts/highlights.md)
- [ADR 0005: Persistent dependency-aware jobs](../decisions/0005-persistent-dependency-aware-jobs.md)

## Source map

- [Server recording lifecycle](../../server/src/limitlesser/pipeline.py)
- [Server job queue](../../server/src/limitlesser/queue.py)
- [iOS sync engine](../../ios/Limitlesser/Store/SyncEngine.swift)
- [iOS entities](../../ios/Limitlesser/Store/Entities.swift)
- [Pendant import state](../../ios/Limitlesser/Pendant/PendantImportCoordinator.swift)
- [Pendant capture-session progress](../../ios/Limitlesser/Pendant/PendantCaptureSession.swift)
- [Pendant device status](../../ios/Limitlesser/Pendant/PendantDeviceStatus.swift)
- [Pendant cleanup and repair states](../../ios/Limitlesser/Pendant/PendantImportReceipt.swift)
