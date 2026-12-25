#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SHIM="${1:?Usage: Scripts/test-discord-launch.sh /path/to/libdrover.dylib [/path/to/drover-launcher]}"
LAUNCHER="${2:-$(dirname "$SHIM")/drover-launcher}"
SIGNING_IDENTITY="${SIGNING_IDENTITY:--}"
SOURCE_DISCORD_APP="${SOURCE_DISCORD_APP:-}"

if [[ ! -f "$SHIM" ]]; then
    echo "Shim dylib not found at $SHIM" >&2
    exit 1
fi
if [[ ! -f "$LAUNCHER" ]]; then
    echo "DroverLauncher binary not found at $LAUNCHER" >&2
    exit 1
fi
SHIM="$(cd "$(dirname "$SHIM")" && pwd)/$(basename "$SHIM")"
LAUNCHER="$(cd "$(dirname "$LAUNCHER")" && pwd)/$(basename "$LAUNCHER")"

TEMP_ROOT="$(mktemp -d)"
DMG="$TEMP_ROOT/Discord.dmg"
MOUNT="$TEMP_ROOT/mount"
DISCORD="$TEMP_ROOT/Discord.app"
BACKUP="$TEMP_ROOT/Discord-backup.app"
CONFIG="$TEMP_ROOT/config"
ENTITLEMENTS_DIR="$CONFIG/Entitlements"
ENTITLEMENTS_FULL="$ENTITLEMENTS_DIR/drover-full.plist"
ENTITLEMENTS_GPU="$ENTITLEMENTS_DIR/drover-gpu.plist"
LOG="$TEMP_ROOT/discord.log"
PID=""
MOUNTED=0

stop_discord() {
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
    PID=""
}

cleanup() {
    stop_discord
    if [[ "$MOUNTED" -eq 1 ]]; then
        hdiutil detach "$MOUNT" -quiet 2>/dev/null || hdiutil detach "$MOUNT" -force -quiet 2>/dev/null || true
    fi
    rm -rf "$TEMP_ROOT"
}
trap cleanup EXIT

mkdir -p "$MOUNT" "$CONFIG" "$ENTITLEMENTS_DIR" "$TEMP_ROOT/home"

if [[ -n "$SOURCE_DISCORD_APP" && -d "$SOURCE_DISCORD_APP" ]]; then
    echo "Copying local Discord from $SOURCE_DISCORD_APP..."
    ditto "$SOURCE_DISCORD_APP" "$DISCORD"
else
    echo "Downloading official Discord macOS DMG for in-place install smoke test..."
    curl --fail --location --retry 3 --retry-delay 2 --silent --show-error \
        "https://discord.com/api/download?platform=osx" \
        --output "$DMG"
    hdiutil attach "$DMG" -nobrowse -quiet -mountpoint "$MOUNT"
    MOUNTED=1
    ditto "$MOUNT/Discord.app" "$DISCORD"
    hdiutil detach "$MOUNT" -quiet 2>/dev/null || hdiutil detach "$MOUNT" -force -quiet 2>/dev/null || true
    MOUNTED=0
fi

EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$DISCORD/Contents/Info.plist" 2>/dev/null || echo Discord)"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$DISCORD/Contents/Info.plist" 2>/dev/null || true)"
if [[ -z "$BUNDLE_ID" ]]; then
    BUNDLE_ID="$(defaults read "$DISCORD/Contents/Info.plist" CFBundleIdentifier 2>/dev/null || true)"
fi
MAIN_EXEC="$DISCORD/Contents/MacOS/$EXEC_NAME"
ORIG_EXEC="$DISCORD/Contents/MacOS/${EXEC_NAME}_orig"

echo "Stock Discord entitlements (first 40 lines):"
codesign -d --entitlements :- "$DISCORD" 2>&1 | head -n 40 || true

# Save clean APFS CoW backup (fallback to ditto) before in-place install
cp -cRp "$DISCORD" "$BACKUP" 2>/dev/null || ditto "$DISCORD" "$BACKUP"
ORIG_SHA="$(shasum -a 256 "$MAIN_EXEC" | awk '{print $1}')"

