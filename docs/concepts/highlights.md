---
title: Highlights
summary: Timestamp-only recording markers from the app and the Pendant.
status: current
tags:
  - concept
  - highlights
  - pendant
---

# Highlights

## Behavior

**Current:** A highlight means a timestamp in one recording. Its chapter and transcript context are resolved from the current timeline, rather than stored as a fixed chapter or text attachment.

**Current:** App-created highlights receive server identifiers. Pendant-imported highlights use stable client identifiers based on captured evidence. If the app sends the same imported identifier again, the server keeps the existing highlight when its time is the same to the nearest millisecond; it rejects a different time for that identifier.

**Current:** The app keeps durable local state for Pendant highlights and their queued work. When a user deletes an imported highlight, the app first saves that deletion locally, then sends the delete. An older create or move request cannot bring the deleted highlight back, even after the app restarts.

**Current:** Moving an imported highlight removes it from the old recording before adding it to the new one. The app saves this two-step work locally so it can retry if it loses a request result.

## Important rules

**Current:** Regenerating chapters or transcript text does not invalidate a highlight because the saved meaning is its timestamp.

**Limit:** An imported highlight's stable identity is a client identity. It is not a universal stable server identifier for every highlight type.

**Current:** A Pendant imported highlight uses a `ph-` SHA-256 key bound to
retained button evidence. Its time can be an exact audio position or a
compressed-silence seam.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Server storage and artifacts](../server/storage-and-artifacts.md)
- [Timeline and edits](timeline-and-edits.md)
- [Offline synchronization](offline-sync.md)
- [Recording lifecycle](recording-lifecycle.md)
- [iOS recording and live transcription](../app/recording-and-live-transcription.md)
- [iOS offline synchronization and storage](../app/offline-sync-and-storage.md)
- [ADR 0013: Stable timestamp highlights](../decisions/0013-stable-timestamp-highlights.md)
- [ADR 0020: Evidence-bound Pendant highlights](../decisions/0020-evidence-bound-pendant-highlights.md)

## Source map

- [Highlight persistence](../../server/src/limitlesser/highlights.py)
- [Highlight API](../../server/src/limitlesser/api/recordings.py)
- [Sync engine](../../ios/Limitlesser/Store/SyncEngine.swift)
- [Local highlight entities](../../ios/Limitlesser/Store/Entities.swift)
- [Pendant highlight backfill](../../ios/Limitlesser/Pendant/PendantHighlightBackfillCoordinator.swift)
- [Pendant decoding, grouping, and highlights](../pendant/decoding-grouping-and-highlights.md)
