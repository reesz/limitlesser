---
title: API reference
summary: Route groups, WebSocket roles, authorization boundaries, idempotency, and refresh contracts.
status: current
tags:
  - reference
  - api
  - websocket
---

# API reference

## Access rules

`/v1/health` is the only unauthenticated route under `/v1`. Other remote `/v1` routes and both WebSockets require an `Authorization: Bearer` account key. FastAPI also exposes its generated public documentation routes: `/openapi.json`, `/docs`, `/docs/oauth2-redirect`, and `/redoc`. `127.0.0.1` and `::1` without a bearer key receive the all-user server-administrator context.

`/debug` and `/mcp` are local-only administration surfaces and return `403` to remote clients. Foreign owned HTTP resources, including recordings, folders, speakers, and highlights, are deliberately hidden as `404`, rather than confirming that they exist. An inaccessible recording session WebSocket closes with `4404`.

## Route groups

`/v1` contains account profile, recording create/list/detail/delete, audio upload and playback, offline live-text handoff, finish, timeline, artifacts, developer ZIP, edits, folders, speakers, highlights, search, title generation, regeneration, configuration, engine catalog, health, and developer ingest.

A recording's speakers carry a `state` (`linked`, `suggested`, `unassigned`), the link `origin` (`human`, `auto`, `claim`), the `agreement` share, and a suggestion (`suggested_speaker_id`, `suggested_name`, `suggested_similarity`). Speaker rows also carry speech density (`paragraphs`, `words_per_second`, `fragment_share`), the `suspect_noise` hint and `noise_kept`; `state` can be `noise` or `empty` (nothing of the voice is left in the transcript). Speaker edits accept the fields `name`, `new_name`, `speaker_id`, `reject` (value: the speaker id that is not this voice), `noise` (`1`/`0`) and `noise_kept` (`1`/`0`). Paragraph edits return and store `anchor_t0`; a paragraph speaker edit with value `noise` marks that span as silence.

`/debug` is the localhost diagnostic UI for jobs, recordings, artifacts, logs, users, and full server configuration. `/mcp` mounts local recording, transcript, job, log, and configuration tools. These are not remote management endpoints.

## WebSockets and refresh

`/v1/recordings/{id}/session` is a user-scoped live-recording session. It accepts live audio and text activity and resolves the recording owner's configuration once when the socket connects.

`/v1/events` is an owner-filtered change feed for recording events. Global folder and speaker refresh pings intentionally have no recording identifier and go to every authenticated event client, which must refetch its already scoped list. Events are lossy, in-memory refresh hints; reconnects have no replay and a full queue drops oldest events. Clients must refetch the library or timeline after an event or reconnect.

**Limit:** The socket caches a recording owner for its lifetime. After a local
administrator reassigns a recording, the old owner can receive later refresh
hints and the new owner can miss them until reconnect. Reconnect affected
event clients, then refetch authoritative REST data. Normal event filtering is
still owner-filtered until that reassignment edge case occurs.

## Delivery contracts

Creating a recording with the same client identifier is idempotent for its owner. A different owner using that identifier gets a conflict. An imported highlight client identifier is idempotent when the timestamp matches to the nearest millisecond; a different timestamp returns `409`.

Audio uploads use a byte `offset` query parameter and return the accepted byte
count. Their final chunk uses `X-Upload-Complete: true`. This is not a standard
resumable-upload protocol: both the iOS client and server must match the query
parameter and header contract. `416` means the requested offset is beyond the
server length and is useful for resuming correctly. `422` means an invalid
request, invalid live line, unknown artifact stage, or undecodable completed
audio. Correct the request or data before retrying.

## Related pages

- [Server API and events](../server/api-and-events.md)
- [Identity](../concepts/identity.md)
- [Offline synchronization](../concepts/offline-sync.md)
- [Status values](status-values.md)

## Source map

- [Application routing and local-only middleware](../../server/src/limitlesser/api/app.py)
- [Bearer authorization](../../server/src/limitlesser/api/auth.py)
- [Recording routes](../../server/src/limitlesser/api/recordings.py)
- [iOS upload client](../../ios/Limitlesser/Networking/APIClient.swift)
- [Configuration and health routes](../../server/src/limitlesser/api/config_api.py)
- [WebSocket routes](../../server/src/limitlesser/api/session_ws.py)
- [Local administrator reassignment](../../server/src/limitlesser/debugui/routes.py)
- [MCP service](../../server/src/limitlesser/mcp/server.py)