cat > "$ENTITLEMENTS_FULL" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.automation.apple-events</key>
    <true/>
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
    local identifier="${4:-}"
    local args=(--force --sign "$SIGNING_IDENTITY" --timestamp=none)
    if [[ "$use_runtime" == "1" && "$SIGNING_IDENTITY" != "-" ]]; then
        args+=(--options runtime)
    fi
    if [[ -n "$identifier" ]]; then
        args+=(--identifier "$identifier")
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

echo "Performing real in-place Drover install into $DISCORD..."
mv "$MAIN_EXEC" "$ORIG_EXEC"
cp "$LAUNCHER" "$MAIN_EXEC"
chmod 755 "$MAIN_EXEC" "$ORIG_EXEC"
mkdir -p "$DISCORD/Contents/Frameworks" "$DISCORD/Contents/Resources"
cp "$SHIM" "$DISCORD/Contents/Frameworks/libdrover.dylib"
chmod 755 "$DISCORD/Contents/Frameworks/libdrover.dylib"

# Write drover-install.conf BEFORE signing so _CodeSignature/CodeResources seals cleanly
printf 'install_format=2\nprofile_key=Discord\nsigning_identity=%s\nconfig_dir=%s\n' \
    "$SIGNING_IDENTITY" "$CONFIG" > "$DISCORD/Contents/Resources/drover-install.conf"

printf '[drover]\nproxy = \n' > "$CONFIG/drover.ini"
printf 'packet_enabled=1\ndebug=1\n' > "$CONFIG/drover-prefs.conf"
if [[ -f "$ROOT/Resources/drover-packet.bin" ]]; then
    cp "$ROOT/Resources/drover-packet.bin" "$CONFIG/drover-packet.bin"
fi

xattr -cr "$DISCORD" 2>/dev/null || true

# 1. Sign all loose non-symlink shared libraries and native addons across ALL of Contents/ (includes libdrover.dylib)
while IFS= read -r lib; do
    [[ -n "$lib" ]] || continue
    sign_target "$lib" 0 ""
done < <(
    find "$DISCORD/Contents" -type f ! -type l \( -name "*.dylib" -o -name "*.so" -o -name "*.node" \) \
        | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-
)

# 2. Sign standalone Mach-O executables across ALL of Contents/ (includes Discord_orig, Phoenix helpers, crashpad, ShipIt)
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
        elif [[ "$helper_bin" == "$ORIG_EXEC" && -n "$BUNDLE_ID" ]]; then
            sign_target "$helper_bin" 1 "$ENTITLEMENTS_FULL" "$BUNDLE_ID"
        else
            sign_target "$helper_bin" 1 "$ENTITLEMENTS_FULL"
        fi
    fi
done < <(
    find "$DISCORD/Contents" -type f ! -type l -perm +111 \
        ! -name "*.dylib" ! -name "*.so" ! -name "*.node" \
        | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-
)

# 3. Sign all nested .framework and .app bundles across ALL of Contents/ in one deepest-first pass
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

# 4. Sign main Discord.app bundle last (signs Contents/MacOS/$EXEC_NAME and seals CodeResources) and verify deep signature
sign_target "$DISCORD" 1 "$ENTITLEMENTS_FULL"
codesign --verify --deep --strict "$DISCORD"

INSTALL_CONF="$DISCORD/Contents/Resources/drover-install.conf"
if ! grep -Fq 'install_format=2' "$INSTALL_CONF"; then
    echo "::error title=Install format verification failed::Expected $INSTALL_CONF to contain install_format=2." >&2
    cat "$INSTALL_CONF" >&2 || true
    exit 1
fi

EXPECTED_BUNDLE_ID="${BUNDLE_ID:-com.hnc.Discord}"
if [[ -z "$SOURCE_DISCORD_APP" ]]; then
    EXPECTED_BUNDLE_ID="com.hnc.Discord"
fi

APP_CS_INFO="$(codesign -dv "$DISCORD" 2>&1)"
ORIG_CS_INFO="$(codesign -dv "$ORIG_EXEC" 2>&1)"
APP_CS_ID="$(printf '%s\n' "$APP_CS_INFO" | awk -F= '$1 == "Identifier" && !found { print $2; found=1 }')"
ORIG_CS_ID="$(printf '%s\n' "$ORIG_CS_INFO" | awk -F= '$1 == "Identifier" && !found { print $2; found=1 }')"

