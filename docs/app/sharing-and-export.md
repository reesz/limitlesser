---
title: iOS sharing and export
summary: Cache-first document construction, export choices, exclusive modes, and temporary share files.
status: current
tags:
  - ios
  - export
  - sharing
---

# iOS sharing and export

## Purpose

The share sheet creates a selected text document locally or downloads a standalone server artifact.

## Behavior

**Current:** The share sheet first uses a valid cached timeline. It requests server detail only when that cache is unavailable. It shows a retryable failure only when neither source provides a timeline.

**Current:** Text export supports Markdown and plain text. Its independent content choices are transcript, transcript version (cleaned or raw overlay value), chapters, and overall summary with key points. Chapters can be selected only when the main timeline has topics.

**Current:** Chapters in text export come from the main timeline topics and chapters. A chapters-only export contains their headings and summaries without transcript text. When both chapters and transcript are selected, the document groups matching transcript text under those chapters. The conversation map is never a chapter source.

**Current:** Audio is an M4A download. When selected it is exclusive and turns off all text-content choices. A developer ZIP is visible only when the local developer-export setting is enabled. It is also exclusive and contains the full server artifact directory rather than selected text options.

## Important rules

**Current:** The option matrix is:

| Mode | Allowed content |
| --- | --- |
| Markdown or plain text | Any combination of available transcript, chapters, and summary/key points |
| Audio | Audio only |
| Developer ZIP | Complete artifact ZIP only |

**Current:** A text document chooses the merged final transcript first, then preliminary blocks, then live segments, following the timeline. Raw text uses the original value provided with an active edit overlay when available.

## Failure and recovery

**Current:** Server downloads report progress and can be cancelled. Temporary local share files are removed after the share sheet closes. The server also removes its temporary ZIP after it sends the file.

**Limit:** Text export does not directly enumerate all server artifacts. It depends on the cached or fetched timeline.

## Related pages

- [Export](../concepts/export.md)
- [Generated content](../concepts/generated-content.md)
- [Timeline and edits](../concepts/timeline-and-edits.md)
- [Library, sessions, and playback](library-sessions-and-playback.md)

## Source map

- [Share sheet and option state](../../ios/Limitlesser/Share/ShareSheetView.swift)
- [Share document builder](../../ios/Limitlesser/Share/ShareDocumentBuilder.swift)
- [Markdown renderer](../../ios/Limitlesser/Share/MarkdownRenderer.swift)
- [Plain-text renderer](../../ios/Limitlesser/Share/PlainTextRenderer.swift)
- [Temporary share files](../../ios/Limitlesser/Share/ShareSupport.swift)
