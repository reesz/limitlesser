---
title: iOS library, sessions, and playback
summary: Server-scoped library rows, detail presentation, search, edits, and authenticated range playback.
status: current
tags:
  - ios
  - library
  - playback
---

# iOS library, sessions, and playback

## Purpose

The library presents locally stored rows for the active server and opens a recording's assembled timeline.

## Behavior

**Current:** Library rows are scoped by server key. The app shows active-server rows plus local-only rows, but hides rows mirrored from another configured server. It distinguishes initial loading, offline or unavailable detail, authentication rejection, empty results, and ordinary error states.

**Current:** Older rows with no saved server key are also visible. A successful active-server refresh claims one by assigning its server key when the server returns it, or prunes it when the server does not return it.

**Current:** Search calls the server for exact text matches and semantic related results. The library can filter by one folder and by speaker. Search can open a recording, chapter, or deeper transcript position.

**Current:** A session shows metadata, summary and key points, topics and chapters, transcript forms, speakers, highlights, a separate conversation map, and processing progress. It prefers final content to preliminary content. User edits are overlays over generated values and can prompt regeneration of derived content.

**Current:** Detail presentation is cache first. A valid cached timeline is adopted before or while a server refresh runs. A failed refresh keeps valid visible detail and records the failure for an unavailable placeholder when no valid detail exists.

**Current:** Playback uses the server audio URL with the account bearer header. AVFoundation performs HTTP-range playback, so seeking and scrubbing can fetch ranges. The controller supports play and pause, skip, seeking, excerpt playback, and selectable speed. The detail view can follow playback time into the matching topic or chapter.

## Important rules

**Current:** The conversation map is a navigation and visualization graph. It is not the main chapter list. The timeline's topics and chapters remain the canonical ordered structure.

**Limit:** A locally visible row does not prove its current detail is available from the server.

## Related pages

- [Timeline and edits](../concepts/timeline-and-edits.md)
- [Generated content](../concepts/generated-content.md)
- [Speakers](../concepts/speakers.md)
- [Folders](../concepts/folders.md)
- [Sharing and export](sharing-and-export.md)

## Source map

- [Library interface](../../ios/Limitlesser/UI/LibraryView.swift)
- [Session interface](../../ios/Limitlesser/UI/SessionView.swift)
- [Timeline presentation model](../../ios/Limitlesser/UI/TimelineModel.swift)
- [Conversation-map interface](../../ios/Limitlesser/UI/ConversationMapView.swift)
- [Playback controller](../../ios/Limitlesser/Playback/PlaybackController.swift)
- [Player bar](../../ios/Limitlesser/UI/PlayerBar.swift)
- [HTTP API client](../../ios/Limitlesser/Networking/APIClient.swift)
