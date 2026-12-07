#!/bin/bash
# Builds PostureWatch.app into ./build.
#   ./build.sh           build only
#   ./build.sh install   build, copy to ~/Applications and launch
set -euo pipefail
cd "$(dirname "$0")"

APP="build/PostureWatch.app"
ARCH="$(uname -m)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "→ Compiling"
swiftc -O -swift-version 5 -target "$ARCH-apple-macos14.0" \
  Sources/*.swift -o "$APP/Contents/MacOS/PostureWatch"

cp Info.plist "$APP/Contents/Info.plist"

if [ ! -f build/AppIcon.icns ]; then
  echo "→ Rendering icon"
  ICONSET="build/AppIcon.iconset"
  rm -rf "$ICONSET" && mkdir -p "$ICONSET"
  swift make_icon.swift build/icon_1024.png
  for s in 16 32 128 256 512; do
    sips -z $s $s build/icon_1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) build/icon_1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

echo "→ Signing (ad-hoc)"
codesign --force --deep --sign - "$APP"

echo "✓ Built $APP"

if [ "${1:-}" = "install" ]; then
  mkdir -p "$HOME/Applications"
  pkill -x PostureWatch 2>/dev/null || true
  rm -rf "$HOME/Applications/PostureWatch.app"
  cp -R "$APP" "$HOME/Applications/"
  open "$HOME/Applications/PostureWatch.app"
  echo "✓ Installed to ~/Applications and launched"
fi
