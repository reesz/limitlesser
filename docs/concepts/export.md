---
title: Export
summary: Recording exports for text, audio, and complete developer artifacts.
status: current
tags:
  - concept
  - export
  - sharing
---

# Export

## Behavior

**Current:** The app builds Markdown or plain-text exports from a valid cached recording timeline when one exists. It requests the server timeline only when no valid cache exists. The user can independently include the overall summary and key points, chapters with their summaries, and a transcript.

**Current:** A transcript export can use cleaned text or the original text exposed by an active edit overlay. It can use the merged final transcript, polished blocks, or available live text according to the timeline.

**Current:** Chapters in a text export come from the main topic and chapter list. The conversation map is not used as the chapter source.

**Current:** Audio is an exclusive standalone M4A export. Selecting audio disables text-content choices. The developer ZIP is also exclusive, is gated by a local developer setting, and contains the complete server artifact directory rather than selected options.

## Failure and recovery

**Current:** The app reports a load failure only when it has no valid cached timeline and cannot fetch server detail.

**Current:** The server creates the developer ZIP in a temporary file and deletes it after sending. The app cleans its temporary share files when the share sheet closes.

**Limit:** A text export depends on the cached or fetched timeline. It is not a direct export of every server artifact.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Server storage and artifacts](../server/storage-and-artifacts.md)
- [Timeline and edits](timeline-and-edits.md)
- [Generated content](generated-content.md)
- [Transcripts](transcripts.md)
- [iOS sharing and export](../app/sharing-and-export.md)

## Source map

- [Share options and delivery](../../ios/Limitlesser/Share/ShareSheetView.swift)
- [Share document builder](../../ios/Limitlesser/Share/ShareDocumentBuilder.swift)
- [Share document model](../../ios/Limitlesser/Share/ShareDocument.swift)
- [Temporary share-file cleanup](../../ios/Limitlesser/Share/ShareSupport.swift)
- [Recording export API](../../server/src/limitlesser/api/recordings.py)
