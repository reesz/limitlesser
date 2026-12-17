---
title: Server testing
summary: Fast tests, real-model tests, contract fixtures, simulator work, and soak evidence.
status: current
tags:
  - server
  - testing
---

# Server testing

## Behavior

**Current:** Run the fast server suite from `server/` with `uv run pytest -m "not slow" -q`. It uses fake model engines and temporary data directories for API, database, queue, artifact, authentication, WebSocket, and configuration coverage.

**Current:** `uv run pytest -q` also includes tests marked `slow`. Those tests exercise real ASR, streaming, diarization, LLM, and pipeline paths. They can load or download models and are not a lightweight verification command.

**Current:** The suite covers resumable-upload serialization, path-safe client identifiers, owner-hidden routes, event delivery, database upgrade guards, queue retries and blocking, and highlight locking and hostile path cases.

**Current:** `scripts/export-api-fixtures.sh` starts the real API layer with fake engines and writes canonical JSON response fixtures for iOS DTO tests. `scripts/make-fixtures.sh` generates local test tones with FFmpeg. Real speech benchmarks require separate local recordings.

**Current:** Simulator E2E and soak work are separate repository workflows. Simulator scenarios use fixtures because they cannot prove real microphone or on-device speech behavior. Slow real-model tests and soak runs provide the available evidence for model and long-audio behavior.

## Limits and unknowns

**Limit:** Passing the fast suite does not validate installed model weights, external LLM availability, Bonjour networking, or a physical device.

**Unknown:** There is no automated long-term production soak scheduler in the server source inspected here.

## Related pages

- [Operations](operations.md)
- [iOS development, testing, and release](../app/development-testing-and-release.md)
- [Pipeline and jobs](pipeline-and-jobs.md)

## Source map

- [Pytest configuration](../../server/pyproject.toml)
- [API tests](../../server/tests/test_api.py)
- [Queue tests](../../server/tests/test_queue.py)
- [API fixture exporter](../../scripts/export-api-fixtures.sh)
- [Audio fixture generator](../../scripts/make-fixtures.sh)
- [Simulator test launcher](../../scripts/sim-e2e.sh)
