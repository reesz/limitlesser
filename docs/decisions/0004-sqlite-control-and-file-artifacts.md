---
title: SQLite control and file artifacts
summary: Store control data in SQLite and recording content as files in each recording directory.
status: current
tags:
  - storage
  - sqlite
  - artifacts
decision: 4
date: 2026-08-15
decision_status: accepted
---

# SQLite control and file artifacts

## Context

The server needs queryable records for users, recordings, jobs, and overlays, and it also needs many browsable per-recording audio and generated-content files.

## Decision

Use SQLite as the control plane and store recording audio and artifacts in that recording's filesystem directory.

## Reasons

SQLite supports queries and durable control rows. Per-recording files keep artifact variants visible and separate from unrelated recordings.

## Consequences

- Benefit: Control data is queryable and recording variants are browsable as files. Operational cost: There is no one transaction across database and files, and schema changes and file-operation races require care.

## Rejected alternatives

- Store every processing step only as files. The server stores jobs and other control data in SQLite instead.
- Keep only one artifact output. Model-addressed variants are required for comparison and selection, so a single-file-only layout is not selected.

## Related pages

- [Server storage and artifacts](../server/storage-and-artifacts.md)
- [Data and artifacts](../reference/data-and-artifacts.md)
- [Timeline and edits](../concepts/timeline-and-edits.md)
- [Server recording lifecycle](../server/recording-lifecycle.md)

## Evidence

- [Database schema](../../server/src/limitlesser/db.py) and [recording paths](../../server/src/limitlesser/paths.py) define the SQLite and per-recording-file split.
- [Pipeline](../../server/src/limitlesser/pipeline.py) uses stored artifact variants.
