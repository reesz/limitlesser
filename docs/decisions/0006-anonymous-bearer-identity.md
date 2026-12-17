---
title: Anonymous bearer identity
summary: Use a random bearer key for user scope and allow key-free administration only from localhost.
status: current
tags:
  - identity
  - security
  - privacy
decision: 6
date: 2026-08-15
decision_status: accepted
---

# Anonymous bearer identity

## Context

The local server needs simple user isolation without a hosted account service. Local administrator tools need all-user access without becoming remote administration endpoints.

## Decision

Generate a random anonymous bearer key in the app. Store only its SHA-256 hash in the server database and scope normal data by the resolved user. Permit a key-free administrator context only for exact localhost requests, and deny remote debug and MCP administration.

## Reasons

The key gives simple possession-based user isolation. Exact localhost administration keeps local maintenance separate from normal app access.

## Consequences

- Benefit: Local user isolation and administration need no account service. Operational cost: Authentication depends on key possession; a lost key does not automatically recover the old library, although a localhost administrator may manually reassign data between users and duplicate speaker names can block that operation. Plain HTTP on a trusted LAN also exposes that trust boundary.

## Rejected alternatives

- Use Sign in with Apple. The multi-user design considered it and selected the Keychain account key instead.
- Keep the earlier trusted-LAN design with no normal remote authentication. The original design listed authentication as a non-goal; the multi-user design replaced that boundary with bearer-scoped access.

## Related pages

- [Identity](../concepts/identity.md)
- [Trust and privacy](../architecture/trust-and-privacy.md)
- [Server identity and configuration](../server/identity-and-configuration.md)
- [iOS setup, settings, and identity](../app/setup-settings-and-identity.md)

## Evidence

- [Account-key storage](../../ios/Limitlesser/Config/AccountKey.swift), [authentication](../../server/src/limitlesser/api/auth.py), and [server application](../../server/src/limitlesser/api/app.py) show key generation, hashing, and localhost-only administration.
- [Debug user reassignment](../../server/src/limitlesser/debugui/routes.py) and [user reassignment storage](../../server/src/limitlesser/db.py) show manual recovery and its speaker-name collision limit.
