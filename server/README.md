# limitlesser-server

The local Mac server accepts completed recordings and runs the processing
pipeline for the Limitlesser iOS app.

## Quickstart

From the repository root:

```bash
scripts/pull-models.sh
scripts/dev.sh
```

Data is repository-local `data/` by default. Set `LIMITLESSER_DATA_DIR` to use
another directory. `/v1/health` is public; other remote protected routes need
an `Authorization: Bearer` account key. Pyannote is not implemented in the
current server; use Senko diarization.

## Checks

```bash
cd server && uv run pytest -m "not slow" -q
```

For durable details, read [`storage and artifacts`](../docs/server/storage-and-artifacts.md),
[`identity and configuration`](../docs/server/identity-and-configuration.md),
[`server operations`](../docs/server/operations.md), and
[`troubleshooting`](../docs/operations/troubleshooting.md).
