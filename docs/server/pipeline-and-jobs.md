---
title: Server pipeline and jobs
summary: Persistent stage graphs, one-worker execution, retries, cancellation, and status.
status: current
tags:
  - server
  - pipeline
  - jobs
---

# Server pipeline and jobs

## Behavior

**Current:** Final processing is a dependency graph: transcode leads to final speech recognition and speaker separation; both lead to merge; merge leads to final chapters; final chapters lead to overview and final conversation map.

**Current:** Live processing is a second graph: polish, preliminary chapters, then preliminary conversation map. It can run while capture is still active.

**Current:** Jobs are persistent SQLite rows. One queue worker claims one runnable job at a time. On startup, a job left `running` is reset to `pending`. Dependencies run only after their required stages are `done`.

**Current:** A job is `pending`, `running`, `done`, `blocked`, or `failed`. `blocked` means a known missing external precondition, such as a selected model being unavailable. Blocked jobs are made pending again periodically. An unexpected exception is retried after delays; there are three total attempts, then the job becomes `failed`.

**Current:** Stage outputs that use JSON publication write a temporary sibling and replace the final file only at completion. A cancelled replacement leaves the earlier published artifact available.

**Current:** ETA uses a per-stage, engine, and model moving average of prior audio-relative run time. It is absent until matching history exists.

## Important rules

**Current:** Normal app regeneration creates forced generated-content jobs. Its cancel route only touches those forced jobs. It must not cancel initial pipeline work. It can abort an active forced handler or remove its pending or blocked row.

**Current:** Localhost administrator tools can retry or cancel generic jobs. Generic cancellation does not interrupt a running job; an explicit queue abort hook is used only where the caller chooses it.

**Limit:** A failed or blocked dependency can leave dependents pending but unrunnable. They do not become finished work until recovery changes the dependency state.

**Limit:** Atomic publication protects the prior file, not every intermediate operation or process-level deletion race.

## Failure and recovery

**Current:** A stage handler can report a blocked reason for a missing model or other external prerequisite. Change the prerequisite or configuration and wait for the periodic recheck, or retry from the local administrator surface.

**Current:** Failed jobs expose an error and can be retried. Running jobs are not normally cancellable through generic MCP or admin cancellation.

## Related pages

- [Processing pipeline](../concepts/processing-pipeline.md)
- [Generated content](generated-content.md)
- [Recording lifecycle](recording-lifecycle.md)
- [API and events](api-and-events.md)
- [ADR 0005: Persistent dependency-aware jobs](../decisions/0005-persistent-dependency-aware-jobs.md)
- [ADR 0008: Model variants and atomic publication](../decisions/0008-model-variants-and-atomic-publication.md)
- [ADR 0014: Normalize completed audio](../decisions/0014-normalize-completed-audio.md)

## Source map

- [Stage dependency graph and queue](../../server/src/limitlesser/queue.py)
- [Stage list and pipeline orchestration](../../server/src/limitlesser/pipeline.py)
- [Job persistence](../../server/src/limitlesser/db.py)
- [Regeneration API](../../server/src/limitlesser/api/recordings.py)
