---
title: Processing pipeline
summary: Ordered server work that turns uploaded audio into published artifacts.
status: current
tags:
  - concept
  - processing
  - server
---

# Processing pipeline

## Behavior

**Current:** Completed audio is normalized and converted for later work. Final transcription and speaker separation both depend on that conversion. Their results are merged, then final chapter generation runs. The overall summary and final conversation map depend on that final chapter generation.

**Current:** Live work is separate. Finished live segments can be polished, then used for preliminary chapters and a preliminary conversation map before final audio processing completes.

**Current:** A stage can be pending, running, blocked, done, or failed. A blocked stage has an external missing precondition and is periodically made eligible for another attempt. An unexpected stage failure is automatically retried with delays, up to three total attempts.

**Current:** In the normal app, a user can request regeneration and cancel only the forced generated-content stages created by that request. Cancelling them leaves older published artifacts in place because a replacement is published atomically.

**Current:** The localhost-only administrator interface can retry or cancel generic non-running jobs. This is separate from normal app regeneration controls.

**Current:** Regeneration enqueues new generated-content work. The server estimates stage duration from past work for the same stage, engine, and model when it has enough history.

## Limits and unknowns

**Limit:** An estimated time is unavailable until a matching past duration exists, and it is an estimate rather than a deadline.

**Limit:** A failed dependency prevents dependent work from completing until recovery changes the dependency state.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Server pipeline and jobs](../server/pipeline-and-jobs.md)
- [Data flow](../architecture/data-flow.md)
- [Recording lifecycle](recording-lifecycle.md)
- [Transcripts](transcripts.md)
- [Generated content](generated-content.md)
- [iOS library, sessions, and playback](../app/library-sessions-and-playback.md)
- [iOS setup, settings, and identity](../app/setup-settings-and-identity.md)
- [ADR 0005: Persistent dependency-aware jobs](../decisions/0005-persistent-dependency-aware-jobs.md)
- [ADR 0011: Model-proposed, code-validated maps](../decisions/0011-model-proposed-code-validated-maps.md)
- [ADR 0014: Normalize completed audio](../decisions/0014-normalize-completed-audio.md)

## Source map

- [Pipeline orchestration](../../server/src/limitlesser/pipeline.py)
- [Persistent job queue](../../server/src/limitlesser/queue.py)
- [Recording API](../../server/src/limitlesser/api/recordings.py)
