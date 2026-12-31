#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_PATH="${APP_PATH:-/Applications/Switchboard.app}"
BUILD_DIR="$ROOT_DIR/.build"
EXECUTABLE="$BUILD_DIR/switchboard"

mkdir -p "$BUILD_DIR" "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources"

# Every Swift file under Sources/ (main.swift is the entry point).
SOURCES=()
while IFS= read -r f; do SOURCES+=("$f"); done < <(find "$ROOT_DIR/Sources" -name '*.swift' | sort)

echo "Compiling Switchboard..."
swiftc -o "$EXECUTABLE" \
  "${SOURCES[@]}" \
  -framework Cocoa \
  -framework CoreGraphics \
  -framework AVFoundation \
  -framework ScreenCaptureKit \
  -framework ApplicationServices \
  -framework ServiceManagement

echo "Updating app bundle at $APP_PATH..."
cp "$EXECUTABLE" "$APP_PATH/Contents/MacOS/switchboard"
cp "$ROOT_DIR/Info.plist" "$APP_PATH/Contents/Info.plist"
if [ -d "$ROOT_DIR/Resources" ]; then
  cp -R "$ROOT_DIR/Resources/." "$APP_PATH/Contents/Resources/"
fi

echo "Signing app bundle..."
codesign --force --deep --sign - "$APP_PATH"

if [ "${1:-}" = "--launch" ]; then
  killall switchboard 2>/dev/null || true
  open "$APP_PATH"
fi

echo "Done. Launch $APP_PATH to test."
