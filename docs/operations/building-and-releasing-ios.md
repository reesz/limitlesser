---
title: Building and releasing iOS
summary: Generate, sign, verify, test, and deliver the iOS app without risking user data.
status: current
tags:
  - operations
  - ios
  - release
---

# Building and releasing iOS

## Generate and build

Generate the project first:

```bash
cd ios
xcodegen generate
```

Build and test the `Limitlesser` scheme in Xcode or with `xcodebuild`. The current project targets iOS 26 and Swift 6 strict concurrency. Use an `iPhone 17 Pro` simulator for the repository's simulator commands.

## Device signing

Select a development team locally. The example app bundle identifier is `org.example.limitlesser`; the widget extension uses `org.example.limitlesser.widgets`.

Before an installation, verify the generated project, selected team, app and widget bundle identifiers, provisioning profile acceptance, target device UDID, and the resulting signature.

An in-place data-preserving over-install is distinct from uninstalling the app. Uninstalling removes the app container and is not a recovery installation method. For a conservative recovery procedure, use [Backups and safe installation](backups-and-safe-installation.md).

## TestFlight

Keep App Store Connect credentials in `ios/fastlane/.env` or another protected environment file. Do not put API-key identifiers, issuer identifiers, or `.p8` material in source, logs, reports, or chat.

Create the App Store Connect app record manually once. From the repository root, register or verify the bundle identifiers and app record, then return to the root before release:

```bash
(cd ios && fastlane bootstrap)
scripts/release-testflight.sh
```

The release lane generates the project, runs tests unless explicitly told otherwise, calculates the next TestFlight build number, archives with automatic signing, and uploads. Build numbers come from TestFlight for an upload; a build-only archive uses `1` in the lane.

## Related pages

- [iOS development, testing, and release](../app/development-testing-and-release.md)
- [Testing](testing.md)
- [Backups and safe installation](backups-and-safe-installation.md)

## Source map

- [XcodeGen project definition](../../ios/project.yml)
- [Fastlane app identity](../../ios/fastlane/Appfile)
- [Fastlane release lane](../../ios/fastlane/Fastfile)
- [TestFlight release wrapper](../../scripts/release-testflight.sh)
- [Device deployment script](../../scripts/deploy-phone.sh)
