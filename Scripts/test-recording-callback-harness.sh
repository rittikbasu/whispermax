#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="$ROOT_DIR/build"
OUT="$OUT_DIR/recording_callback_harness"
BUILD_LOG="$OUT_DIR/recording-callback-debug-build.log"
PROJECT_PATH="$ROOT_DIR/WhisperMax.xcodeproj"

mkdir -p "$OUT_DIR"

swiftc \
  -O \
  -o "$OUT" \
  "$ROOT_DIR/WhisperMax/Core/RecordingCallbackCoordinator.swift" \
  "$ROOT_DIR/Scripts/recording_callback_harness.swift"

"$OUT"

if ! xcodebuild \
  -project "$PROJECT_PATH" \
  -scheme WhisperMax \
  -configuration Debug \
  build CODE_SIGNING_ALLOWED=NO > "$BUILD_LOG" 2>&1; then
  tail -n 60 "$BUILD_LOG"
  exit 1
fi

echo "Debug build passed; skipped model- and audio-device-dependent app smoke for the isolated trial."
