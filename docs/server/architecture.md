---
title: Server architecture
summary: One local process, durable control data, recording files, and attached local tools.
status: current
tags:
  - server
  - architecture
---

# Server architecture

## Purpose

The server is one FastAPI process on the Mac. It receives recording data, keeps the durable server state, runs processing work one stage at a time, and offers the app, local administrator, and local MCP client different surfaces.

## Behavior

**Current:** SQLite is the control plane. It stores recording rows, users, folders, jobs, edits, speaker links, and embeddings. Each recording has a separate directory of audio and generated artifacts. The files are the content plane.

**Current:** The process starts the database, configuration holder, event hub, job queue, LLM client, optional Bonjour advertiser, REST routes, WebSockets, debug pages, and an MCP HTTP sub-application. The queue has one worker, so model and media work are serialized within this server process.

**Current:** The service normally listens on all interfaces on port 8420. Bonjour advertises the local service unless disabled in settings. The iOS app can discover it or use a configured address.

**Current:** The debug UI and MCP are mounted in the same process and port as the API. They are localhost-only surfaces. The normal API is the app surface; it is not restricted to localhost but requires an account key except where a route explicitly differs.

## Important rules

**Current:** A recording can have one owner. The normal API hides another owner's recording as `404`, instead of confirming that it exists.

**Limit:** This is one process, not a distributed queue or a multi-process worker system. A restart returns a recorded running job to pending state.

**Limit:** Local backends are the defaults, but this is not an unconditional offline guarantee. ASR and diarization packages may download models on first use, and LLM stages need a reachable configured local backend and its models.

## Related pages

- [Storage and artifacts](storage-and-artifacts.md)
- [Pipeline and jobs](pipeline-and-jobs.md)
- [API and events](api-and-events.md)
- [Trust and privacy](../architecture/trust-and-privacy.md)
- [ADR 0001: Local iOS app and Mac server](../decisions/0001-local-ios-app-and-mac-server.md)

## Source map

- [Application factory and mounted services](../../server/src/limitlesser/api/app.py)
- [Bonjour advertiser](../../server/src/limitlesser/bonjour.py)
- [Job queue](../../server/src/limitlesser/queue.py)
- [MCP server](../../server/src/limitlesser/mcp/server.py)
