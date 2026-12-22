#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SHIM="${1:?Usage: Scripts/test-discord-launch.sh /path/to/libdrover.dylib}"
SIGNING_IDENTITY="${SIGNING_IDENTITY:--}"
SOURCE_DISCORD_APP="${SOURCE_DISCORD_APP:-}"

if [[ ! -f "$SHIM" ]]; then
    echo "Shim dylib not found at $SHIM" >&2
    exit 1
fi
SHIM="$(cd "$(dirname "$SHIM")" && pwd)/$(basename "$SHIM")"

TEMP_ROOT="$(mktemp -d)"
DMG="$TEMP_ROOT/Discord.dmg"
MOUNT="$TEMP_ROOT/mount"
DISCORD="$TEMP_ROOT/Discord.app"
CONFIG="$TEMP_ROOT/config"
USER_DATA="$TEMP_ROOT/userdata"
SIGNED_SHIM="$TEMP_ROOT/libdrover.dylib"
ENTITLEMENTS_FULL="$TEMP_ROOT/entitlements-full.plist"
ENTITLEMENTS_GPU="$TEMP_ROOT/entitlements-gpu.plist"
LOG="$TEMP_ROOT/discord.log"
PID=""
MOUNTED=0

cleanup() {
    if [[ -n "$PID" ]] && kill -0 "$PID" 2>/dev/null; then
        pkill -P "$PID" 2>/dev/null || true
        kill "$PID" 2>/dev/null || true
        for _ in 1 2 3 4 5 6; do
            if ! kill -0 "$PID" 2>/dev/null; then
                break
            fi
            sleep 0.5
        done
        if kill -0 "$PID" 2>/dev/null; then
            pkill -9 -P "$PID" 2>/dev/null || true
            kill -9 "$PID" 2>/dev/null || true
        fi
        wait "$PID" 2>/dev/null || true
    fi
    if [[ "$MOUNTED" -eq 1 ]]; then
        hdiutil detach "$MOUNT" -quiet 2>/dev/null || hdiutil detach "$MOUNT" -force -quiet 2>/dev/null || true
    fi
    rm -rf "$TEMP_ROOT"
}
trap cleanup EXIT

mkdir -p "$MOUNT" "$CONFIG" "$USER_DATA" "$TEMP_ROOT/home"

if [[ -n "$SOURCE_DISCORD_APP" && -d "$SOURCE_DISCORD_APP" ]]; then
    echo "Copying local Discord from $SOURCE_DISCORD_APP..."
    ditto "$SOURCE_DISCORD_APP" "$DISCORD"
else
    echo "Downloading official Discord macOS DMG for launch smoke test..."
    curl --fail --location --retry 3 --retry-delay 2 --silent --show-error \
        "https://discord.com/api/download?platform=osx&format=dmg" \
        --output "$DMG"
    hdiutil attach "$DMG" -nobrowse -quiet -mountpoint "$MOUNT"
    MOUNTED=1
    ditto "$MOUNT/Discord.app" "$DISCORD"
    hdiutil detach "$MOUNT" -quiet 2>/dev/null || hdiutil detach "$MOUNT" -force -quiet 2>/dev/null || true
    MOUNTED=0
fi

EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$DISCORD/Contents/Info.plist" 2>/dev/null || echo Discord)"
ENGINE="phoenix"
if [[ -d "$DISCORD/Contents/Frameworks/Electron Framework.framework" ]]; then
    ENGINE="electron"
fi

cat > "$ENTITLEMENTS_FULL" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.cs.allow-jit</key>
    <true/>
    <key>com.apple.security.cs.allow-unsigned-executable-memory</key>
    <true/>
    <key>com.apple.security.cs.disable-library-validation</key>
    <true/>
    <key>com.apple.security.cs.allow-dyld-environment-variables</key>
    <true/>
    <key>com.apple.security.device.audio-input</key>
    <true/>
    <key>com.apple.security.device.camera</key>
    <true/>
    <key>com.apple.security.network.client</key>
    <true/>
    <key>com.apple.security.network.server</key>
    <true/>
</dict>
</plist>
PLIST

cat > "$ENTITLEMENTS_GPU" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.cs.allow-unsigned-executable-memory</key>
    <true/>
    <key>com.apple.security.cs.disable-library-validation</key>
    <true/>
    <key>com.apple.security.cs.allow-dyld-environment-variables</key>
    <true/>
    <key>com.apple.security.device.audio-input</key>
    <true/>
    <key>com.apple.security.device.camera</key>
    <true/>
    <key>com.apple.security.network.client</key>
    <true/>
    <key>com.apple.security.network.server</key>
    <true/>
</dict>
</plist>
PLIST

sign_target() {
    local target="$1"
    local use_runtime="${2:-0}"
    local entitlements_file="${3:-}"
    local args=(--force --sign "$SIGNING_IDENTITY" --timestamp=none)
    if [[ "$use_runtime" == "1" && "$SIGNING_IDENTITY" != "-" ]]; then
        args+=(--options runtime)
    fi
    if [[ -n "$entitlements_file" ]]; then
        args+=(--entitlements "$entitlements_file")
    fi
    codesign "${args[@]}" "$target"
}

