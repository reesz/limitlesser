# PendantRecovery vendoring

This package is vendored from:

- Source checkout: sibling repository at `../limitlesser-unlimiter` by default (override with `PENDANT_SOURCE_REPO`)
- Source commit: `9a8a21aac2105b3b7ea04bad7471e8f8e157a939`
- Copied directories/files: `Package.swift`, `Sources/`, `Tests/`, and `Fixtures/`

The package was synced with:

```sh
PENDANT_SOURCE_REPO="${PENDANT_SOURCE_REPO:-../limitlesser-unlimiter}"
git -C "$PENDANT_SOURCE_REPO" archive 9a8a21aac2105b3b7ea04bad7471e8f8e157a939 Package.swift Sources Tests Fixtures | tar -x -C Packages/PendantRecovery
```

Limitlesser-specific changes must land in this vendored package first and be
reconciled upstream deliberately in a separate change.