if [[ "$APP_CS_ID" != "$EXPECTED_BUNDLE_ID" || "$ORIG_CS_ID" != "$EXPECTED_BUNDLE_ID" ]]; then
    echo "::error title=Codesign identifier mismatch::Expected both Discord.app and ${EXEC_NAME}_orig to have Identifier=$EXPECTED_BUNDLE_ID (got app='$APP_CS_ID', orig='$ORIG_CS_ID')." >&2
    printf '%s\n' "$APP_CS_INFO" >&2
    printf '%s\n' "$ORIG_CS_INFO" >&2
    exit 1
fi

echo "Verified drover-install.conf (install_format=2) and matching codesign Identifier=$APP_CS_ID on both Discord.app and ${EXEC_NAME}_orig."

echo "Launching patched Discord directly with ZERO DYLD/DROVER/DISCORD env vars and ZERO arguments..."
env -i \
    HOME="$TEMP_ROOT/home" \
    USER="$(id -un)" \
    PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
    TMPDIR="$TEMP_ROOT" \
    "$MAIN_EXEC" > "$LOG" 2>&1 &
PID=$!

for _ in {1..8}; do
    if ! kill -0 "$PID" 2>/dev/null; then
        details="$(tail -c 1500 "$LOG" | tr '\n' ' ' | sed 's/::/--/g')"
        echo "::error title=In-place Discord launch smoke test failed::Patched Discord exited early. $details"
        cat "$LOG" >&2
        exit 1
    fi
    sleep 1
done

if ! grep -Fq '[drover] loaded' "$LOG"; then
    details="$(tail -c 1500 "$LOG" | tr '\n' ' ' | sed 's/::/--/g')"
    echo "::error title=In-place Discord launch smoke test failed::Discord stayed running but stdout/stderr did not confirm '[drover] loaded'. $details"
    cat "$LOG" >&2
    exit 1
fi

SHIM_LOG="$CONFIG/drover-shim.log"
if [[ ! -f "$SHIM_LOG" ]] || ! grep -Fq '[drover] loaded' "$SHIM_LOG"; then
    details="$(tail -c 1500 "$LOG" | tr '\n' ' ' | sed 's/::/--/g')"
    echo "::error title=In-place Discord launch smoke test failed::Expected $SHIM_LOG to exist and contain '[drover] loaded' when debug=1. $details"
    cat "$LOG" >&2
    exit 1
fi

echo "Patched official Discord stayed running with zero wrapper env/args and confirmed '[drover] loaded' in both stderr and drover-shim.log."
grep -F '[drover]' "$SHIM_LOG" | head -n 10 || true

stop_discord

echo "Verifying clean in-place Uninstall restores stock Discord..."
STAGE_RESTORE="$TEMP_ROOT/Discord-restore.app"
cp -cRp "$BACKUP" "$STAGE_RESTORE" 2>/dev/null || ditto "$BACKUP" "$STAGE_RESTORE"
mv "$DISCORD" "$TEMP_ROOT/Discord-old.app"
mv "$STAGE_RESTORE" "$DISCORD"
rm -rf "$TEMP_ROOT/Discord-old.app" "$BACKUP"

if [[ ! -x "$MAIN_EXEC" ]]; then
    echo "::error title=Uninstall verification failed::Restored Discord executable missing."
    exit 1
fi
if [[ -e "$ORIG_EXEC" || -e "$DISCORD/Contents/Frameworks/libdrover.dylib" || -e "$DISCORD/Contents/Resources/drover-install.conf" ]]; then
    echo "::error title=Uninstall verification failed::Drover files remained after uninstall."
    exit 1
fi
RESTORED_SHA="$(shasum -a 256 "$MAIN_EXEC" | awk '{print $1}')"
if [[ "$RESTORED_SHA" != "$ORIG_SHA" ]]; then
    echo "::error title=Uninstall verification failed::Restored Discord binary SHA-256 mismatch."
    exit 1
fi

echo "Verified clean uninstall restored byte-identical stock Discord."
