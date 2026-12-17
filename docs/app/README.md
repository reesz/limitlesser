---
title: iOS app handbook
summary: The native iOS app's composition, recording, library, storage, sharing, localization, and delivery boundaries.
status: current
tags:
  - ios
  - app
  - handbook
---

# iOS app handbook

The iOS app captures audio, keeps a local library mirror, and presents server results. The Mac server owns final processing. The shared meaning of user-visible data is documented in [Shared concepts](../concepts/).

- [App architecture](architecture.md): startup, dependencies, persistent storage, and app-lifetime services.
- [Setup, settings, and identity](setup-settings-and-identity.md): server discovery, account key, permissions, and user settings.
- [Recording and live transcription](recording-and-live-transcription.md): capture, live text, highlights, and stop behavior.
- [Library, sessions, and playback](library-sessions-and-playback.md): library state, detail views, search, edits, and audio playback.
- [Offline sync and storage](offline-sync-and-storage.md): the local mirror, outbox, refresh guards, and files.
- [Sharing and export](sharing-and-export.md): cache-first exports and supported options.
- [Localization](localization.md): interface language and catalogs.
- [Development, testing, and release](development-testing-and-release.md): project generation, tests, simulator limits, and delivery.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Data flow](../architecture/data-flow.md)
- [Trust and privacy](../architecture/trust-and-privacy.md)
- [Offline synchronization](../concepts/offline-sync.md)

## Source map

- [App entry point](../../ios/Limitlesser/LimitlesserApp.swift)
- [App composition](../../ios/Limitlesser/AppModel.swift)
- [XcodeGen project definition](../../ios/project.yml)
