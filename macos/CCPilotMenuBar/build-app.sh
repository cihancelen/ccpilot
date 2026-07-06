#!/usr/bin/env bash
#
# build-app.sh — package the Swift Package executable into a proper
# CCPilotMenuBar.app bundle: a menu-bar-only (LSUIElement) app with a bundle
# identifier, so macOS features that need one — notably UserNotifications —
# work. The bundle is ad-hoc code-signed for local use.
#
# Usage:
#   ./build-app.sh            # release build -> ./CCPilotMenuBar.app
#
# Output: CCPilotMenuBar.app (drag to /Applications, or `open` it).

set -euo pipefail

cd "$(dirname "$0")"

APP="CCPilotMenuBar.app"
EXE="ccpilot-menubar"                     # SPM product name
BUNDLE_ID="dev.cihancelen.ccpilot-menubar"
VERSION="0.1.0"

echo "==> swift build -c release"
swift build -c release
BIN_PATH="$(swift build -c release --show-bin-path)/$EXE"

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_PATH" "$APP/Contents/MacOS/$EXE"

# App icon (regenerate with: swift make-icon.swift && iconutil -c icns AppIcon.iconset -o AppIcon.icns)
ICON_FILE=""
if [[ -f AppIcon.icns ]]; then
  cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
  ICON_FILE="    <key>CFBundleIconFile</key>          <string>AppIcon</string>"
  echo "==> bundled AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>              <string>CCPilotMenuBar</string>
    <key>CFBundleDisplayName</key>       <string>ccpilot</string>
    <key>CFBundleIdentifier</key>        <string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key>        <string>$EXE</string>
    <key>CFBundlePackageType</key>       <string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key>           <string>1</string>
$ICON_FILE
    <key>LSMinimumSystemVersion</key>    <string>13.0</string>
    <!-- Menu-bar-only: no Dock icon, no main window. -->
    <key>LSUIElement</key>               <true/>
    <key>NSHumanReadableCopyright</key>  <string>ccpilot</string>
</dict>
</plist>
PLIST

# Marker so `open` treats it as a modern bundle.
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> validating Info.plist"
plutil -lint "$APP/Contents/Info.plist"

echo "==> ad-hoc code signing"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP" && echo "    signature OK"

echo "==> done: $(pwd)/$APP"
echo "    launch with:  open \"$APP\"     (or drag it to /Applications)"
