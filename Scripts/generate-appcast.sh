#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT_DIR/Scripts/verify-release-app.sh"
DIST_DIR="$ROOT_DIR/dist/release"
DOCS_DIR="$ROOT_DIR/docs"
if [[ $# -ne 1 || "$1" != --release ]]; then
  echo "Usage: $0 --release (signs a release ZIP and writes dist/release/appcast.xml for review)" >&2
  exit 2
fi

VERSION="$(release_yaml_value MARKETING_VERSION)"
BUILD_NUMBER="$(release_yaml_value CURRENT_PROJECT_VERSION)"
if [[ "$(release_yaml_value PRODUCT_NAME)" != whispermax || "$(release_yaml_value PRODUCT_BUNDLE_IDENTIFIER)" != com.whispermax.app ||
      -z "$VERSION" || "$BUILD_NUMBER" != <-> ]] || (( BUILD_NUMBER <= 7 )); then
  echo "Refusing to generate an appcast from a separately identified or older build." >&2
  exit 1
fi

RELEASE_NAME="whispermax-v${VERSION}-macos"
ARCHIVE_PATH="$DIST_DIR/${RELEASE_NAME}.zip"
RELEASE_NOTES_PATH="$DOCS_DIR/releases/v${VERSION}.md"
PRODUCT_LINK="https://github.com/rittikbasu/whispermax"
DOWNLOAD_URL_PREFIX="$PRODUCT_LINK/releases/download/v${VERSION}/"
FULL_RELEASE_NOTES_URL="$PRODUCT_LINK/releases/tag/v${VERSION}"
if [[ ! -f "$ARCHIVE_PATH" || ! -f "$DIST_DIR/${RELEASE_NAME}.sha256" ]]; then
  echo "Package the signed app with ./Scripts/package-release.sh --release <app> first." >&2
  exit 1
fi
(cd "$DIST_DIR" && shasum -a 256 -c "${RELEASE_NAME}.sha256")

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
mkdir "$TMP_DIR/archive"
ditto -x -k "$ARCHIVE_PATH" "$TMP_DIR/archive"
APP_PATH="$TMP_DIR/archive/whispermax.app"
verify_release_bundle "$APP_PATH" "$VERSION" "$BUILD_NUMBER"
verify_distribution_app "$APP_PATH" "$TMP_DIR/entitlements.plist"
GENERATE_APPCAST_BIN="${WHISPERMAX_GENERATE_APPCAST_BIN:-}"
if [[ -z "$GENERATE_APPCAST_BIN" ]]; then
  for candidate in "$ROOT_DIR"/build/*/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast(N) \
    "$HOME"/Library/Developer/Xcode/DerivedData/WhisperMax-*/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast(N); do
    if [[ -x "$candidate" ]]; then GENERATE_APPCAST_BIN="$candidate"; break; fi
  done
fi
if [[ -z "$GENERATE_APPCAST_BIN" || ! -x "$GENERATE_APPCAST_BIN" ]]; then
  echo "Set WHISPERMAX_GENERATE_APPCAST_BIN to Sparkle's generate_appcast tool." >&2
  exit 1
fi

rm -rf "$TMP_DIR/archive"
cp "$ARCHIVE_PATH" "$TMP_DIR/"
cp "$DOCS_DIR/appcast.xml" "$TMP_DIR/appcast.xml"
if [[ -f "$RELEASE_NOTES_PATH" ]]; then cp "$RELEASE_NOTES_PATH" "$TMP_DIR/${RELEASE_NAME}.md"; fi

"$GENERATE_APPCAST_BIN" --download-url-prefix "$DOWNLOAD_URL_PREFIX" \
  --full-release-notes-url "$FULL_RELEASE_NOTES_URL" --embed-release-notes --link "$PRODUCT_LINK" \
  --versions "$BUILD_NUMBER" --maximum-versions 0 --maximum-deltas 0 "$TMP_DIR"

# Match the signing key against the shipping public key and verify the exact ZIP before leaving a candidate.
PUBLIC_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$ROOT_DIR/WhisperMax/Info-Release.plist")"
swift - "$TMP_DIR/appcast.xml" "$ARCHIVE_PATH" "$PUBLIC_KEY" "$BUILD_NUMBER" "$VERSION" \
  "$DOWNLOAD_URL_PREFIX${RELEASE_NAME}.zip" <<'SWIFT'
import CryptoKit
import Foundation

let args = CommandLine.arguments
let xml = try XMLDocument(contentsOf: URL(fileURLWithPath: args[1]))
let archive = try Data(contentsOf: URL(fileURLWithPath: args[2]), options: .mappedIfSafe)
let sparkle = "http://www.andymatuschak.org/xml-namespaces/sparkle"
func value(_ item: XMLElement, _ localName: String) -> String? {
    item.elements(forLocalName: localName, uri: sparkle).first?.stringValue
}
let items = try xml.nodes(forXPath: "/rss/channel/item").compactMap { $0 as? XMLElement }
let matches = items.filter { value($0, "version") == args[4] }
guard matches.count == 1, let item = matches.first, value(item, "shortVersionString") == args[5],
      value(item, "minimumSystemVersion") == "26.0", value(item, "hardwareRequirements") == "arm64",
      let enclosure = item.elements(forName: "enclosure").first,
      enclosure.attribute(forName: "url")?.stringValue == args[6],
      enclosure.attribute(forName: "length")?.stringValue == String(archive.count),
      let encoded = enclosure.attribute(forLocalName: "edSignature", uri: sparkle)?.stringValue,
      let signature = Data(base64Encoded: encoded), let publicKey = Data(base64Encoded: args[3]),
      try Curve25519.Signing.PublicKey(rawRepresentation: publicKey).isValidSignature(signature, for: archive)
else {
    FileHandle.standardError.write(Data("Invalid appcast metadata or signature for the release ZIP.\n".utf8))
    exit(1)
}
SWIFT

mv "$TMP_DIR/appcast.xml" "$DIST_DIR/appcast.xml"
echo "Created $DIST_DIR/appcast.xml. Review it against docs/appcast.xml before publishing."
