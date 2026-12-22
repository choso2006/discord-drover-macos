#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Discord Drover.app"
DMG="$ROOT/build/Discord-Drover-macOS.dmg"
VOL_NAME="Discord Drover"
SIGNING_IDENTITY="${SIGNING_IDENTITY:--}"

if [[ ! -d "$APP" ]]; then
    bash "$ROOT/Scripts/build-app.sh"
fi

STAGE="$(mktemp -d -t drover-dmg)"
cleanup() {
    rm -rf "$STAGE"
}
trap cleanup EXIT

echo "Staging Discord Drover.app for DMG..."
ditto "$APP" "$STAGE/Discord Drover.app"
ln -s /Applications "$STAGE/Applications"
xattr -cr "$STAGE/Discord Drover.app" 2>/dev/null || true

mkdir -p "$ROOT/build"
echo "Creating $DMG..."
DMG_CREATED=0
for attempt in 1 2 3 4 5; do
    rm -f "$DMG"
    if hdiutil create \
        -volname "$VOL_NAME" \
        -srcfolder "$STAGE" \
        -ov \
        -format UDZO \
        -imagekey zlib-level=9 \
        "$DMG" >/dev/null; then
        DMG_CREATED=1
        break
    fi
    echo "hdiutil create failed (attempt $attempt/5); retrying in 3s..." >&2
    sleep 3
done

if [[ "$DMG_CREATED" -ne 1 ]]; then
    echo "Failed to create $DMG after 5 attempts." >&2
    exit 1
fi

if [[ "$SIGNING_IDENTITY" != "-" ]]; then
    TS_FLAG="--timestamp=none"
    if [[ "$SIGNING_IDENTITY" == "Developer ID"* || "${ENABLE_TIMESTAMP:-0}" == "1" ]]; then
        TS_FLAG="--timestamp"
    fi
    echo "Signing DMG with $SIGNING_IDENTITY..."
    codesign --force "$TS_FLAG" --sign "$SIGNING_IDENTITY" "$DMG"
fi

echo "Packaged $DMG"
shasum -a 256 "$DMG"
