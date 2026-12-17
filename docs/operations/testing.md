---
title: Testing
summary: Current commands for server, package, iOS, localization, and documentation checks.
status: current
tags:
  - operations
  - testing
  - verification
---

# Testing

Run commands from the repository root unless a command changes directory.

## Server

Fast tests exclude marked real-model tests:

```bash
cd server && uv run pytest -m "not slow" -q
```

The full suite includes slow tests:

```bash
cd server && uv run pytest -q
```

**Risk:** Slow tests can load or download models and exercise real ASR, diarization, LLM, and pipeline work. They are not a lightweight local check.

## Swift packages

```bash
swift test --package-path Packages/PendantRecovery
swift test --package-path Packages/LimitlesserMenuBar
```

The Pendant package has protocol, capture, BLE, and command-line test targets. The menu-bar package tests its local server-statistics parsing and endpoint logic.

## iOS

Generate the project, then run focused tests or the scheme test bundle. A standard simulator command is:

```bash
cd ios && xcodegen generate
xcodebuild -project Limitlesser.xcodeproj -scheme Limitlesser -destination 'platform=iOS Simulator,name=iPhone 17 Pro' test
```

Run a focused test by adding `-only-testing:LimitlesserTests/TestClass/testName` to the same command.

From the repository root, the simulator E2E workflow is:

```bash
scripts/sim-e2e.sh
```

It needs a running development server and can change local server test data, so do not use it as a read-only check.

**Limit:** A simulator cannot prove real microphone capture or on-device speech recognition. A physical device test remains necessary for those behaviors.

## Localization and documentation

Build the iOS project once before the localization membership check. Then run:

```bash
python3 scripts/check-i18n.py
```

If it reports extracted keys that are missing from the catalog, run `python3 scripts/check-i18n.py --sync`, add German translations, then rerun the check.

Validate canonical documentation:

```bash
python3 scripts/check-docs.py
```

The `docs-check` pre-commit hook runs `python3 scripts/check-docs.py` when a
canonical Markdown page, either entry README, the checker, or its tests change.

To run the current configured hooks from the repository root, use:

```bash
pre-commit run --all-files
```

Those hooks cover documentation validation, server formatting and fast tests,
Swift formatting and linting, and iOS localization where their file filters
apply.

## Related pages

- [Server testing](../server/testing.md)
- [iOS development, testing, and release](../app/development-testing-and-release.md)
- [Troubleshooting](troubleshooting.md)

## Source map

- [Server test configuration](../../server/pyproject.toml)
- [Pendant package manifest](../../Packages/PendantRecovery/Package.swift)
- [Menu-bar package manifest](../../Packages/LimitlesserMenuBar/Package.swift)
- [Simulator E2E script](../../scripts/sim-e2e.sh)
- [Development-server script check](../../scripts/test-dev.sh)
- [Localization check](../../scripts/check-i18n.py)
- [Documentation checker](../../scripts/check-docs.py)
- [Pre-commit configuration](../../.pre-commit-config.yaml)
