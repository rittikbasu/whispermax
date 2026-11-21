#!/bin/zsh
set -euo pipefail

[[ $# -eq 1 ]] || { echo "Usage: $0 <arm64 Debug DerivedData>" >&2; exit 2; }
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="${1:A}"
PRODUCTS="$DERIVED/Build/Products/Debug"
INTERMEDIATES="$DERIVED/Build/Intermediates.noindex"
OBJECTS="$INTERMEDIATES/WhisperMax.build/Debug/WhisperMax.build/Objects-normal/arm64"
PACKAGES="$DERIVED/SourcePackages/checkouts"
[[ -f "$OBJECTS/AppController.o" ]] || { echo "Pass the DerivedData path of an arm64 Debug build." >&2; exit 2; }

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Link the actual Debug controller and its dependencies, excluding the app entry point.
# The check runs offscreen and never starts NSApplication.
APP_OBJECTS=("$OBJECTS"/*.o)
APP_OBJECTS=("${(@)APP_OBJECTS:#*/WhisperMaxApp.o}")
APP_OBJECTS=("${(@)APP_OBJECTS:#*/DebugInsertionCheck.o}")
swiftc -swift-version 6 -target arm64-apple-macosx26.0 -parse-as-library \
  -I "$PRODUCTS" -F "$PRODUCTS" \
  -Xcc "-fmodule-map-file=$INTERMEDIATES/GeneratedModuleMaps/yyjson.modulemap" \
  -I "$PACKAGES/yyjson/src" \
  -I "$PACKAGES/FluidAudio/Sources/FastClusterWrapper/include" \
  -I "$PACKAGES/FluidAudio/Sources/MachTaskSelfWrapper/include" \
  "$ROOT_DIR/Scripts/test-launch-storage.swift" "${APP_OBJECTS[@]}" "$PRODUCTS"/*.o \
  -framework Sparkle -lc++ -Xlinker -rpath -Xlinker "$PRODUCTS" -o "$TMP_DIR/check"
"$TMP_DIR/check" "$TMP_DIR"
