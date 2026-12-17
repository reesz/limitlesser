---
title: Local development
summary: Prepare a Mac checkout and use the current development entry points safely.
status: current
tags:
  - operations
  - development
  - macos
---

# Local development

## Prerequisites

Use a Mac with an Apple Silicon-oriented ML environment. The server needs Python 3.12 or later and `uv`. Install `ffmpeg`; the server uses it to normalize completed audio. Ollama is optional, but generated-content work needs a configured local LLM service and its models.

From the repository root, pull the default local Ollama models only after Ollama is running:

```bash
scripts/pull-models.sh
```

This pulls the default Qwen model and `embeddinggemma` from Ollama at `127.0.0.1:11434`. Speech recognition and Senko diarization can load or download their own dependencies on first use. `pyannote` is selectable in configuration but is not implemented; use Senko.

## Run the development server

Run this from the repository root:

```bash
scripts/dev.sh
```

The launcher runs `uv sync` and starts the server with source reload on `0.0.0.0:${PORT:-8420}`. This is LAN-accessible development mode, not a localhost-only production configuration. It warns when Ollama or the default model is unavailable; affected LLM jobs become blocked.

Use `/v1/health` to check the process and LLM detail. The health route is public. See [Running the server](running-the-server.md) for data and log locations.

## iOS and menu bar

Generate the Xcode project before iOS work:

```bash
cd ios
xcodegen generate
```

Open the generated project in Xcode, select the `Limitlesser` scheme, and run it on a simulator or a signed device. The project requires iOS 26 and Swift 6 strict concurrency.

Build the optional macOS menu-bar app from the repository root:

```bash
scripts/build-menubar.sh
```

It recreates `Packages/LimitlesserMenuBar/dist/LimitlesserMenuBar.app` and ad-hoc signs it. The app has no Dock icon. It reads local debug statistics and event hints at `localhost:8420` without an auth header. It is a local statistics and debug-UI link, not remote administration.

## Direct ingest, debug UI, and MCP

The server provides direct ingest for developer audio uploads. From the repository root, a localhost administrator can submit a file with the current defaults made explicit:

```bash
curl -X POST http://127.0.0.1:8420/v1/ingest \
  -F 'file=@/path/to/audio.m4a' \
  -F 'language_hint=de' \
  -F 'simulate_live=false' \
  -F 'live_engine=mac_batch'
```

`file` is required. `language_hint` defaults to `de`, `simulate_live` defaults to `false`, and `live_engine` defaults to `mac_batch`. `output_language` is optional. A localhost administrator may also provide `user_id` for an existing server user; a remote caller cannot choose another user.

This request creates a recording, normalizes audio, and can enqueue processing. It mutates server data and may cause model work. Use it only with data you are allowed to process and only against disposable or intentionally selected server data.

The local debug UI can inspect jobs, artifacts, logs, and configuration. MCP is a local Streamable HTTP service on the same server port. Both `/debug` and `/mcp` return `403` to non-local HTTP clients.

Do not treat developer tools as normal app APIs. Read [API reference](../reference/api.md) before scripting them.

## Related pages

- [Server operations](../server/operations.md)
- [iOS development, testing, and release](../app/development-testing-and-release.md)
- [Testing](testing.md)

## Source map

- [Development launcher](../../scripts/dev.sh)
- [Model pull script](../../scripts/pull-models.sh)
- [Menu-bar build script](../../scripts/build-menubar.sh)
- [Menu-bar package](../../Packages/LimitlesserMenuBar/Package.swift)
- [Menu-bar server monitor](../../Packages/LimitlesserMenuBar/Sources/MenuBarCore/ServerMonitor.swift)
- [Direct ingest route](../../server/src/limitlesser/api/ingest.py)
- [MCP server](../../server/src/limitlesser/mcp/server.py)
- [Shared iOS source](../../ios/Shared/AppLanguage.swift)
- [Widget bundle](../../ios/LimitlesserWidgets/LimitlesserWidgetsBundle.swift)
