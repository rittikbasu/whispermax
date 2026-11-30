#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT_DIR/Scripts/verify-release-app.sh"
PROJECT_PATH="$ROOT_DIR/WhisperMax.xcodeproj"
DIST_DIR="$ROOT_DIR/dist/local"
SIGNED_APP=""

case "${1:-}" in
  "") [[ $# -eq 0 ]] || exit 2 ;;
  --release)
    if [[ $# -ne 2 || ! -d "$2" ]]; then
      echo "Usage: $0 --release <notarized Developer ID signed whispermax.app>" >&2
      exit 2
    fi
    SIGNED_APP="${2:A}"
    DIST_DIR="$ROOT_DIR/dist/release"
    ;;
  *) echo "Usage: $0 [--release <notarized Developer ID signed whispermax.app>]" >&2; exit 2 ;;
esac

PRODUCT_NAME="$(release_yaml_value PRODUCT_NAME)"
VERSION="$(release_yaml_value MARKETING_VERSION)"
BUILD_NUMBER="$(release_yaml_value CURRENT_PROJECT_VERSION)"
if [[ "$PRODUCT_NAME" != whispermax || -z "$VERSION" || "$BUILD_NUMBER" != <-> ]] || (( BUILD_NUMBER <= 7 )); then
  echo "Release settings do not identify a newer whispermax build." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

if [[ -n "$SIGNED_APP" ]]; then
  # Validate the same private copy that will be put in the ZIP.
  verify_release_bundle "$SIGNED_APP" "$VERSION" "$BUILD_NUMBER"
  APP_PATH="$TMP_DIR/whispermax.app"
  ditto "$SIGNED_APP" "$APP_PATH"
  verify_release_bundle "$APP_PATH" "$VERSION" "$BUILD_NUMBER"
  verify_distribution_app "$APP_PATH" "$TMP_DIR/entitlements.plist"
else
  cd "$ROOT_DIR"
  xcodegen generate
  xcodebuild -project "$PROJECT_PATH" -scheme WhisperMax -configuration Release \
    -derivedDataPath "$ROOT_DIR/build/release-local" CODE_SIGNING_ALLOWED=NO build
  APP_PATH="$ROOT_DIR/build/release-local/Build/Products/Release/whispermax.app"
  verify_release_bundle "$APP_PATH" "$VERSION" "$BUILD_NUMBER"
fi

RELEASE_NAME="${PRODUCT_NAME}-v${VERSION}-macos"
ZIP_NAME="${RELEASE_NAME}.zip"
mkdir -p "$DIST_DIR"
ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$TMP_DIR/$ZIP_NAME"
CHECKSUM="$(shasum -a 256 "$TMP_DIR/$ZIP_NAME" | awk '{print $1}')"
printf '%s  %s\n' "$CHECKSUM" "$ZIP_NAME" > "$TMP_DIR/${RELEASE_NAME}.sha256"
mv "$TMP_DIR/$ZIP_NAME" "$TMP_DIR/${RELEASE_NAME}.sha256" "$DIST_DIR/"
echo "Created $DIST_DIR/$ZIP_NAME"
if [[ -z "$SIGNED_APP" ]]; then echo "Unsigned local artifact for inspection only."; fi
