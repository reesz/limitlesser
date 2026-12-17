# Limitlesser

Limitlesser records conversations in a native iOS app and processes completed
audio on a local Mac server. The optional Pendant can provide recoverable audio
evidence for import.

Read the [canonical handbook](docs/README.md) for the current architecture,
feature behavior, setup, operations, limits, and decisions.

## Local setup for this snapshot

This source tree starts with fresh history. Keep recordings, speaker vectors,
capture bundles, signing credentials and account configuration outside Git.
Check staged changes before committing. The ignore rules cover common local files.

The example bundle prefix is `org.example`. For device builds choose a unique
prefix consistently for the app, widgets and server APNs configuration. Select
your signing team locally. Pass `TEAM` and `UDID` to `scripts/deploy-phone.sh`
when installing. A different bundle ID creates a separate app with separate data.

Run `scripts/make-fixtures.sh` with FFmpeg installed before running server tests.
For iOS simulated audio, run it before generating the Xcode project. The script
creates local test tones for decoding and duration checks. Speech recognition
benchmarks require separate local speech samples. Speaker tests that require
private embeddings skip when the local fixture is absent.

## Quickstart

From the repository root, prepare and run the local server:

```bash
scripts/pull-models.sh
scripts/dev.sh
```

The default data directory is repository-local `data/`, unless
`LIMITLESSER_DATA_DIR` overrides it. Generate the iOS project before opening it
in Xcode:

```bash
cd ios && xcodegen generate
```

## Current boundaries

Completed audio produces transcripts, titles, overview and key points, embeddings, and a conversation tree.
Highlight timestamps are created separately and later receive timeline context.
See the [processing pipeline](docs/concepts/processing-pipeline.md) for the dependency and retry rules.

Configuration is split between machine-global server backend settings and
per-user pipeline-step settings. See [settings](docs/reference/settings.md).

`/v1/health` is public. Other remote protected routes require a bearer account
key. pyannote is not implemented in the current server; use Senko diarization.

## Checks

```bash
python3 scripts/check-docs.py
(cd server && uv run pytest -m "not slow" -q)
swift test --package-path Packages/PendantRecovery
```

For build, release, troubleshooting, device, and data-safety procedures, use
the [operations handbook](docs/operations/README.md).
