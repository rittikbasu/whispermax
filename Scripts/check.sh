#!/bin/zsh
# Runs every check a commit needs and stops at the first failure.
# Usage: Scripts/check.sh && git commit ...
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOGS="${TMPDIR:-/tmp}/whispermax-check"
DERIVED="$ROOT/build/DerivedData"
cd "$ROOT"
rm -rf "${LOGS:?}" && mkdir -p "$LOGS"

run() {
  local name="$1"; shift
  print -n "$name... "
  if "$@" > "$LOGS/$name.log" 2>&1; then
    print ok
  else
    print "FAILED (log: $LOGS/$name.log)"
    tail -20 "$LOGS/$name.log"
    exit 1
  fi
}

run engine-tests swift test --package-path Engine
run delivery-test zsh -c "swiftc -swift-version 6 WhisperMax/Core/SpeechModelPackage.swift Scripts/test-model-delivery.swift -o '$LOGS/test-model-delivery' && '$LOGS/test-model-delivery'"
# Skips itself when the frozen benchmark inputs aren't on this Mac.
run golden-tests swift test --package-path NanoEngine/GoldenTests
run project xcodegen generate
run debug-build zsh -c "GIT_ALLOW_PROTOCOL=file xcodebuild -project WhisperMax.xcodeproj -scheme WhisperMax -configuration Debug \
  -derivedDataPath '$DERIVED' -disableAutomaticPackageResolution -skipPackageUpdates CODE_SIGNING_ALLOWED=NO build | grep -q 'BUILD SUCCEEDED'"
APP=("$DERIVED"/Build/Products/Debug/*.app(N))
[[ ${#APP} -eq 1 ]] || { print "expected one Debug app in $DERIVED"; exit 1; }
run render "$APP[1]/Contents/MacOS/$(defaults read "$APP[1]/Contents/Info" CFBundleExecutable)" --whispermax-render "$LOGS/render"

print "all checks passed"
