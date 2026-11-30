#!/bin/zsh
set -euo pipefail

BUNDLE_ID="${WHISPERMAX_BUNDLE_ID:-com.whispermax.fluid-speech-pro-trial}"
TRIAL_BUNDLE_ID="com.whispermax.fluid-speech-pro-trial"

if [[ "$BUNDLE_ID" != "$TRIAL_BUNDLE_ID" ]]; then
  echo "Refusing to reset permissions outside the isolated trial bundle ID." >&2
  exit 1
fi

/usr/bin/tccutil reset Accessibility "$BUNDLE_ID" || true
/usr/bin/tccutil reset Microphone "$BUNDLE_ID" || true
/usr/bin/tccutil reset PostEvent "$BUNDLE_ID" || true
/usr/bin/tccutil reset ListenEvent "$BUNDLE_ID" || true
