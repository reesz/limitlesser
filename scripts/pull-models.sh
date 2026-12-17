#!/usr/bin/env bash
# Pull the default local models used by the pipeline.
# ASR/diarization models download automatically on first use (HuggingFace);
# Ollama models must be pulled explicitly.
set -euo pipefail

MODEL="${1:-qwen3:30b-a3b-instruct-2507-q4_K_M}"
EMBED_MODEL="${2:-embeddinggemma}"

if ! curl -sf --max-time 3 localhost:11434/api/tags >/dev/null; then
  echo "Ollama is not running — start Ollama.app or 'ollama serve' first." >&2
  exit 1
fi

echo "Pulling $MODEL (~19 GB on first run)…"
ollama pull "$MODEL"
echo "Pulling $EMBED_MODEL (semantic search embeddings)…"
ollama pull "$EMBED_MODEL"
ollama list
