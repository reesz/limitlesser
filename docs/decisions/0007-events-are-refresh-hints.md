---
title: Events are refresh hints
summary: Treat server events as prompts to refetch authoritative REST data, not as a replayable data stream.
status: current
tags:
  - events
  - sync
  - api
decision: 7
date: 2026-08-15
decision_status: accepted
---

# Events are refresh hints

## Context

The app needs timely updates without treating each socket message as complete durable state.

## Decision

Give each global-event WebSocket subscriber its own bounded in-memory per-subscriber 1,000-item queue. It drops that subscriber's oldest event when full and has no replay. Recording events are owner-filtered before delivery. The app refetches REST library or timeline data on an event and also performs regular synchronization.

## Reasons

The REST response is the authority for assembled data. Per-subscriber queues can stay bounded without becoming another source of state or exposing another user's recording event.

## Consequences

- Benefit: Event handling stays small and the app refreshes authoritative data. Operational cost: Events cause extra requests and freshness is eventual when messages drop or connections fail.

## Rejected alternatives

- Use replayable event history as client state. The app instead refetches authoritative REST data after notifications and performs regular synchronization.
- Use the recording-session socket as the global event stream. The session socket is a separate live bridge; global folder and speaker changes use global refresh pings.

## Related pages

- [Offline synchronization](../concepts/offline-sync.md)
- [Data flow](../architecture/data-flow.md)
- [Server API and events](../server/api-and-events.md)
- [iOS offline synchronization and storage](../app/offline-sync-and-storage.md)

## Evidence

- [Server application](../../server/src/limitlesser/api/app.py) and [session WebSocket](../../server/src/limitlesser/api/session_ws.py) show the separate global and session channels.
- [Sync engine](../../ios/Limitlesser/Store/SyncEngine.swift) shows event-driven and regular refreshes.
