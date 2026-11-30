#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT_PATH="$ROOT_DIR/WhisperMax.xcodeproj"
SCHEME="WhisperMax"
CONFIGURATION="Debug"
SIGNING_IDENTITY="${WHISPERMAX_SIGNING_IDENTITY:-}"
INSTALL_DIR="$HOME/Applications"
TRIAL_BUNDLE_ID="com.whispermax.fluid-speech-pro-trial"
PROJECT_BUNDLE_ID="$(awk '
  /^    Debug:/ { debug = 1; next }
  /^    [^ ]/ { debug = 0 }
  debug && /^      PRODUCT_BUNDLE_IDENTIFIER:/ { print $2; exit }
' "$ROOT_DIR/project.yml")"

if [[ "$PROJECT_BUNDLE_ID" != "$TRIAL_BUNDLE_ID" ]]; then
  echo "Refusing to install or launch: this is not the isolated Fluid Speech Pro trial project." >&2
  exit 1
fi

cd "$ROOT_DIR"

if [[ -z "$SIGNING_IDENTITY" ]]; then
  SIGNING_IDENTITY="$(security find-identity -v -p codesigning | awk -F '\"' '/Apple Development/ { print $2; exit }')"
fi

if [[ -z "$SIGNING_IDENTITY" ]]; then
  echo "No Apple Development signing identity found. Set WHISPERMAX_SIGNING_IDENTITY to override." >&2
  exit 1
fi

xcodegen generate >/dev/null
xcodebuild -project "$PROJECT_PATH" -scheme "$SCHEME" -configuration "$CONFIGURATION" build CODE_SIGNING_ALLOWED=NO SWIFT_OPTIMIZATION_LEVEL=-O SWIFT_COMPILATION_MODE=wholemodule GCC_OPTIMIZATION_LEVEL=s >/dev/null

BUILD_SETTINGS="$(xcodebuild -project "$PROJECT_PATH" -scheme "$SCHEME" -configuration "$CONFIGURATION" -showBuildSettings)"
TARGET_BUILD_DIR="$(echo "$BUILD_SETTINGS" | awk -F ' = ' '/ TARGET_BUILD_DIR = / { print $2; exit }')"
FULL_PRODUCT_NAME="$(echo "$BUILD_SETTINGS" | awk -F ' = ' '/ FULL_PRODUCT_NAME = / { print $2; exit }')"
EXECUTABLE_NAME="$(echo "$BUILD_SETTINGS" | awk -F ' = ' '/ EXECUTABLE_NAME = / { print $2; exit }')"
BUILD_BUNDLE_ID="$(echo "$BUILD_SETTINGS" | awk -F ' = ' '/ PRODUCT_BUNDLE_IDENTIFIER = / { print $2; exit }')"
APP_PATH="$TARGET_BUILD_DIR/$FULL_PRODUCT_NAME"

if [[ "$BUILD_BUNDLE_ID" != "$TRIAL_BUNDLE_ID" || "$EXECUTABLE_NAME" != "whispermax-fluid-speech-pro-trial" ]]; then
  echo "Refusing to install or launch: Xcode settings do not identify the isolated trial app." >&2
  exit 1
fi

BUILT_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)"
if [[ "$BUILT_BUNDLE_ID" != "$TRIAL_BUNDLE_ID" || "$FULL_PRODUCT_NAME" != "whispermax-fluid-speech-pro-trial.app" ]]; then
  echo "Refusing to install or launch: the built app bundle does not identify the isolated trial." >&2
  exit 1
fi

INSTALL_APP_PATH="$INSTALL_DIR/$FULL_PRODUCT_NAME"

/usr/bin/codesign --force --deep --sign "$SIGNING_IDENTITY" "$APP_PATH"
/bin/mkdir -p "$INSTALL_DIR"
/bin/rm -rf "$INSTALL_APP_PATH"
/usr/bin/ditto "$APP_PATH" "$INSTALL_APP_PATH"
/usr/bin/codesign --force --deep --sign "$SIGNING_IDENTITY" "$INSTALL_APP_PATH"
/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister -f -R -trusted "$INSTALL_APP_PATH" >/dev/null 2>&1 || true
/usr/bin/pkill -x "$EXECUTABLE_NAME" || true
/bin/sleep 0.4
/usr/bin/open "$INSTALL_APP_PATH"

echo "$INSTALL_APP_PATH"
