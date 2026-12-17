---
title: Identity
summary: Anonymous account keys, server user isolation, and local administration.
status: current
tags:
  - concept
  - identity
  - privacy
---

# Identity

## Behavior

**Current:** The app creates a random 256-bit anonymous account key on first use. It stores that key in the synchronised iCloud Keychain, which lets devices using the same iCloud Keychain present the same key.

**Current:** The app sends the key as bearer authentication. The server hashes it with SHA-256, creates or resolves a user from the hash, and scopes recordings, folders, and speakers to that user.

**Current:** Localhost without a bearer key has a server-administrator context with all-user access. It is intended for local server administration, not for a normal app account.

## Failure and recovery

**Limit:** If the key is lost, for example after a reinstall without its synchronised Keychain value, the server treats the app as a new user. The existing library is not automatically recovered by a new key.

**Limit:** This is an anonymous possession key, not a user login, proof of person, or encryption key.

**Limit:** A Pendant source key and saved peripheral UUID identify retained
operational evidence. Neither is a cryptographic device identity or portable
pairing credential.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Server identity and configuration](../server/identity-and-configuration.md)
- [Trust and privacy](../architecture/trust-and-privacy.md)
- [Offline synchronization](offline-sync.md)
- [Folders](folders.md)
- [Speakers](speakers.md)
- [iOS setup, settings, and identity](../app/setup-settings-and-identity.md)
- [Pendant connection and device trust](../pendant/connection-and-device-trust.md)
- [ADR 0006: Anonymous bearer identity](../decisions/0006-anonymous-bearer-identity.md)
- [ADR 0012: Per-user speaker fingerprints](../decisions/0012-per-user-speaker-fingerprints.md)
- [ADR 0021: Operational Pendant device trust](../decisions/0021-operational-pendant-device-trust.md)
- [ADR 0022: Defer Pendant pairing experiments](../decisions/0022-defer-pendant-pairing-experiments.md)

## Source map

- [Account key storage](../../ios/Limitlesser/Config/AccountKey.swift)
- [Server authentication](../../server/src/limitlesser/api/auth.py)
- [Recording API ownership checks](../../server/src/limitlesser/api/recordings.py)
- [Server database](../../server/src/limitlesser/db.py)
