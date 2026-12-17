---
title: Server API and events
summary: REST groups, live and event sockets, authorization, idempotency, and delivery limits.
status: current
tags:
  - server
  - api
  - events
---

# Server API and events

## Behavior

**Current:** `/v1` provides account profile, recordings, audio, live text, timeline, artifacts, edits, folders, speakers, highlights, search, regeneration, configuration, engine catalog, health, and developer ingest. Recording audio playback uses HTTP range support. Developer ZIP returns the whole recording directory.

**Current:** The recording session WebSocket accepts a user-scoped recording and exchanges live audio/text activity. The events WebSocket is a global feed filtered by recording owner for normal users. Folder and speaker changes use global refresh pings without a recording identifier, so clients refetch their already-scoped list.

**Current:** A normal remote request needs a valid bearer account key. Routes that access an owned resource return `404` when the resource is absent or is owned by another user. A create with a repeated client recording identifier is idempotent for its owner; cross-owner reuse conflicts. Imported highlight identifiers are also idempotent at the same millisecond and conflict when the time differs.

**Current:** `/v1/health` is deliberately unauthenticated. It reports service and LLM-backend health, including the configured data directory. Do not infer that every `/v1` route is unauthenticated from this exception.

**Current:** `/debug` and `/mcp` are blocked for non-local HTTP clients. The debug UI can inspect and rerun work. MCP provides local recording, transcript, job, log, and configuration tools on the same server port.

**Current:** Audio upload uses a byte `offset` query parameter. Its final chunk
uses the nonstandard `X-Upload-Complete: true` header. This is a project
contract, not a standard resumable-upload protocol, so the iOS client and
server implementation must match on both sides.

## Important rules

**Current:** Events are in-memory hints, not a replayable event log. Each subscriber queue holds at most 1,000 events. When full, it drops the oldest event. A reconnect starts with no replay, so an event client must refresh authoritative REST data.

**Limit:** The events socket caches a recording owner for the socket lifetime. A
local administrator reassignment does not invalidate that cache or close the
socket. Clients must reconnect after local administrator reassignment before
using events as ownership-scoped refresh hints.

**Limit:** The timeline is the assembled app-facing view. Generic artifact and MCP selection may pick lexicographically first variants rather than the timeline's newest file, so a direct artifact read can differ from the timeline.

## Failure and recovery

**Current:** An unauthenticated remote WebSocket is closed with `4401`; an unknown or foreign recording session is closed with `4404`. An HTTP remote caller without a key receives `401`.

**Limit:** Event delivery cannot prove a client saw a change. Treat a socket message as permission to refresh, not as the state change itself.

## Related pages

- [Identity and configuration](identity-and-configuration.md)
- [Storage and artifacts](storage-and-artifacts.md)
- [Offline synchronization](../concepts/offline-sync.md)
- [iOS offline synchronization and storage](../app/offline-sync-and-storage.md)
- [ADR 0007: Events are refresh hints](../decisions/0007-events-are-refresh-hints.md)

## Source map

- [Recording routes](../../server/src/limitlesser/api/recordings.py)
- [iOS upload client](../../ios/Limitlesser/Networking/APIClient.swift)
- [Configuration and health routes](../../server/src/limitlesser/api/config_api.py)
- [WebSocket routes](../../server/src/limitlesser/api/session_ws.py)
- [Event hub and local-surface middleware](../../server/src/limitlesser/api/app.py)
- [Local administrator reassignment](../../server/src/limitlesser/debugui/routes.py)
- [MCP tools](../../server/src/limitlesser/mcp/server.py)
