---
title: Server identity and configuration
summary: Anonymous bearer users, local administration, global engine settings, and per-user step settings.
status: current
tags:
  - server
  - identity
  - configuration
---

# Server identity and configuration

## Behavior

**Current:** A bearer value is accepted only when it has the expected account key prefix and minimum length. The server SHA-256 hashes it, stores the hash, and creates or resolves the corresponding user. The bearer value itself is not stored as the user key.

**Current:** The first created bearer user is the administrator. When that happens, existing owner-less legacy recordings can be claimed for that user. Localhost with no bearer has a server-administrator context with all-user access, but has no normal user profile. Local administration can reassign data between users, subject to speaker-name collision handling.

**Current:** The global configuration file holds the LLM backend and default steps. The localhost administrator can replace this complete configuration. For a normal bearer user, configuration updates store a complete per-user `steps` overlay. The global LLM settings remain global.

**Current:** A queued job resolves configuration for its recording owner when it executes. A settings change can therefore affect queued work not yet started. A live WebSocket session resolves that owner configuration once at connection and uses the snapshot for the session lifetime.

**Current:** A recording stores its requested generated-output language at creation. Regeneration can set a new value for that recording. This is separate from the live session configuration rule.

## Important rules

**Limit:** The account key is anonymous possession authentication, not a login, person identity, encryption key, or encrypted transport. Plain HTTP can be used on the local network.

**Current:** Debug and MCP are intentionally localhost administrator surfaces. They have all-user recording, job, and configuration authority. The rule is to never expose them to non-local clients.

## Failure and recovery

**Current:** An invalid or missing remote bearer receives `401`; a valid new bearer creates a new user. Losing a key does not automatically recover that user's previous data.

**Limit:** User reassignment can be blocked when both users have a speaker with the same name. Rename one before retrying.

## Related pages

- [Identity](../concepts/identity.md)
- [Languages](../concepts/languages.md)
- [API and events](api-and-events.md)
- [iOS setup, settings, and identity](../app/setup-settings-and-identity.md)
- [ADR 0006: Anonymous bearer identity](../decisions/0006-anonymous-bearer-identity.md)

## Source map

- [Bearer resolution](../../server/src/limitlesser/api/auth.py)
- [Configuration routes](../../server/src/limitlesser/api/config_api.py)
- [Per-user configuration merge](../../server/src/limitlesser/config.py)
- [User persistence and reassignment](../../server/src/limitlesser/db.py)
- [Live-session configuration snapshot](../../server/src/limitlesser/api/session_ws.py)
