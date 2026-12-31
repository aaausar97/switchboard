#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/.build/DownloaderTests"
mkdir -p "$BUILD_DIR" "$ROOT_DIR/.build/ModuleCache"
export CLANG_MODULE_CACHE_PATH="$ROOT_DIR/.build/ModuleCache"

swiftc -parse-as-library -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
  "$ROOT_DIR/Sources/Audio/AudioDownloader.swift" \
  "$ROOT_DIR/Sources/App/SwitchboardTools.swift" \
  "$ROOT_DIR/Tests/DownloaderTests.swift" \
  -framework Foundation \
  -o "$BUILD_DIR/downloader-tests"

# Local HTTP server on a free port; always torn down.
PORT_FILE="$BUILD_DIR/port"
python3 "$ROOT_DIR/Tests/server.py" > "$PORT_FILE" &
SERVER_PID=$!
trap 'kill $SERVER_PID 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do [ -s "$PORT_FILE" ] && break; sleep 0.1; done

SB_TEST_PORT="$(cat "$PORT_FILE")" "$BUILD_DIR/downloader-tests"
