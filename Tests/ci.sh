#!/usr/bin/env bash
# Single entry point for local and CI checks.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "== Typecheck =="
swiftc -typecheck main.swift AltTabManager.swift AudioRecorder.swift AudioDownloader.swift DictationManager.swift \
  -framework Cocoa -framework CoreGraphics -framework AVFoundation -framework ScreenCaptureKit -framework ApplicationServices

echo "== Regression tests =="
bash Tests/run-window-owner-exclusion.sh
bash Tests/run-filename-sanitizer.sh

echo "== Build + sign (scratch bundle) =="
APP_PATH="$ROOT_DIR/.build/CI/Switchboard.app" ./build.sh
codesign --verify --strict --deep "$ROOT_DIR/.build/CI/Switchboard.app"
plutil -lint Info.plist

echo "== Version consistency =="
plist_ver=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
readme_ver=$(grep -oE '^\*\*v[0-9]+\.[0-9]+\.[0-9]+\*\*' README.md | tr -d '*v')
[ "$plist_ver" = "$readme_ver" ] || { echo "Info.plist ($plist_ver) != README ($readme_ver)"; exit 1; }
echo "version $plist_ver"
