#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIGURATION="${CONFIGURATION:-release}"
UNIVERSAL="${UNIVERSAL:-0}"
SIGNING_IDENTITY="${SIGNING_IDENTITY:--}"
SKIP_TESTS="${SKIP_TESTS:-0}"
RUN_DISCORD_SMOKE="${RUN_DISCORD_SMOKE:-0}"
APP="$ROOT/build/Discord Drover.app"

cd "$ROOT"

SHIM=""
LAUNCHER=""
APP_BIN=""
TEMP_DIR=""
cleanup() {
    if [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" ]]; then
        rm -rf "$TEMP_DIR"
    fi
}
trap cleanup EXIT

ensure_temp_dir() {
    if [[ -z "$TEMP_DIR" ]]; then
        TEMP_DIR="$(mktemp -d -t drover-build)"
    fi
}

if [[ "$UNIVERSAL" == "1" ]]; then
    echo "Building universal (arm64 + x86_64) DiscordDrover, DroverShim, and DroverLauncher ($CONFIGURATION)..."
    swift build -c "$CONFIGURATION" --arch arm64 --arch x86_64 --product DiscordDrover
    swift build -c "$CONFIGURATION" --arch arm64 --arch x86_64 --product DroverShim || true
    swift build -c "$CONFIGURATION" --arch arm64 --arch x86_64 --product DroverLauncher || true
    BIN_DIR="$(swift build -c "$CONFIGURATION" --arch arm64 --arch x86_64 --show-bin-path)"
    APP_BIN="$BIN_DIR/DiscordDrover"

    CANDIDATE_SHIM="$BIN_DIR/libDroverShim.dylib"
    if [[ -f "$CANDIDATE_SHIM" ]] && lipo -archs "$CANDIDATE_SHIM" 2>/dev/null | grep -q "arm64" \
        && lipo -archs "$CANDIDATE_SHIM" 2>/dev/null | grep -q "x86_64"; then
        SHIM="$CANDIDATE_SHIM"
    else
        ARM_SHIM="$ROOT/.build/arm64-apple-macosx/$CONFIGURATION/libDroverShim.dylib"
        X86_SHIM="$ROOT/.build/x86_64-apple-macosx/$CONFIGURATION/libDroverShim.dylib"
        ensure_temp_dir
        TEMP_SHIM="$TEMP_DIR/libdrover.dylib"
        if [[ -f "$ARM_SHIM" && -f "$X86_SHIM" ]]; then
            echo "Combining arm64 and x86_64 DroverShim slices with lipo..."
            lipo -create "$ARM_SHIM" "$X86_SHIM" -output "$TEMP_SHIM"
        else
            echo "Compiling universal (arm64 + x86_64) libdrover.dylib directly with clang..."
            clang -std=c11 -Wall -Wextra -Werror -O2 -dynamiclib -fPIC \
                -arch arm64 -arch x86_64 \
                -mmacosx-version-min=13.0 \
                -I"$ROOT/Sources/DroverShim/include" \
                -install_name "@rpath/libdrover.dylib" \
                -framework CoreFoundation \
                -framework CFNetwork \
                -framework SystemConfiguration \
                -o "$TEMP_SHIM" \
                "$ROOT/Sources/DroverShim/DroverShim.c"
        fi
        SHIM="$TEMP_SHIM"
    fi

    CANDIDATE_LAUNCHER="$BIN_DIR/DroverLauncher"
    if [[ -f "$CANDIDATE_LAUNCHER" ]] && lipo -archs "$CANDIDATE_LAUNCHER" 2>/dev/null | grep -q "arm64" \
        && lipo -archs "$CANDIDATE_LAUNCHER" 2>/dev/null | grep -q "x86_64"; then
        LAUNCHER="$CANDIDATE_LAUNCHER"
    else
        ARM_LAUNCHER="$ROOT/.build/arm64-apple-macosx/$CONFIGURATION/DroverLauncher"
        X86_LAUNCHER="$ROOT/.build/x86_64-apple-macosx/$CONFIGURATION/DroverLauncher"
        ensure_temp_dir
        TEMP_LAUNCHER="$TEMP_DIR/drover-launcher"
        if [[ -f "$ARM_LAUNCHER" && -f "$X86_LAUNCHER" ]]; then
            echo "Combining arm64 and x86_64 DroverLauncher slices with lipo..."
            lipo -create "$ARM_LAUNCHER" "$X86_LAUNCHER" -output "$TEMP_LAUNCHER"
        else
            echo "Compiling universal (arm64 + x86_64) drover-launcher directly with clang..."
            clang -std=c11 -Wall -Wextra -Werror -O2 \
                -arch arm64 -arch x86_64 \
                -mmacosx-version-min=13.0 \
                -o "$TEMP_LAUNCHER" \
                "$ROOT/Sources/DroverLauncher/main.c"
        fi
        LAUNCHER="$TEMP_LAUNCHER"
    fi
else
    echo "Building native DiscordDrover, DroverShim, and DroverLauncher ($CONFIGURATION)..."
    swift build -c "$CONFIGURATION" --product DiscordDrover
    swift build -c "$CONFIGURATION" --product DroverShim
    swift build -c "$CONFIGURATION" --product DroverLauncher
    BIN_DIR="$(swift build -c "$CONFIGURATION" --show-bin-path)"
    APP_BIN="$BIN_DIR/DiscordDrover"
    SHIM="$BIN_DIR/libDroverShim.dylib"
    LAUNCHER="$BIN_DIR/DroverLauncher"
fi

if [[ ! -f "$APP_BIN" ]]; then
    echo "Could not locate built DiscordDrover binary at $APP_BIN" >&2
    exit 1
fi

if [[ ! -f "$SHIM" ]]; then
    echo "Could not locate built DroverShim dylib at $SHIM" >&2
    exit 1
fi

if [[ ! -f "$LAUNCHER" ]]; then
    echo "Could not locate built DroverLauncher binary at $LAUNCHER" >&2
    exit 1
fi

if [[ ! -f "$ROOT/App/Info.plist" ]]; then
    echo "Missing App/Info.plist at $ROOT/App/Info.plist" >&2
    exit 1
fi

if [[ ! -f "$ROOT/Resources/drover-packet.bin" ]]; then
    echo "Missing default UDP packet at $ROOT/Resources/drover-packet.bin" >&2
    exit 1
fi

if [[ ! -f "$ROOT/Resources/AppIcon.icns" ]]; then
    echo "Missing macOS app icon at $ROOT/Resources/AppIcon.icns" >&2
    exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/App/Info.plist" "$APP/Contents/Info.plist"
cp "$APP_BIN" "$APP/Contents/MacOS/DiscordDrover"
chmod 755 "$APP/Contents/MacOS/DiscordDrover"
cp "$SHIM" "$APP/Contents/Resources/libdrover.dylib"
chmod 755 "$APP/Contents/Resources/libdrover.dylib"
cp "$LAUNCHER" "$APP/Contents/Resources/drover-launcher"
chmod 755 "$APP/Contents/Resources/drover-launcher"
cp "$ROOT/Resources/drover-packet.bin" "$APP/Contents/Resources/drover-packet.bin"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

# Ensure portable install_name on libdrover.dylib before signing
install_name_tool -id "@rpath/libdrover.dylib" "$APP/Contents/Resources/libdrover.dylib"
xattr -cr "$APP" 2>/dev/null || true

# Inside-out signing: sign bundled dylib and launcher first, then the app bundle (never --deep)
if [[ "$SIGNING_IDENTITY" == "-" ]]; then
    codesign --force --sign - --timestamp=none "$APP/Contents/Resources/libdrover.dylib"
    codesign --force --sign - --timestamp=none "$APP/Contents/Resources/drover-launcher"
    codesign --force --sign - --timestamp=none "$APP"
else
    TS_FLAG="--timestamp=none"
    if [[ "$SIGNING_IDENTITY" == "Developer ID"* || "${ENABLE_TIMESTAMP:-0}" == "1" ]]; then
        TS_FLAG="--timestamp"
    fi
    ensure_temp_dir
    APP_ENTITLEMENTS="$TEMP_DIR/drover-app-entitlements.plist"
    cat > "$APP_ENTITLEMENTS" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.device.audio-input</key>
    <true/>
    <key>com.apple.security.device.camera</key>
    <true/>
</dict>
</plist>
PLIST
    codesign --force "$TS_FLAG" --options runtime --sign "$SIGNING_IDENTITY" \
        "$APP/Contents/Resources/libdrover.dylib"
    codesign --force "$TS_FLAG" --options runtime --sign "$SIGNING_IDENTITY" \
        "$APP/Contents/Resources/drover-launcher"
    codesign --force "$TS_FLAG" --options runtime --entitlements "$APP_ENTITLEMENTS" \
        --sign "$SIGNING_IDENTITY" "$APP"
fi

codesign --verify --strict "$APP/Contents/Resources/libdrover.dylib"
codesign --verify --strict "$APP/Contents/Resources/drover-launcher"
codesign --verify --deep --strict "$APP"

echo "Built $APP"
echo "  DiscordDrover archs:   $(lipo -archs "$APP/Contents/MacOS/DiscordDrover")"
echo "  libdrover.dylib archs: $(lipo -archs "$APP/Contents/Resources/libdrover.dylib")"
echo "  drover-launcher archs: $(lipo -archs "$APP/Contents/Resources/drover-launcher")"

if [[ "$SKIP_TESTS" != "1" ]]; then
    bash "$ROOT/Scripts/test-shim.sh" \
        "$APP/Contents/Resources/libdrover.dylib" \
        "$APP/Contents/Resources/drover-launcher"
fi

if [[ "$RUN_DISCORD_SMOKE" == "1" ]]; then
    bash "$ROOT/Scripts/test-discord-launch.sh" \
        "$APP/Contents/Resources/libdrover.dylib" \
        "$APP/Contents/Resources/drover-launcher"
fi
