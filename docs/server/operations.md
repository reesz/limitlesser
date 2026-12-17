---
title: Server operations
summary: Local startup, data paths, models, health, local tools, and direct ingest.
status: current
tags:
  - server
  - operations
---

# Server operations

## Behavior

**Current:** From the repository root, `scripts/dev.sh` starts the development server on port 8420 with source reload. The launch-agent scripts install or remove a user service without development reload. Both use the same FastAPI application factory.

**Current:** The default data path is repository `data/`, not a home-directory Limitlesser folder. Override it with `LIMITLESSER_DATA_DIR`. The application log is under `data/logs/server.log`; a launch agent also writes its standard output and error files there.

**Current:** `scripts/pull-models.sh` pulls the default Ollama chat and embedding models after Ollama is running. ASR and diarization adapters load their model dependencies on demand. `/v1/health` is unauthenticated and shows LLM availability; `/v1/engines` needs normal authentication.

**Current:** Bonjour is enabled by default and can be disabled through the server setting. `/debug` exposes local diagnostic pages and `/mcp` exposes a local Streamable HTTP MCP service. Both are rejected for non-local HTTP clients.

**Current:** The server includes backfill tools for overviews and speaker matching. The developer direct-ingest endpoint accepts an audio upload, normalizes it, optionally simulates live work, and finishes it without a phone.

## Important rules

**Limit:** A healthy HTTP process does not mean configured LLM models are available. Check the LLM detail in health and resolve blocked jobs after fixing the backend or model.

**Limit:** The server defaults to local model backends but does not guarantee that a new installation works without downloads or a running LLM service.

## Related pages

- [Server architecture](architecture.md)
- [Pipeline and jobs](pipeline-and-jobs.md)
- [Identity and configuration](identity-and-configuration.md)
- [Testing](testing.md)

## Source map

- [Development launcher](../../scripts/dev.sh)
- [Model pull script](../../scripts/pull-models.sh)
- [Launch-agent installer](../../scripts/install-service.sh)
- [Overview backfill tool](../../server/src/limitlesser/tools/backfill_overviews.py)
- [Speaker backfill tool](../../server/src/limitlesser/tools/backfill_speakers.py)
- [Direct ingest route](../../server/src/limitlesser/api/ingest.py)
