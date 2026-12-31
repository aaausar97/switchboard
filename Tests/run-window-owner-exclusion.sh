#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/.build/WindowOwnerExclusionTests"
mkdir -p "$BUILD_DIR" "$ROOT_DIR/.build/ModuleCache" "$ROOT_DIR/.build/tmp"
export TMPDIR="$ROOT_DIR/.build/tmp"
export CLANG_MODULE_CACHE_PATH="$ROOT_DIR/.build/ModuleCache"

# The real app sources (minus main.swift) plus the test, so the test exercises production code.
SOURCES=()
while IFS= read -r f; do SOURCES+=("$f"); done < <(find "$ROOT_DIR/Sources" -name '*.swift' ! -name main.swift | sort)

swiftc -parse-as-library -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
  "${SOURCES[@]}" \
  "$ROOT_DIR/Tests/WindowOwnerExclusionTests.swift" \
  -framework Cocoa -framework CoreGraphics -framework AVFoundation \
  -framework ScreenCaptureKit -framework ApplicationServices -framework ServiceManagement \
  -o "$BUILD_DIR/window-owner-exclusion-tests"

"$BUILD_DIR/window-owner-exclusion-tests"
