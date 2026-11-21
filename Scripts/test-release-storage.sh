#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
ENGINE_BIN="$(swift build --package-path "$ROOT_DIR/Engine" --show-bin-path)"
swift build --package-path "$ROOT_DIR/Engine"
swiftc -swift-version 6 -target "$(uname -m)-apple-macosx26.0" -I "$ENGINE_BIN/Modules" \
  "$ROOT_DIR/WhisperMax/Core/"{ReleaseStorageMigration,WordDictionaryStore,ModelLocator}.swift \
  "$ROOT_DIR/Scripts/test-release-storage.swift" "$ENGINE_BIN"/Engine.build/*.swift.o -o "$TMP_DIR/check"
"$TMP_DIR/check" "$TMP_DIR/fixtures"
