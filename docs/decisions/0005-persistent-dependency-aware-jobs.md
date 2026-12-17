---
title: Persistent dependency-aware jobs
summary: Run processing through persistent SQLite jobs with dependency checks, recovery states, and bounded retries.
status: current
tags:
  - pipeline
  - jobs
  - reliability
decision: 5
date: 2026-08-15
decision_status: accepted
---

# Persistent dependency-aware jobs

## Context

Processing stages have required inputs and can fail, wait for an external prerequisite, or be interrupted by a server restart.

## Decision

Persist jobs in SQLite, run one worker, check dependencies before work, reset interrupted running jobs on startup, and use pending, running, blocked, done, and failed states with bounded retries.

## Reasons

Persistent state makes recovery visible after restart. Dependency checks prevent a stage from running before its required output exists. A blocked state distinguishes a missing prerequisite from a terminal failure.

## Consequences

- Benefit: Processing order and restart recovery are durable and inspectable. Operational cost: Throughput is serialized, and dependencies and job status require operational diagnosis.

## Rejected alternatives

- Run stages without persistent job rows. The queue persists jobs and restores interrupted running jobs to pending on startup.
- Treat blocked work as terminal failure. The queue rechecks blocked work, so blocked is not terminal.

## Related pages

- [Processing pipeline](../concepts/processing-pipeline.md)
- [Server pipeline and jobs](../server/pipeline-and-jobs.md)
- [Server recording lifecycle](../server/recording-lifecycle.md)
- [Status values](../reference/status-values.md)

## Evidence

- [Queue](../../server/src/limitlesser/queue.py), [pipeline](../../server/src/limitlesser/pipeline.py), and [database](../../server/src/limitlesser/db.py) define the job graph, worker, state reset, and retry records.
