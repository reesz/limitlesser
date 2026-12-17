#!/usr/bin/env bash
# Build the Release app and install it wirelessly onto the paired iPhone.
set -euo pipefail
cd "$(dirname "$0")/.."

: "${TEAM:?Set TEAM to your Apple development team ID}"
: "${UDID:?Set UDID to your paired device ID}"
BUILD_DIR="$PWD/ios/DerivedData/Device"
BUNDLE=org.example.limitlesser

echo "==> building Release for device"
xcodebuild -project ios/Limitlesser.xcodeproj -scheme Limitlesser \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$BUILD_DIR" DEVELOPMENT_TEAM="$TEAM" -allowProvisioningUpdates build -quiet

APP="$BUILD_DIR/Build/Products/Release-iphoneos/Limitlesser.app"
[ -d "$APP" ] || { echo "Release build product not found" >&2; exit 1; }
echo "==> app: $APP"

echo "==> installing on device (wireless)"
xcrun devicectl device install app --device "$UDID" "$APP"

echo "==> launching"
xcrun devicectl device process launch --device "$UDID" "$BUNDLE" || {
  echo "   (launch may require the phone to be unlocked — open Limitlesser manually)"
}
echo "==> done"
