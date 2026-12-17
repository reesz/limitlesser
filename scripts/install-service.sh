#!/usr/bin/env bash
# Install the Limitlesser server as a launchd user agent (starts at login, kept alive).
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
PLIST="$HOME/Library/LaunchAgents/org.example.limitlesser.server.plist"
UV="$(command -v uv)"

mkdir -p "$HOME/Library/LaunchAgents" "$REPO/data/logs"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>org.example.limitlesser.server</string>
  <key>WorkingDirectory</key><string>$REPO/server</string>
  <key>ProgramArguments</key>
  <array>
    <string>$UV</string>
    <string>run</string>
    <string>uvicorn</string>
    <string>limitlesser.api.app:app</string>
    <string>--factory</string>
    <string>--host</string><string>0.0.0.0</string>
    <string>--port</string><string>8420</string>
  </array>
  <key>KeepAlive</key><true/>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$REPO/data/logs/launchd.out.log</string>
  <key>StandardErrorPath</key><string>$REPO/data/logs/launchd.err.log</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
  </dict>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)" "$PLIST" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "installed + started: org.example.limitlesser.server"
launchctl list | grep limitlesser || true