is_main_framework_binary() {
    local file_path="$1"
    local file_name="${file_path##*/}"
    local prefix="${file_path%.framework/*}"
    if [[ "$prefix" == "$file_path" ]]; then
        return 1
    fi
    local fw_name="${prefix##*/}"
    [[ "$file_name" == "$fw_name" ]]
}

echo "Preparing managed Discord copy ($ENGINE) with full Contents/ inside-out signing..."
cp "$SHIM" "$SIGNED_SHIM"
xattr -cr "$SIGNED_SHIM" "$DISCORD" 2>/dev/null || true
sign_target "$SIGNED_SHIM" 0 ""

# 1. Sign all loose non-symlink shared libraries and native addons across ALL of Contents/
while IFS= read -r lib; do
    [[ -n "$lib" ]] || continue
    sign_target "$lib" 0 ""
done < <(
    find "$DISCORD/Contents" -type f ! -type l \( -name "*.dylib" -o -name "*.so" -o -name "*.node" \) \
        | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-
)

# 2. Sign standalone Mach-O helper executables across ALL of Contents/ (Phoenix discord_media, updater_bootstrap, crashpad, ShipIt, etc.)
MAIN_EXEC="$DISCORD/Contents/MacOS/$EXEC_NAME"
while IFS= read -r helper_bin; do
    [[ -n "$helper_bin" ]] || continue
    if [[ "$helper_bin" == "$MAIN_EXEC" ]]; then
        continue
    fi
    rel="${helper_bin#"$DISCORD/Contents/"}"
    if [[ "$rel" == *".app/Contents/MacOS/"* ]]; then
        continue
    fi
    if is_main_framework_binary "$helper_bin"; then
        continue
    fi
    if file -b "$helper_bin" | grep -q "Mach-O"; then
        if [[ "$helper_bin" == *".framework/"* ]]; then
            sign_target "$helper_bin" 1 ""
        else
            sign_target "$helper_bin" 1 "$ENTITLEMENTS_FULL"
        fi
    fi
done < <(
    find "$DISCORD/Contents" -type f ! -type l -perm +111 \
        ! -name "*.dylib" ! -name "*.so" ! -name "*.node" \
        | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-
)

# 3. Sign all nested .framework and .app bundles across ALL of Contents/ in a single deepest-first pass
while IFS= read -r bundle_path; do
    [[ -n "$bundle_path" ]] || continue
    case "$bundle_path" in
        *.framework)
            sign_target "$bundle_path" 1 ""
            ;;
        *.app)
            helper_lower="$(printf '%s' "${bundle_path##*/}" | tr '[:upper:]' '[:lower:]')"
            if [[ "$helper_lower" == *"(gpu)"* ]]; then
                sign_target "$bundle_path" 1 "$ENTITLEMENTS_GPU"
            else
                sign_target "$bundle_path" 1 "$ENTITLEMENTS_FULL"
            fi
            ;;
    esac
done < <(
    find "$DISCORD/Contents" -type d \( -name "*.framework" -o -name "*.app" \) \
        | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-
)

# 4. Sign main Discord.app bundle last with entitlements and verify deep signature
sign_target "$DISCORD" 1 "$ENTITLEMENTS_FULL"
codesign --verify --deep --strict "$DISCORD"

printf '[drover]\nproxy = \n' > "$CONFIG/drover.ini"
if [[ -f "$ROOT/Resources/drover-packet.bin" ]]; then
    cp "$ROOT/Resources/drover-packet.bin" "$CONFIG/drover-packet.bin"
fi

LAUNCH_ARGS=()
if [[ "$ENGINE" == "electron" ]]; then
    LAUNCH_ARGS+=("--user-data-dir=$USER_DATA")
fi

echo "Launching prepared official Discord ($ENGINE) with DYLD_INSERT_LIBRARIES and DROVER_DEBUG=1..."
env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u no_proxy -u NO_PROXY \
    HOME="$TEMP_ROOT/home" \
    DISCORD_USER_DATA_DIR="$USER_DATA" \
    DROVER_MANAGED_ROOT="$DISCORD" \
    DROVER_SIGNING_IDENTITY="$SIGNING_IDENTITY" \
    DROVER_ENTITLEMENTS_PATH="$ENTITLEMENTS_FULL" \
    DROVER_CONFIG_DIR="$CONFIG" \
    DROVER_DEBUG=1 \
    DYLD_INSERT_LIBRARIES="$SIGNED_SHIM" \
    "$MAIN_EXEC" ${LAUNCH_ARGS[@]+"${LAUNCH_ARGS[@]}"} > "$LOG" 2>&1 &
PID=$!

for _ in {1..8}; do
    if ! kill -0 "$PID" 2>/dev/null; then
        details="$(tail -c 1500 "$LOG" | tr '\n' ' ' | sed 's/::/--/g')"
        echo "::error title=Discord launch smoke test failed::Prepared Discord exited early. $details"
        cat "$LOG" >&2
        exit 1
    fi
    sleep 1
done

if ! grep -Fq '[drover] loaded' "$LOG"; then
    details="$(tail -c 1500 "$LOG" | tr '\n' ' ' | sed 's/::/--/g')"
    echo "::error title=Discord launch smoke test failed::Discord stayed running but shim debug log did not confirm '[drover] loaded'. $details"
    cat "$LOG" >&2
    exit 1
fi

echo "Prepared official Discord stayed running and confirmed libdrover loaded cleanly."
grep -F '[drover]' "$LOG" | head -n 10 || true
