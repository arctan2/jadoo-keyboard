#!/bin/bash
# Builds JadooKeyboard.app in ./build
set -euo pipefail
cd "$(dirname "$0")/.."

if [ ! -f Resources/track.mp3 ]; then
  echo "error: put your song at Resources/track.mp3 first" >&2
  exit 1
fi

# Universal binary (Apple Silicon + Intel) without needing full Xcode
SWIFT_ARGS=(-c release --arch arm64 --arch x86_64)
swift build "${SWIFT_ARGS[@]}"
BIN="$(swift build "${SWIFT_ARGS[@]}" --show-bin-path)/JadooKeyboard"
mkdir -p build

APP=build/JadooKeyboard.app
rm -rf "$APP" build/JadooKeyboard.zip
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/JadooKeyboard"
cp Resources/track.mp3 Resources/jadoo.png "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>JadooKeyboard</string>
    <key>CFBundleDisplayName</key><string>JadooKeyboard</string>
    <key>CFBundleIdentifier</key><string>local.jadoo-keyboard</string>
    <key>CFBundleExecutable</key><string>JadooKeyboard</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"
echo "Built $APP"

# Zip for distribution (ditto keeps the bundle structure + signature intact)
ditto -c -k --keepParent "$APP" build/JadooKeyboard.zip
echo "Zipped build/JadooKeyboard.zip"
