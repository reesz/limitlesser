#!/usr/bin/env bash
# Simulator end-to-end: app (simulated mic) → live server → full pipeline → ready.
# Requires the dev server running (scripts/dev.sh). Produces screenshots in /tmp.
set -euo pipefail
cd "$(dirname "$0")/.."

SIM="${SIM:-iPhone 17 Pro}"
BUNDLE=org.example.limitlesser

echo "==> checking server"
curl -sf --max-time 3 localhost:8420/v1/health >/dev/null || {
  echo "server not running — start scripts/dev.sh first" >&2; exit 1; }
BEFORE=$(curl -s localhost:8420/v1/recordings | python3 -c "import json,sys; print(len(json.load(sys.stdin)['recordings']))")

echo "==> building app"
xcodebuild -project ios/Limitlesser.xcodeproj -scheme Limitlesser \
  -destination "platform=iOS Simulator,name=$SIM" build -quiet

APP=$(find ~/Library/Developer/Xcode/DerivedData -path "*Build/Products/Debug-iphonesimulator/Limitlesser.app" -newer ios/project.yml | head -1)
[ -n "$APP" ] || { echo "built app not found" >&2; exit 1; }

echo "==> booting simulator + installing"
xcrun simctl bootstatus "$SIM" -b >/dev/null
xcrun simctl install "$SIM" "$APP"
xcrun simctl terminate "$SIM" "$BUNDLE" 2>/dev/null || true

echo "==> launching E2E scenario"
SIMCTL_CHILD_LIMITLESSER_E2E=record xcrun simctl launch "$SIM" "$BUNDLE"

echo "==> waiting for the new recording to reach 'ready' (timeout 5 min)"
DEADLINE=$((SECONDS + 300))
REC_ID=""
while [ $SECONDS -lt $DEADLINE ]; do
  DATA=$(curl -s localhost:8420/v1/recordings)
  COUNT=$(echo "$DATA" | python3 -c "import json,sys; print(len(json.load(sys.stdin)['recordings']))")
  if [ "$COUNT" -gt "$BEFORE" ]; then
    REC_ID=$(echo "$DATA" | python3 -c "import json,sys; rs=json.load(sys.stdin)['recordings']; print(rs[0]['id'])")
    STATUS=$(echo "$DATA" | python3 -c "import json,sys; rs=json.load(sys.stdin)['recordings']; print(rs[0]['status'])")
    echo "   recording $REC_ID: $STATUS"
    [ "$STATUS" = "ready" ] && break
  fi
  sleep 3
done
[ -n "$REC_ID" ] || { echo "no new recording appeared" >&2; exit 1; }
[ "$STATUS" = "ready" ] || { echo "pipeline did not finish" >&2; exit 1; }

echo "==> verifying artifacts + timeline"
curl -s "localhost:8420/v1/recordings/$REC_ID/timeline" | python3 -c "
import json, sys
tl = json.load(sys.stdin)
assert tl['recording']['status'] == 'ready'
assert tl['live_segments'] or tl['blocks'], 'no live transcript arrived from the app'
assert tl['merged_segments'], 'no merged transcript'
assert tl['topics'], 'no topics'
title = tl['recording']['title']
assert not title.startswith(('Recording ', 'Ingest ')), f'auto-title missing: {title!r}'
print('   auto-title:', title)
print('   topics:', [t['title'] for t in tl['topics']])
print('   live segments:', len(tl['live_segments']), '· merged:', len(tl['merged_segments']))
"

echo "==> edit via API, verify overlay"
CH=$(curl -s "localhost:8420/v1/recordings/$REC_ID/timeline" | python3 -c "import json,sys; print(json.load(sys.stdin)['topics'][0]['chapters'][0]['id'])")
curl -s -X POST "localhost:8420/v1/recordings/$REC_ID/edits" -H 'Content-Type: application/json' \
  -d "{\"target_type\":\"chapter\",\"target_id\":\"$CH\",\"field\":\"title\",\"value\":\"E2E Edited\"}" >/dev/null
curl -s "localhost:8420/v1/recordings/$REC_ID/timeline" | python3 -c "
import json, sys
tl = json.load(sys.stdin)
ch = tl['topics'][0]['chapters'][0]
assert ch['title'] == 'E2E Edited' and ch.get('original_title'), ch
print('   edit overlay OK')
"

sleep 5  # let the app's sync loop pick up the final state
xcrun simctl io "$SIM" screenshot /tmp/limitlesser-e2e-library.png
echo "==> PASS — screenshot at /tmp/limitlesser-e2e-library.png (recording $REC_ID)"
