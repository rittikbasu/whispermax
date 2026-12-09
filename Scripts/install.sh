#!/bin/zsh
# Builds Release, signs it and replaces /Applications/whispermax.app, then relaunches it.
# Run only after Scripts/check.sh passes: Scripts/check.sh && Scripts/install.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$ROOT/build/DerivedData"
LOG="${TMPDIR:-/tmp}/whispermax-install.log"
TARGET="/Applications/whispermax.app"
IDENTITY="${WHISPERMAX_SIGNING_IDENTITY:-$(security find-identity -v -p codesigning | awk '$2 ~ /^[0-9A-F]{40}$/ { print $2; exit }')}"
cd "$ROOT"

[[ -n "$IDENTITY" ]] || { print "no code signing identity found; set WHISPERMAX_SIGNING_IDENTITY"; exit 1; }

print -n "release-build... "
xcodegen generate > "$LOG" 2>&1
GIT_ALLOW_PROTOCOL=file xcodebuild -project WhisperMax.xcodeproj -scheme WhisperMax -configuration Release \
  -derivedDataPath "$DERIVED" -disableAutomaticPackageResolution -skipPackageUpdates CODE_SIGNING_ALLOWED=NO build >> "$LOG" 2>&1 \
  || { print "FAILED (log: $LOG)"; grep " error:" "$LOG" | head -5; exit 1; }
print ok

APP="$DERIVED/Build/Products/Release/whispermax.app"
codesign --force --deep --options runtime --entitlements WhisperMax/WhisperMax.entitlements --sign "$IDENTITY" "$APP" 2>> "$LOG"
codesign --verify --deep --strict "$APP"

osascript -e 'quit app id "com.whispermax.app"' 2> /dev/null || true
for _ in {1..20}; do pgrep -f "$TARGET" > /dev/null || break; sleep 0.5; done
if pgrep -f "$TARGET" > /dev/null; then print "whispermax is still running; quit it and retry"; exit 1; fi

rm -rf "${TARGET:?}"
ditto "$APP" "$TARGET"
# Finder launches it detached, so it survives the calling shell ending.
osascript -e "tell application \"Finder\" to open POSIX file \"$TARGET\"" > /dev/null
print "installed $TARGET"
