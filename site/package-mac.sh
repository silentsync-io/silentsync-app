#!/bin/bash
set -euo pipefail

if [[ $# != 3 || "$1" != /* || "$3" != /* ]]; then
    echo "Usage: bash site/package-mac.sh /absolute/path/to/SilentSync.app notary-keychain-profile /absolute/output/directory" >&2
    exit 2
fi

APP="$1"
NOTARY_PROFILE="$2"
OUTPUT="$3"
SOURCE="$(cd "$(dirname "$0")" && pwd)"
INFO="$APP/Contents/Info.plist"
RESOURCES="$APP/Contents/Resources"

if [[ ! -d "$RESOURCES/SilentPool.mlmodelc" || -e "$RESOURCES/runtime.txt" || -e "$RESOURCES/pilot.py" ||
      "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INFO")" != io.silentsync.app ]]; then
    echo "Provide the standalone Saved Phrases app." >&2
    exit 2
fi

identities="$(security find-identity -v -p codesigning)"
identity="$(awk 'tolower($0) ~ /"developer id application: silent sync,? llc \(/ { print $2; exit }' <<< "$identities")"
if [[ ! "$identity" =~ ^[[:xdigit:]]{40}$ ]]; then
    echo "Install a Developer ID Application signing identity for Silent Sync LLC in Keychain." >&2
    exit 2
fi

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO")"
if [[ ! "$version" =~ ^[0-9]+([.][0-9]+)*$ ]]; then
    echo "The app's short version must be numeric." >&2
    exit 2
fi
archive_name="SilentSync-$version.zip"
if [[ -e "$OUTPUT/$archive_name" || -e "$OUTPUT/$archive_name.sha256" ]]; then
    echo "Set an output directory without an existing release of this version." >&2
    exit 2
fi

mkdir -p "$OUTPUT"
work="$(mktemp -d "${TMPDIR:-/tmp}/silentsync-notary.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
staged_app="$work/SilentSync.app"
ditto "$APP" "$staged_app"
codesign --force --sign "$identity" --options runtime --timestamp \
    --entitlements "$SOURCE/macos-release.entitlements" "$staged_app"
codesign --verify --strict "$staged_app"

ditto -c -k --sequesterRsrc --keepParent "$staged_app" "$work/notarization.zip"
xcrun notarytool submit "$work/notarization.zip" --keychain-profile "$NOTARY_PROFILE" --wait \
    --output-format json > "$work/notarization.json"
python3 - "$work/notarization.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as receipt:
    result = json.load(receipt)
if result["status"] != "Accepted":
    raise SystemExit(f'Notarization {result.get("status")} for submission {result.get("id")}')
print(f'Accepted notarization {result["id"]}')
PY
xcrun stapler staple "$staged_app"
xcrun stapler validate "$staged_app"
syspolicy_check distribution "$staged_app"
ditto -c -k --sequesterRsrc --keepParent "$staged_app" "$OUTPUT/$archive_name"
(cd "$OUTPUT" && shasum -a 256 "$archive_name" > "$archive_name.sha256")
printf '%s\n' "$OUTPUT/$archive_name"
