---
title: Timeline and edits
summary: How the recording detail view selects artifacts and applies user changes.
status: current
tags:
  - concept
  - timeline
  - edits
---

# Timeline and edits

## Behavior

**Current:** The timeline is the current assembled recording view. It includes recording metadata, processing status, chapters, transcript forms, speakers, highlights, overall summary, and conversation map when available.

**Current:** Final chapters are selected before preliminary chapters. A final conversation map is selected before a preliminary one. The transcript selects the merged final transcript before polished preliminary blocks and remaining live segments.

**Current:** User edits are separate overlay values for titles, topics, chapters, blocks, and segments. The timeline returns the generated value as an original value beside an active overlay. This lets an edit survive generation of a newer artifact.

**Current:** The overall summary is editable through the same overlay: target type `overview` with the recording identifier edits the summary text, and target type `key_point` with a positional identifier (`kp-1`, `kp-2`, …) edits one key point. An empty key-point value hides that key point; resubmitting the generated text restores it. The timeline keeps `highlights` as plain strings and adds `highlight_items` with identifiers, original text, and a deleted flag.

**Current:** An overview or key-point edit enqueues a non-force overview job. That job keeps the existing artifact, and recomputes the search embedding from the overlaid summary and visible key points, so semantic search matches what the user sees.

**Current:** A merged transcript segment's speaker can be overridden through the same overlay: target type `segment` with field `speaker`, whose value is always a recording-local label. A label that diarization never produced (prefix `manual-`) can be linked to a recurring speaker first, so a paragraph can be handed to a person with no detected voice in the recording.

**Current:** Generated identifiers are local to one generation. An overlay with an old generated identifier may not apply to a replacement artifact that has a different identifier.

**Current:** The app stores a fetched timeline in its local mirror and presents a valid cached revision before or while it refreshes. A missing or invalid cache must not erase already visible details.

**Current:** The conversation map is a separate graph over chapters. Its chapter nodes refer to chapter identifiers so chapter edits appear in the map; it is not the main chapter list.

## Limits and unknowns

**Limit:** Cache-first presentation can show older detail until a current server request succeeds.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Server storage and artifacts](../server/storage-and-artifacts.md)
- [Transcripts](transcripts.md)
- [Generated content](generated-content.md)
- [Highlights](highlights.md)
- [Offline synchronization](offline-sync.md)
- [iOS library, sessions, and playback](../app/library-sessions-and-playback.md)
- [iOS offline synchronization and storage](../app/offline-sync-and-storage.md)
- [ADR 0008: Model variants and atomic publication](../decisions/0008-model-variants-and-atomic-publication.md)
- [ADR 0004: SQLite control and file artifacts](../decisions/0004-sqlite-control-and-file-artifacts.md)
- [ADR 0010: Edits as overlays](../decisions/0010-edits-as-overlays.md)
- [ADR 0011: Model-proposed, code-validated maps](../decisions/0011-model-proposed-code-validated-maps.md)
- [ADR 0013: Stable timestamp highlights](../decisions/0013-stable-timestamp-highlights.md)

## Source map

- [Timeline assembly](../../server/src/limitlesser/pipeline.py)
- [Artifact schemas](../../server/src/limitlesser/models.py)
- [Timeline cache recovery](../../ios/Limitlesser/UI/TimelineModel.swift)
- [Conversation map view](../../ios/Limitlesser/UI/ConversationMapView.swift)
