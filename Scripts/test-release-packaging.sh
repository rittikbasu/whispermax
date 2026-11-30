#!/bin/zsh
set -euo pipefail

SOURCE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROOT_DIR="$(mktemp -d)"
trap 'rm -rf "$ROOT_DIR"' EXIT
mkdir -p "$ROOT_DIR"/{WhisperMax,Scripts/Resources,dist/release}
cp "$SOURCE_ROOT/project.yml" "$ROOT_DIR/"
cp "$SOURCE_ROOT/WhisperMax/Info-Release.plist" "$ROOT_DIR/WhisperMax/"
cp "$SOURCE_ROOT/Scripts/"{verify-release-app,package-release,package-dmg,generate-appcast}.sh "$ROOT_DIR/Scripts/"
touch "$ROOT_DIR/Scripts/Resources/dmg-background-source.png"
source "$ROOT_DIR/Scripts/verify-release-app.sh"

reject() {
  local message="$1"
  shift
  if "$@" > "$ROOT_DIR/reject.log" 2>&1 || ! grep -Fq "$message" "$ROOT_DIR/reject.log"; then
    cat "$ROOT_DIR/reject.log" >&2
    echo "Expected rejection: $message" >&2
    exit 1
  fi
}

VERSION="$(release_yaml_value MARKETING_VERSION)"
BUILD="$(release_yaml_value CURRENT_PROJECT_VERSION)"
APP="$ROOT_DIR/whispermax.app"
PLIST="$APP/Contents/Info.plist"
EXECUTABLE="$APP/Contents/MacOS/whispermax"
FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
mkdir -p "$APP/Contents/MacOS" "$FRAMEWORK/Versions/A/Resources"
SDK="$(xcodebuild -version -sdk macosx Path)"
printf 'int main(void) { return 0; }\n' | xcrun clang -isysroot "$SDK" -arch arm64 -x c - -o "$EXECUTABLE"
cp "$ROOT_DIR/WhisperMax/Info-Release.plist" "$PLIST"
for setting in "CFBundleExecutable whispermax" "CFBundleIdentifier com.whispermax.app" \
               "CFBundleShortVersionString $VERSION" "CFBundleVersion $BUILD" "LSMinimumSystemVersion 26.0"; do
  /usr/libexec/PlistBuddy -c "Set :$setting" "$PLIST"
done
verify_release_bundle "$APP" "$VERSION" "$BUILD"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion 7" "$PLIST"
reject 'does not match the production release configuration' "$ROOT_DIR/Scripts/package-release.sh" --release "$APP"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$PLIST"
reject 'requires the Developer ID Application signature' "$ROOT_DIR/Scripts/package-release.sh" --release "$APP"

GOOD="$SOURCE_ROOT/WhisperMax/WhisperMax.entitlements"
BAD="$ROOT_DIR/bad.entitlements"
cp "$GOOD" "$BAD"
/usr/libexec/PlistBuddy -c 'Delete :com.apple.security.device.audio-input' \
  -c 'Add :com.apple.security.device.audio-input string true' "$BAD"

SIGNED="$ROOT_DIR/fixture"
cp "$EXECUTABLE" "$SIGNED"
codesign --force --sign - --entitlements "$GOOD" "$SIGNED"
reject 'requires Hardened Runtime' verify_release_signing_configuration "$SIGNED" "$ROOT_DIR/observed.plist"
codesign --force --sign - --options runtime --entitlements "$BAD" "$SIGNED"
reject 'requires the signed com.apple.security.device.audio-input entitlement to be true' \
  verify_release_signing_configuration "$SIGNED" "$ROOT_DIR/observed.plist"
codesign --force --sign - --options runtime --entitlements "$GOOD" "$SIGNED"
verify_release_signing_configuration "$SIGNED" "$ROOT_DIR/observed.plist"

# Make the nested fixture a valid framework so only the trusted signing requirement rejects the app.
printf 'int sample(void) { return 0; }\n' | xcrun clang -isysroot "$SDK" -arch arm64 -x c - -dynamiclib \
  -install_name '@rpath/Sparkle.framework/Versions/A/Sparkle' -o "$FRAMEWORK/Versions/A/Sparkle"
/usr/bin/plutil -create xml1 "$FRAMEWORK/Versions/A/Resources/Info.plist"
for setting in "CFBundleExecutable Sparkle" "CFBundleIdentifier com.whispermax.fixture.framework" \
               "CFBundlePackageType FMWK" "CFBundleVersion 1"; do
  /usr/libexec/PlistBuddy -c "Add :${setting%% *} string ${setting#* }" "$FRAMEWORK/Versions/A/Resources/Info.plist"
done
ln -s A "$FRAMEWORK/Versions/Current"
ln -s Versions/Current/Sparkle "$FRAMEWORK/Sparkle"
ln -s Versions/Current/Resources "$FRAMEWORK/Resources"
codesign --force --sign - "$FRAMEWORK"
codesign --force --sign - --identifier com.whispermax.fixture --options runtime --entitlements "$GOOD" "$APP"
codesign --verify --deep --strict "$APP"
reject 'requires the Developer ID Application signature' "$ROOT_DIR/Scripts/package-release.sh" --release "$APP"
reject 'requires a valid stapled ticket' verify_release_notarization "$APP"

NAME="whispermax-v$VERSION-macos"
DIST="$ROOT_DIR/dist/release"
ditto -c -k --keepParent "$APP" "$DIST/$NAME.zip"
(cd "$DIST" && shasum -a 256 "$NAME.zip" > "$NAME.sha256")
reject 'requires the Developer ID Application signature' "$ROOT_DIR/Scripts/package-dmg.sh" --release
reject 'requires the Developer ID Application signature' "$ROOT_DIR/Scripts/generate-appcast.sh" --release
[[ ! -e "$DIST/appcast.xml" && ! -e "$DIST/$NAME.dmg" ]]
echo "PASS packaging rejects wrong metadata, unsigned/ad-hoc identity, missing runtime, malformed audio entitlement and missing staple"
