#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TRIAL_BUNDLE_ID="com.whispermax.fluid-speech-pro-trial"
TRIAL_SUPPORT_DIR="$HOME/Library/Application Support/WhisperMax Fluid Speech Pro Trial"
PROJECT_BUNDLE_ID="$(awk '
  /^    Debug:/ { debug = 1; next }
  /^    [^ ]/ { debug = 0 }
  debug && /^      PRODUCT_BUNDLE_IDENTIFIER:/ { print $2; exit }
' "$ROOT_DIR/project.yml")"

if [[ "$PROJECT_BUNDLE_ID" != "$TRIAL_BUNDLE_ID" ]]; then
  echo "Refusing to reset or launch: this is not the isolated Fluid Speech Pro trial project." >&2
  exit 1
fi

cd "$ROOT_DIR"
xcodegen generate >/dev/null
BUILD_SETTINGS="$(xcodebuild -project "$ROOT_DIR/WhisperMax.xcodeproj" -scheme WhisperMax -configuration Debug -showBuildSettings)"
TARGET_BUILD_DIR="$(printf '%s\n' "$BUILD_SETTINGS" | awk -F ' = ' '/ TARGET_BUILD_DIR = / { print $2; exit }')"
FULL_PRODUCT_NAME="$(printf '%s\n' "$BUILD_SETTINGS" | awk -F ' = ' '/ FULL_PRODUCT_NAME = / { print $2; exit }')"
EXECUTABLE_NAME="$(printf '%s\n' "$BUILD_SETTINGS" | awk -F ' = ' '/ EXECUTABLE_NAME = / { print $2; exit }')"
BUILD_BUNDLE_ID="$(printf '%s\n' "$BUILD_SETTINGS" | awk -F ' = ' '/ PRODUCT_BUNDLE_IDENTIFIER = / { print $2; exit }')"

if [[ "$BUILD_BUNDLE_ID" != "$TRIAL_BUNDLE_ID" || "$EXECUTABLE_NAME" != "whispermax-fluid-speech-pro-trial" ]]; then
  echo "Refusing to reset or launch: Xcode settings do not identify the isolated trial app." >&2
  exit 1
fi

APP_PATH="$TARGET_BUILD_DIR/$FULL_PRODUCT_NAME"
BUILT_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)"

if [[ "$BUILT_BUNDLE_ID" != "$TRIAL_BUNDLE_ID" || ! -x "$APP_PATH/Contents/MacOS/$EXECUTABLE_NAME" ]]; then
  echo "Trial Debug build not found: $APP_PATH" >&2
  exit 1
fi

/usr/bin/pkill -x "$EXECUTABLE_NAME" 2>/dev/null || true
/usr/bin/tccutil reset Accessibility "$TRIAL_BUNDLE_ID" 2>/dev/null || true
/bin/rm -f "$TRIAL_SUPPORT_DIR/onboarding-complete"
/usr/bin/open "$APP_PATH"
