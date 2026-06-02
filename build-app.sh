#!/bin/bash
# Build ContinuityKick.app from the SwiftPM executable.
# Usage: ./build-app.sh [debug|release]   (default: release)
#        ./build-app.sh release --install  (also copy to /Applications)
set -euo pipefail

CONFIG="${1:-release}"
INSTALL=false
[[ "${2:-}" == "--install" ]] && INSTALL=true

cd "$(dirname "$0")"

echo "Building ($CONFIG)…"
swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/ContinuityKick"

APP="build/ContinuityKick.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/ContinuityKick"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>ContinuityKick</string>
    <key>CFBundleIdentifier</key>
    <string>com.david.ContinuityKick</string>
    <key>CFBundleName</key>
    <string>ContinuityKick</string>
    <key>CFBundleDisplayName</key>
    <string>ContinuityKick</string>
    <key>CFBundleVersion</key>
    <string>2.1</string>
    <key>CFBundleShortVersionString</key>
    <string>2.1</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSCameraUsageDescription</key>
    <string>ContinuityKick monitors your Continuity Camera connection health and automatically recovers from failures.</string>
</dict>
</plist>
PLIST

# Ad-hoc sign so TCC (camera permission) and the admin prompt behave consistently.
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

echo "Built $APP"

if $INSTALL; then
    echo "Installing to /Applications…"
    rm -rf /Applications/ContinuityKick.app
    cp -R "$APP" /Applications/ContinuityKick.app
    echo "Installed. Quit any running instance before relaunching."
fi
