---
title: Model variants and atomic publication
summary: Keep model-addressed artifact variants and publish JSON replacements through a temporary sibling file.
status: current
tags:
  - artifacts
  - models
  - storage
decision: 8
date: 2026-08-15
decision_status: accepted
---

# Model variants and atomic publication

## Context

Generated artifacts can be produced by different model settings. Readers must not see a partly written JSON replacement.

## Decision

Store model-slug artifact variants, let timeline assembly select its current variant, and publish JSON by replacing the final path from a completed temporary sibling file.

## Reasons

Variants preserve older generated output for comparison. Replacing a completed sibling file keeps the earlier JSON available until a replacement is ready.

## Consequences

- Benefit: Older variants remain available for comparison, and JSON readers avoid partial replacement files. Operational cost: Variants need selection rules that can disagree across readers, and publication is not atomic across database and filesystem work.

## Rejected alternatives

- Overwrite one generic artifact path for every model. The artifact paths include model variants for selection and comparison.
- Write JSON directly to the final JSON path. JSON publication instead writes a completed temporary sibling and replaces the final path.

## Related pages

- [Timeline and edits](../concepts/timeline-and-edits.md)
- [Generated content](../concepts/generated-content.md)
- [Server storage and artifacts](../server/storage-and-artifacts.md)
- [Server pipeline and jobs](../server/pipeline-and-jobs.md)

## Evidence

- [Artifact paths](../../server/src/limitlesser/paths.py) and [pipeline timeline assembly](../../server/src/limitlesser/pipeline.py) show model variants and selection.
- [Storage and artifact routes](../../server/src/limitlesser/api/recordings.py) show generic readers that can use different artifact selection.
