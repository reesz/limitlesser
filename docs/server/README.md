---
title: Mac server
summary: The local server that stores recordings, processes audio, and serves the app.
status: current
tags:
  - server
  - handbook
---

# Mac server

The server is the durable processing service for Limitlesser. It accepts app work, owns the server copy of a recording, and publishes the timeline the app shows.

## Pages

- [Architecture](architecture.md): process boundaries and local services.
- [Recording lifecycle](recording-lifecycle.md): creation, upload, finish, and deletion.
- [Pipeline and jobs](pipeline-and-jobs.md): work graphs, retries, and publication.
- [Storage and artifacts](storage-and-artifacts.md): database records and files.
- [API and events](api-and-events.md): HTTP and WebSocket contracts.
- [Identity and configuration](identity-and-configuration.md): users, local administration, and settings.
- [Generated content](generated-content.md): speech, speakers, summaries, and search.
- [Operations](operations.md): running and maintaining the service.
- [Testing](testing.md): test tiers and fixtures.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Shared concepts](../concepts/)
- [iOS app](../app/)

## Source map

- [Application factory](../../server/src/limitlesser/api/app.py)
- [Pipeline orchestration](../../server/src/limitlesser/pipeline.py)
- [Server quickstart](../../server/README.md)
