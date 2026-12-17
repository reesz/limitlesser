---
title: Trust and privacy
summary: Current local trust boundaries, identity handling, and verification limits.
status: current
tags:
  - architecture
  - privacy
  - security
---

# Trust and privacy

## Purpose

This page states where personal recording data is kept and what the product does and does not verify.

## Behavior

**Current:** Processing runs on the configured Mac server. The app authenticates to non-local server endpoints with an anonymous bearer account key. The app stores that key in the iCloud-synchronised Keychain; the server stores a SHA-256 hash of it, not the bearer value.

**Current:** Server rows are scoped to the resolved user. A user cannot access another user's recordings, folders, speakers, or recording details through the normal API. Requests from localhost can use a server-administrator context without an account key.

**Current:** The server's debug and MCP administration surfaces accept only localhost clients. This does not make ordinary recording endpoints localhost-only.

**Current:** App microphone audio is kept in the app's Application Support area before and during upload. Server audio and processing artifacts are kept below the server data directory. Pendant capture bundles are stored locally on the phone before interpretation and can contain copied audio, protocol data, and diagnostics.

**Current:** Speaker profile photos are local to the app and are never uploaded.

## Important rules

**Limit:** The default LAN and Tailscale-style HTTP endpoints use plaintext unless the configured URL uses HTTPS. The bearer key and recording data therefore depend on the privacy and trustworthiness of that network path.

**Limit:** The account key identifies an account but is not user identity proof. Anyone who has the key can act as that account.

**Limit:** Capture-bundle verification checks the locally stored bundle structure, journal, pages, and recorded evidence. It does not cryptographically prove the Pendant's hardware identity, the device firmware, or the original truth of captured speech.

**Limit:** A saved Pendant UUID and valid operational response are not pairing
proof or cryptographic device identity. The separate cleanup phase is the only
path that can delete Pendant pages.

**Unknown:** The source reviewed here does not establish end-to-end encryption, remote backup encryption, or cryptographic attestation by the Pendant.

## Related pages

- [System overview](system-overview.md)
- [Identity](../concepts/identity.md)
- [Offline synchronization](../concepts/offline-sync.md)
- [Recording lifecycle](../concepts/recording-lifecycle.md)
- [Pendant recovery](../pendant/)
- [ADR 0001: Local iOS app and Mac server](../decisions/0001-local-ios-app-and-mac-server.md)
- [ADR 0006: Anonymous bearer identity](../decisions/0006-anonymous-bearer-identity.md)
- [ADR 0016: Durable capture before interpretation](../decisions/0016-durable-capture-before-interpretation.md)
- [ADR 0021: Operational Pendant device trust](../decisions/0021-operational-pendant-device-trust.md)
- [ADR 0022: Defer Pendant pairing experiments](../decisions/0022-defer-pendant-pairing-experiments.md)

## Source map

- [Account key storage](../../ios/Limitlesser/Config/AccountKey.swift)
- [Server connection settings](../../ios/Limitlesser/Config/ServerConfig.swift)
- [Server application](../../server/src/limitlesser/api/app.py)
- [Server authentication](../../server/src/limitlesser/api/auth.py)
- [App composition](../../ios/Limitlesser/AppModel.swift)
- [Capture bundle verifier](../../Packages/PendantRecovery/Sources/PendantCapture/BundleVerifier.swift)
