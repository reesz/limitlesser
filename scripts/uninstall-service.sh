#!/usr/bin/env bash
set -euo pipefail
PLIST="$HOME/Library/LaunchAgents/org.example.limitlesser.server.plist"
launchctl bootout "gui/$(id -u)" "$PLIST" 2>/dev/null || true
rm -f "$PLIST"
echo "uninstalled org.example.limitlesser.server"
