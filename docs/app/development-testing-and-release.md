---
title: iOS development, testing, and release
summary: XcodeGen project generation, language and concurrency requirements, test coverage, simulator limits, and TestFlight release flow.
status: current
tags:
  - ios
  - development
  - release
---

# iOS development, testing, and release

## Purpose

The iOS project is generated, tested, and released from the repository's iOS and script entry points.

## Behavior

**Current:** XcodeGen reads `ios/project.yml` to generate the Xcode project. The project targets iOS 26, uses Swift 6 with complete strict concurrency checking, and builds the app, unit-test bundle, and widget extension.

**Current:** Unit tests cover API decoding and authentication, account keys, audio conversion, live-segment assembly, event handling, store and sync behavior, timelines, playback, share documents, localization, and Pendant integrations. Bundled audio and JSON fixtures support deterministic tests.

**Current:** Run `python3 scripts/check-i18n.py` for the iOS localization gate. It checks translated German catalog entries, compiler-extracted localization-key membership when this checkout has build data, and unlocalized main-app Swift prose. Without build data it reports that the membership check was skipped, so build once and run it again. For missing extracted keys, run `python3 scripts/check-i18n.py --sync`, then add the German translations. Pre-commit runs this gate for iOS Swift and catalog changes.

**Current:** A debug simulator scenario feeds a bundled audio fixture through the app path and checks server-side output. It is an integration aid, not a substitute for hardware verification.

**Current:** The TestFlight lane generates the project, runs tests unless told otherwise, archives with automatic signing, and uploads only after App Store Connect credentials and app record are available. The release wrapper invokes that lane.

**Current:** Device builds use automatic signing with a locally selected development team. The project has an app target and a `LimitlesserWidgets` extension target that supplies the recording Live Activity.

## Limits and unknowns

**Limit:** The Simulator cannot validate on-device transcription availability or a real microphone. It cannot replace an on-device recording and transcription test.

**Limit:** TestFlight upload needs external App Store Connect credentials and a pre-existing App Store Connect app record. The repository cannot establish those prerequisites by itself.

**Unknown:** Source alone does not prove a completed App Store review or a device installation outcome.

## Related pages

- [App architecture](architecture.md)
- [Recording and live transcription](recording-and-live-transcription.md)
- [Localization](localization.md)
- [Recording lifecycle](../concepts/recording-lifecycle.md)

## Source map

- [XcodeGen project definition](../../ios/project.yml)
- [Fastlane app identity](../../ios/fastlane/Appfile)
- [Fastlane release lane](../../ios/fastlane/Fastfile)
- [TestFlight release wrapper](../../scripts/release-testflight.sh)
- [Device build and installation script](../../scripts/deploy-phone.sh)
- [Simulator end-to-end script](../../scripts/sim-e2e.sh)
- [Debug E2E scenario](../../ios/Limitlesser/E2EScenario.swift)
- [Smoke test entry point](../../ios/LimitlesserTests/SmokeTests.swift)
- [Widget extension](../../ios/LimitlesserWidgets/LimitlesserWidgetsBundle.swift)
- [Localization check](../../scripts/check-i18n.py)
- [Pre-commit configuration](../../.pre-commit-config.yaml)
