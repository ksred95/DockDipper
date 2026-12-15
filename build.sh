#!/bin/bash
# Builds DockDipper.app using only the Swift compiler (no Xcode project needed).
# Requires Xcode Command Line Tools:  xcode-select --install
set -e
cd "$(dirname "$0")"

APP="build/DockDipper.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS"

swiftc -O -swift-version 5 \
  -target "$(uname -m)-apple-macos13.0" \
  Sources/main.swift \
  -o "$APP/Contents/MacOS/DockDipper" \
  -framework Cocoa -framework ServiceManagement -framework ApplicationServices

cp Info.plist "$APP/Contents/Info.plist"

# Build the .icns app icon from the 1024px PNG using macOS's built-in tools
mkdir -p "$APP/Contents/Resources"
ICONSET="build/AppIcon.iconset"
mkdir -p "$ICONSET"
SRC="Resources/AppIcon-1024.png"
for size in 16 32 128 256 512; do
  sips -z $size $size "$SRC" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  sips -z $((size*2)) $((size*2)) "$SRC" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"
touch "$APP"
# Sign ad hoc, but pin the code requirement to the bundle identifier. Without this every rebuild
# looks like a different app to macOS, so Accessibility / Input Monitoring grants go stale.
codesign --force --sign - --identifier com.example.DockDipper \
  -r='designated => identifier "com.example.DockDipper"' "$APP"

echo ""
echo "Built: $(pwd)/$APP"
echo "Run it with:  open \"$APP\""
echo "Tip: drag it to /Applications, then enable 'Launch at Login' from its menu."
