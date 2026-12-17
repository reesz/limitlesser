---
title: Running the server
summary: Start, observe, restart, and safely stop the local Mac server.
status: current
tags:
  - operations
  - server
  - launchd
---

# Running the server

## Choose a mode

For ad-hoc development, run `scripts/dev.sh` from the repository root. It reloads source changes and binds all interfaces on port 8420 by default.

For a login service, run:

```bash
scripts/install-service.sh
```

It creates a user launchd agent on port 8420. The agent uses `RunAtLoad` and `KeepAlive`; it does not use development reload. It binds `0.0.0.0`, so protect the network path and do not expose the local administrator surfaces.

To remove the agent, run:

```bash
scripts/uninstall-service.sh
```

This bootouts and removes the plist. It does not remove recordings, the database, artifacts, or logs.

## Configuration and dependencies

The default data directory is the repository `data/` directory. Set `LIMITLESSER_DATA_DIR` to use a different data directory before the process starts. `scripts/dev.sh` reads the unprefixed `PORT` environment variable, but hardcodes its host binding to `0.0.0.0`. The login-service installer hardcodes both `0.0.0.0` and port 8420.

The server `Settings` object has `LIMITLESSER_HOST` and `LIMITLESSER_PORT` values, but the two launchers pass their own host and port to Uvicorn. The current `Settings.port` is used for Bonjour advertisement. Therefore a custom development `PORT` can make the bound port and advertised port disagree. Use matching defaults or verify both before relying on Bonjour.

Ollama defaults to `127.0.0.1:11434`. Pull the default Qwen and embedding models with `scripts/pull-models.sh`. ASR and diarization may need a first-use model load or download. A running HTTP server can still have blocked LLM work when the backend or model is unavailable.

Bonjour advertises the service unless the server setting disables it. The iOS app can discover this service or use a saved URL.

## Observe and restart

Check public health:

```bash
curl http://127.0.0.1:8420/v1/health
```

The application log is `data/logs/server.log` under the active data directory. The launchd agent also writes `data/logs/launchd.out.log` and `data/logs/launchd.err.log` in the repository data directory.

Restart a login service by booting it out and installing it again. A process restart stops Bonjour, the worker, MCP lifecycle work, and the database cleanly through the application shutdown path. Persistent jobs left `running` are returned to `pending` at startup. Do not kill a process as a normal shutdown method.

## Back up before maintenance

Stop the service before copying its data. SQLite WAL mode means a live backup needs `limitlesser.db`, `limitlesser.db-wal`, and `limitlesser.db-shm` together. The data directory also contains recording files, artifacts, `pipeline.yaml`, and logs. See [Data and artifacts](../reference/data-and-artifacts.md).

## Related pages

- [Server architecture](../server/architecture.md)
- [Server operations](../server/operations.md)
- [Data and artifacts](../reference/data-and-artifacts.md)
- [Troubleshooting](troubleshooting.md)

## Source map

- [Launch-agent installer](../../scripts/install-service.sh)
- [Launch-agent uninstaller](../../scripts/uninstall-service.sh)
- [Runtime settings](../../server/src/limitlesser/config.py)
- [Application lifecycle](../../server/src/limitlesser/api/app.py)
- [Logging setup](../../server/src/limitlesser/logging_setup.py)
- [Server database](../../server/src/limitlesser/db.py)
