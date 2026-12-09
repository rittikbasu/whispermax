#!/bin/zsh
# Fails if lines added since a base commit, or commit messages, contain a private word.
# The word list lives outside the repo so it is never published: one word per line in
# ~/.config/whispermax/private-words. Usage: Scripts/scan-private.sh [base, default origin/master]
set -euo pipefail

BASE="${1:-origin/master}"
WORDS="$HOME/.config/whispermax/private-words"
cd "$(dirname "$0")/.."

[[ -s "$WORDS" ]] || { print "missing word list: $WORDS"; exit 1; }

hits="$({ git diff "$BASE"...HEAD | grep '^+' | grep -v '^+++'; git log --format=%B "$BASE"..HEAD; } | grep -niwF -f "$WORDS" || true)"
if [[ -n "$hits" ]]; then
  print "private words found:"
  print -r -- "$hits"
  exit 1
fi
print "no private words"
