#!/usr/bin/env bash
# Build LimitlesserMenuBar.app — a minimal LSUIElement bundle around the SwiftPM binary.
set -euo pipefail
cd "$(dirname "$0")/.."

PKG=Packages/LimitlesserMenuBar
APP="$PKG/dist/LimitlesserMenuBar.app"

swift build --package-path "$PKG" -c release

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$PKG/.build/release/LimitlesserMenuBar" "$APP/Contents/MacOS/LimitlesserMenuBar"
cp -R "$PKG/.build/release/LimitlesserIcons_LimitlesserIcons.bundle" "$APP/Contents/Resources/"
cp design/macos-icons/threads/Spool.icns "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>LimitlesserMenuBar</string>
    <key>CFBundleIconFile</key>
    <string>Spool.icns</string>
    <key>CFBundleIdentifier</key>
    <string>org.example.limitlesser.menubar</string>
    <key>CFBundleName</key>
    <string>Limitlesser Status</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"
echo "Built $APP"
