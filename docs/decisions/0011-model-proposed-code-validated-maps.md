---
title: Model-proposed, code-validated maps
summary: Publish a conversation map only after code validates and canonicalizes the generated proposal or creates a fallback.
status: current
tags:
  - generated-content
  - conversation-map
  - validation
decision: 11
date: 2026-08-15
decision_status: accepted
---

# Model-proposed, code-validated maps

## Context

A conversation map is generated content. Its graph must refer to valid chapters and preserve the required graph shape before it can be shown.

## Decision

Generate a map proposal, then validate and canonicalize it in code. Publish a fallback map when the proposal cannot provide the full valid graph. Keep the map separate from the ordered chapter list.

## Reasons

Code validation keeps graph references and structure usable even when a model proposal is incomplete or malformed.

## Consequences

- Benefit: The visible map has valid references or a safe fallback. Operational cost: Validation and fallback work add processing steps, and a degraded map is derived interpretation rather than factual recording data.

## Rejected alternatives

- Publish a raw generated graph. The stage validates and canonicalizes the proposal before publication.
- Use the conversation map as the ordered chapter list. The map is a separate graph over chapter identifiers.

## Related pages

- [Generated content](../concepts/generated-content.md)
- [Timeline and edits](../concepts/timeline-and-edits.md)
- [Server generated content](../server/generated-content.md)
- [Processing pipeline](../concepts/processing-pipeline.md)

## Evidence

- [Conversation-map stage](../../server/src/limitlesser/stages/tree.py) and [artifact schemas](../../server/src/limitlesser/models.py) show proposal validation, canonical output, and fallback behavior.
- [Timeline assembly](../../server/src/limitlesser/pipeline.py) keeps the map separate from chapter list output.
