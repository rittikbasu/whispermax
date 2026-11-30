# Shared by the packaging entry points. These tools inspect the artifact, never the signing keychain.
release_yaml_value() {
  awk -v key="$1:" '$1 == key && /^    [^ ]/ { print $2; exit }' "$ROOT_DIR/project.yml"
}

verify_release_bundle() {
  local app="$1" version="$2" build="$3"
  local plist="$app/Contents/Info.plist" template="$ROOT_DIR/WhisperMax/Info-Release.plist"
  local executable="$app/Contents/MacOS/whispermax"
  [[ "${app:t}" == whispermax.app && -d "$app" && ! -L "$app" && -f "$plist" && ! -L "$plist" &&
     -f "$executable" && ! -L "$executable" &&
     "$(release_plist_value "$plist" CFBundleIdentifier)" == com.whispermax.app &&
     "$(release_plist_value "$plist" CFBundleExecutable)" == whispermax &&
     "$(release_plist_value "$plist" CFBundleShortVersionString)" == "$version" &&
     "$(release_plist_value "$plist" CFBundleVersion)" == "$build" &&
     "$(release_plist_value "$plist" LSMinimumSystemVersion)" == 26.0 &&
     "$(/usr/bin/lipo -archs "$executable")" == arm64 &&
     "$(release_plist_value "$plist" SUPublicEDKey)" == "$(release_plist_value "$template" SUPublicEDKey)" &&
     "$(release_plist_value "$plist" SUFeedURL)" == "$(release_plist_value "$template" SUFeedURL)" &&
     -d "$app/Contents/Frameworks/Sparkle.framework" ]] || {
    echo "The app does not match the production release configuration." >&2
    return 1
  }
}

release_plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1"; }

verify_release_signing_configuration() {
  local app="$1" entitlements="$2" details key
  details="$(/usr/bin/codesign -dvv "$app" 2>&1)" || return 1
  if ! awk '/^CodeDirectory / && /flags=0x[0-9a-fA-F]+\(([^)]*,)?runtime([,)]|$)/ { valid=1 }
             END { exit !valid }' <<< "$details"; then
    echo "Release packaging requires Hardened Runtime." >&2
    return 1
  fi
  /usr/bin/codesign -d --entitlements - --xml "$app" > "$entitlements" || return 1
  for key in com.apple.security.device.audio-input com.apple.security.automation.apple-events; do
    if [[ "$(/usr/libexec/PlistBuddy -x -c "Print :$key" "$entitlements" |
      /usr/bin/xmllint --xpath 'boolean(/plist/true)' -)" != true ]]; then
      echo "Release packaging requires the signed $key entitlement to be true." >&2
      return 1
    fi
  done
}

verify_distribution_app() {
  local app="$1" entitlements="$2"
  local requirement='anchor apple generic and identifier "com.whispermax.app" and certificate leaf[subject.OU] = "73CZ497XPC" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
  if ! /usr/bin/codesign --verify --deep --strict --all-architectures "$app" ||
     ! /usr/bin/codesign --verify --strict -R="$requirement" "$app"; then
    echo "Release packaging requires the Developer ID Application signature for com.whispermax.app (team 73CZ497XPC)." >&2
    return 1
  fi
  verify_release_signing_configuration "$app" "$entitlements" || return 1
  verify_release_notarization "$app"
}

verify_release_notarization() {
  local app="$1" assessment
  if ! /usr/bin/xcrun stapler validate "$app" ||
     ! assessment="$(LC_ALL=C /usr/sbin/spctl --assess --type execute --ignore-cache --no-cache -vv "$app" 2>&1)" ||
     ! /usr/bin/grep -Fxq 'source=Notarized Developer ID' <<< "$assessment"; then
    echo "Release packaging requires a valid stapled ticket and notarized Developer ID assessment." >&2
    printf '%s\n' "${assessment:-}" >&2
    return 1
  fi
}
