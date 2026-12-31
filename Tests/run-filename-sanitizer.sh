#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/.build/FilenameSanitizerTests"
mkdir -p "$BUILD_DIR" "$ROOT_DIR/.build/ModuleCache"
export CLANG_MODULE_CACHE_PATH="$ROOT_DIR/.build/ModuleCache"

swiftc -parse-as-library -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
  "$ROOT_DIR/AudioDownloader.swift" \
  "$ROOT_DIR/Tests/FilenameSanitizerTests.swift" \
  -framework Foundation \
  -o "$BUILD_DIR/filename-sanitizer-tests"

"$BUILD_DIR/filename-sanitizer-tests"
