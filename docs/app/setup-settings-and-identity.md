---
title: iOS setup, settings, and identity
summary: Server selection, anonymous account identity, permissions, and app-level settings.
status: current
tags:
  - ios
  - settings
  - identity
---

# iOS setup, settings, and identity

## Purpose

Settings choose how this app finds a server, identifies its user, captures live text, and presents the interface.

## Behavior

**Current:** Bonjour discovery lists local servers advertising the Limitlesser service. A user can also enter a server URL. Bare host names and addresses are normalized to HTTP and port 8420 when they have no scheme or HTTP port.

**Current:** The saved URL list is ordered. The app probes the preferred local-network address first, uses a reachable fallback such as a Tailscale address, and returns to the preferred address when it becomes healthy again.

**Current:** On first use, the app creates a random 256-bit anonymous account key and stores it in the synchronised iCloud Keychain. HTTP requests carry it as bearer authentication. A display name is saved through the server account settings.

**Current:** Settings expose microphone and speech-recognition permission state, a system-settings shortcut, microphone source choice, live engine choice, a spoken-language hint, on-device transcription locale, generated-output language, interface language, and a developer-export switch. Pipeline engine and per-step settings load from the reachable server.

**Current:** The four language axes are separate: interface language, on-device live-transcription locale, spoken-language hint, and generated-output language. Their meaning and recording-level snapshot rule belong to [Languages](../concepts/languages.md).

## Important rules

**Current:** The account key is an anonymous possession key. It is not a password, person identity, or encryption key.

**Limit:** The app permits plain HTTP for local-network and Tailscale server access. The private-network boundary is therefore a trust requirement, not transport encryption. See [Trust and privacy](../architecture/trust-and-privacy.md).

**Limit:** Losing the synchronised account key makes the app a new server user. The old library is not automatically recovered.

## Related pages

- [Identity](../concepts/identity.md)
- [Languages](../concepts/languages.md)
- [Offline synchronization](../concepts/offline-sync.md)
- [Localization](localization.md)
- [Recording and live transcription](recording-and-live-transcription.md)
- [ADR 0006: Anonymous bearer identity](../decisions/0006-anonymous-bearer-identity.md)

## Source map

- [Server configuration](../../ios/Limitlesser/Config/ServerConfig.swift)
- [Server discovery](../../ios/Limitlesser/Networking/Discovery.swift)
- [Account-key storage](../../ios/Limitlesser/Config/AccountKey.swift)
- [Permission manager](../../ios/Limitlesser/Config/PermissionsManager.swift)
- [Settings interface](../../ios/Limitlesser/UI/SettingsSheet.swift)
- [App transport and Bonjour declarations](../../ios/project.yml)
