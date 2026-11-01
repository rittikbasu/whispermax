#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT_BUNDLE_ID="$(awk '/PRODUCT_BUNDLE_IDENTIFIER:/ { print $2; exit }' "$ROOT_DIR/project.yml")"
if [[ "$PROJECT_BUNDLE_ID" == "com.whispermax.fluid-speech-pro-trial" ]]; then
  echo "VAD fixture harness uses the legacy Whisper ASR model and user-selected audio fixtures; it is disabled in the Fluid Speech Pro trial branch." >&2
  exit 1
fi

HARNESS="$ROOT_DIR/.vadlab/vad_fixture_harness"
VAD_MODEL="$ROOT_DIR/WhisperMax/Resources/ggml-silero-v6.2.0.bin"

if [[ ! -x "$HARNESS" ]]; then
  "$ROOT_DIR/Scripts/build-vad-fixture-harness.sh"
fi

WHISPER_MODEL=""
if [[ -f "$HOME/Library/Application Support/WhisperMax/Models/ggml-large-v3-turbo.bin" ]]; then
  WHISPER_MODEL="$HOME/Library/Application Support/WhisperMax/Models/ggml-large-v3-turbo.bin"
elif [[ -f "$HOME/Library/Application Support/sharedwhisper/ggml-large-v3-turbo.bin" ]]; then
  WHISPER_MODEL="$HOME/Library/Application Support/sharedwhisper/ggml-large-v3-turbo.bin"
else
  echo "missing whisper model; expected app-local or sharedwhisper model" >&2
  exit 1
fi

exec "$HARNESS" "$WHISPER_MODEL" "$VAD_MODEL" "$@"
