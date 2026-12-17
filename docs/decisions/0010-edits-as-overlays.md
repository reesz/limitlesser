---
title: Edits as overlays
summary: Keep user edits separate from generated artifacts and resolve the latest matching overlay in the timeline.
status: current
tags:
  - edits
  - timeline
  - artifacts
decision: 10
date: 2026-08-15
decision_status: accepted
---

# Edits as overlays

## Context

Generated artifacts can be replaced by regeneration, but user changes must stay visible where their generated target still matches.

## Decision

Store edits as separate database rows and an append file. During timeline assembly, apply the latest matching edit and return the original generated value beside the overlay.

## Reasons

Separate overlays preserve generated evidence and allow a matching user change to coexist with regeneration.

## Consequences

- Benefit: Generated values remain available and matching edits can survive replacement artifacts. Operational cost: Generated identifier changes can leave an old overlay unmatched, and operators need to coordinate duplicate database and file persistence.

## Rejected alternatives

- Mutate generated artifacts directly for each user change. The server keeps separate edit data and returns an original value.

## Related pages

- [Timeline and edits](../concepts/timeline-and-edits.md)
- [Transcripts](../concepts/transcripts.md)
- [Server storage and artifacts](../server/storage-and-artifacts.md)
- [Server generated content](../server/generated-content.md)

## Evidence

- [Database edit storage](../../server/src/limitlesser/db.py), [pipeline timeline assembly](../../server/src/limitlesser/pipeline.py), and [artifact schemas](../../server/src/limitlesser/models.py) show separate edit records, matching, and original values.
- [Recording API](../../server/src/limitlesser/api/recordings.py) writes the append-only edit file; timeline assembly resolves overlays from SQLite edit rows.
