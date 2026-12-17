#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEV_COMMAND="$(DRY_RUN=1 "$ROOT/scripts/dev.sh")"

[[ "$DEV_COMMAND" == *"--reload --reload-dir src"* ]]
! grep -q -- "--reload" "$ROOT/scripts/install-service.sh"

echo "development reload configuration: ok"
