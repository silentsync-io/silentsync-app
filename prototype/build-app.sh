#!/bin/bash
set -euo pipefail

if [[ $# != 1 || ( "$1" != /* && "$1" != --standalone ) ]]; then
    echo "Usage: $0 --standalone | /absolute/path/to/SilentSyncResearch" >&2
    exit 2
fi
SOURCE="$(cd "$(dirname "$0")" && pwd)"
LOCAL="$(cd "$SOURCE/.." && pwd)/.local"
SWIFT_CACHE="${SILENTSYNC_SWIFT_CACHE:-$LOCAL/swift-cache}"
BUNDLE_ID=ai.silentsync.pilot
APP_NAME="SilentSync Pilot"
VERSION=0.1
BUILD_NUMBER=1
EXECUTABLE=SilentSyncPilot
SWIFT_FLAGS=()
if [[ "$1" == --standalone ]]; then
    if [[ -z "${SILENTSYNC_POOL:-}" || -n "${SILENTSYNC_MODEL:-}" ]]; then
        echo "Standalone requires SILENTSYNC_POOL pointing to SilentPool.mlmodelc." >&2
        exit 2
    fi
    BUNDLE_ID=io.silentsync.app
    APP_NAME="SilentSync"
    VERSION=0.2
    BUILD_NUMBER=2
    EXECUTABLE=SilentSync
    SWIFT_FLAGS=(-D SAVED_PHRASES_BETA)
fi
APP="${SILENTSYNC_APP_OUTPUT:-$LOCAL/$APP_NAME.app}"
mkdir -p "$(dirname "$APP")" "$SWIFT_CACHE"
STAGE="$(mktemp -d "$(dirname "$APP")/.silentsync-build.XXXXXX")"
cleanup() {
    if [[ -e "$STAGE/previous" && ! -e "$APP" ]]; then
        mv "$STAGE/previous" "$APP" || return
    fi
    rm -rf -- "$STAGE"
}
trap cleanup EXIT
BUILD="$STAGE/$(basename "$APP")"
CONTENTS="$BUILD/Contents"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp "$SOURCE/contribution-prompts.json" "$CONTENTS/Resources/"
ICON_PLIST=""
if [[ "$1" != --standalone ]]; then
    cp "$SOURCE/pilot.py" "$SOURCE/prompts.json" "$CONTENTS/Resources/"
    printf '%s' "$1" >"$CONTENTS/Resources/runtime.txt"
else
    iconset="$STAGE/SilentSync.iconset"
    logo="$SOURCE/../assets/silentsync-logo.png"
    mkdir "$iconset"
    for size in 16 32 128 256 512; do
        sips -z "$size" "$size" "$logo" --out "$iconset/icon_${size}x${size}.png" >/dev/null
        retina=$((size * 2))
        sips -z "$retina" "$retina" "$logo" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$iconset" -o "$CONTENTS/Resources/SilentSync.icns"
    ICON_PLIST="<key>CFBundleIconFile</key><string>SilentSync.icns</string>"
fi
if [[ -n "${SILENTSYNC_CONTRIBUTION_URL:-}" ]]; then
    printf '%s' "$SILENTSYNC_CONTRIBUTION_URL" >"$CONTENTS/Resources/contribution-endpoint.txt"
fi
cat >"$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleExecutable</key><string>$EXECUTABLE</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleDisplayName</key><string>SilentSync</string>
    $ICON_PLIST
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>NSCameraUsageDescription</key><string>SilentSync uses video of your mouth for on-device dictation and optional calibration.</string>
    <key>NSCameraUseContinuityCameraDeviceType</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
swiftc -parse-as-library -swift-version 5 -O -module-cache-path "$SWIFT_CACHE" \
    ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} \
    "$SOURCE/SilentSyncPilot.swift" "$SOURCE/CameraGuide.swift" "$SOURCE/PilotVisuals.swift" "$SOURCE/SpeechPanel.swift" \
    "$SOURCE/CharacterCTC.swift" "$SOURCE/CompactDictation.swift" "$SOURCE/DictationPanel.swift" \
    "$SOURCE/PhraseProfileStore.swift" "$SOURCE/PhraseMatcher.swift" "$SOURCE/PhraseLearning.swift" "$SOURCE/ClipContribution.swift" \
    -o "$CONTENTS/MacOS/$EXECUTABLE"

copy_model() {
    local model="$1" name="$2"
    if [[ -n "$model" && ( ! -d "$model" || "$(basename "$model")" != "$name" ) ]]; then
        echo "Expected a compiled $name directory." >&2
        return 2
    fi
    if [[ -n "$model" ]]; then
        ditto "$model" "$CONTENTS/Resources/$name"
    fi
}
copy_model "${SILENTSYNC_MODEL:-}" SilentVisual.mlmodelc
copy_model "${SILENTSYNC_POOL:-}" SilentPool.mlmodelc
codesign --force --sign "${SILENTSYNC_CODESIGN_IDENTITY:--}" "$BUILD"
codesign --verify --strict "$BUILD"
if [[ -e "$APP" ]]; then
    mv "$APP" "$STAGE/previous"
fi
if ! mv "$BUILD" "$APP"; then
    if [[ -e "$STAGE/previous" ]]; then
        mv "$STAGE/previous" "$APP"
    fi
    exit 1
fi
printf '%s\n' "$APP"
