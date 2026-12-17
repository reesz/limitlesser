---
title: Settings reference
summary: Settings grouped by owner, scope, and the time at which each setting takes effect.
status: current
tags:
  - reference
  - settings
  - configuration
---

# Settings reference

## Machine-global server settings

The server environment controls its data directory, host, port, and Bonjour behavior at process start. The launch scripts override the Uvicorn host and port: development reads unprefixed `PORT` and uses `0.0.0.0`; the login service uses `0.0.0.0:8420`. The current `Settings.port` drives Bonjour advertisement, so it can disagree with a custom development bind port.

The global `pipeline.yaml` controls the LLM backend and its endpoints plus default pipeline steps. A localhost administrator replaces the complete global configuration. LLM settings are machine-global.

## Per-user server settings

A bearer user saves a complete `steps` overlay. It changes that user's pipeline-step configuration but not global LLM transport settings. A queued job resolves its owner's settings when it begins execution, so a settings change can affect queued work that has not started.

## Live-session and recording snapshots

A live recording WebSocket resolves its owner configuration when it connects and keeps that snapshot for the connection lifetime. It does not receive later settings changes.

The generated-output language is copied into a recording at creation. It stays frozen for that recording until an explicit regeneration chooses a new output language. Do not state that all language or pipeline settings apply immediately.

## Per-device app settings

On iPhone and iPad, open **Settings → App icon** to change the Home Screen icon. On Mac, open the menu bar panel and click the icon next to the server address. Each device remembers its own choice. Spool is the default and stays the Finder icon for the Mac app.

The iOS app stores server URLs and preference order, microphone source, live engine, spoken-language hint, on-device transcription locale, generated-output language for future recordings, interface language, developer export, and Pendant preferences on that device. Microphone, live-engine, spoken-language, and on-device-locale choices apply to the next recording. Interface-language changes apply immediately to the SwiftUI root. The developer-export switch changes developer ZIP visibility in the share sheet immediately. Server discovery and reachability choose which saved server URL is active.

Pendant preferences and remembered peripheral UUID are local to the phone. They are operational settings, not a portable pairing credential. Enabling automatic cleanup immediately triggers an attempt to start eligible automatic cleanups; eligibility and all cleanup safety checks still apply.

## Related pages

- [Server identity and configuration](../server/identity-and-configuration.md)
- [iOS setup, settings, and identity](../app/setup-settings-and-identity.md)
- [Languages](../concepts/languages.md)
- [Pendant connection and device trust](../pendant/connection-and-device-trust.md)

## Source map

- [Server runtime settings](../../server/src/limitlesser/config.py)
- [Configuration routes](../../server/src/limitlesser/api/config_api.py)
- [Live-session snapshot](../../server/src/limitlesser/api/session_ws.py)
- [iOS server configuration](../../ios/Limitlesser/Config/ServerConfig.swift)
- [iOS settings UI](../../ios/Limitlesser/UI/SettingsSheet.swift)
- [Interface language settings](../../ios/Shared/AppLanguage.swift)
- [Pendant preferences](../../ios/Limitlesser/Pendant/PendantPreferences.swift)
