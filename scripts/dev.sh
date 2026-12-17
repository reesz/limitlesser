#!/usr/bin/env bash
# Boot the Limitlesser pipeline server for development.
set -euo pipefail
cd "$(dirname "$0")/../server"

DEV_SERVER_CMD=(
  uv run uvicorn limitlesser.api.app:app
  --factory
  --host 0.0.0.0
  --port "${PORT:-8420}"
  --reload
  --reload-dir src
)

if [[ "${DRY_RUN:-0}" == "1" ]]; then
  printf '%q ' "${DEV_SERVER_CMD[@]}"
  printf '\n'
  exit 0
fi

uv sync -q

MODEL="qwen3:30b-a3b-instruct-2507-q4_K_M"
if ! curl -sf --max-time 3 localhost:11434/api/tags >/dev/null; then
  echo "WARNING: Ollama not reachable at :11434 — LLM stages will be 'blocked' until it runs." >&2
elif ! ollama list 2>/dev/null | grep -q "$MODEL"; then
  echo "WARNING: $MODEL not pulled — run scripts/pull-models.sh" >&2
fi

exec "${DEV_SERVER_CMD[@]}"
