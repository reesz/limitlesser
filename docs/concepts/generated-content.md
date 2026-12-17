---
title: Generated content
summary: Derived titles, summaries, chapters, maps, embeddings, and search.
status: current
tags:
  - concept
  - generated-content
  - search
---

# Generated content

## Behavior

**Current:** Generated content includes a working and final title, topics, chapters, chapter summaries, an overall summary, key points, and a conversation map. Preliminary versions can be made from live text; final versions use final processing artifacts.

**Current:** The overall summary is a short recording-level summary plus key points. It is stored separately from the chapter list. Its embedding is stored for semantic search.

**Current:** Text search looks through recording and artifact text. Semantic search embeds a query and compares it with stored recording-summary embeddings. A semantic-search failure leaves text search results available.

**Current:** The conversation map is a graph of root, chapter, and subchapter nodes with relationships between them. It is generated from the chapters but is separate from the main ordered topic and chapter list.

## Important rules

**Current:** A final generated artifact is preferred to a preliminary artifact when both exist. Regeneration may publish a newer artifact and change the current titles, summaries, chapter list, map, and embedding.

**Limit:** Generated content is derived interpretation, not a replacement for the audio or transcript.

**Limit:** A map can be marked degraded when the generated proposal cannot support the full graph.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Server generated content](../server/generated-content.md)
- [Processing pipeline](processing-pipeline.md)
- [Timeline and edits](timeline-and-edits.md)
- [Transcripts](transcripts.md)
- [Languages](languages.md)
- [iOS library, sessions, and playback](../app/library-sessions-and-playback.md)
- [iOS sharing and export](../app/sharing-and-export.md)
- [ADR 0008: Model variants and atomic publication](../decisions/0008-model-variants-and-atomic-publication.md)
- [ADR 0009: Separate language controls](../decisions/0009-separate-language-controls.md)
- [ADR 0011: Model-proposed, code-validated maps](../decisions/0011-model-proposed-code-validated-maps.md)

## Source map

- [Summary generation](../../server/src/limitlesser/stages/summarize.py)
- [Overall summary and embedding](../../server/src/limitlesser/stages/overview.py)
- [Conversation-map generation](../../server/src/limitlesser/stages/tree.py)
- [Title generation](../../server/src/limitlesser/stages/title.py)
- [Search and regeneration API](../../server/src/limitlesser/api/recordings.py)
