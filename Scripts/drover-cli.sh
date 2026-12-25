#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SUPPORT_DIR="${DROVER_CONFIG_DIR:-$HOME/Library/Application Support/Discord Drover}"
ACTION="install"
CHANNEL="stable"
CUSTOM_APP=""
RAW_PROXY=""
PACKET_ARG=""
SHIM_PATH=""
LAUNCHER_PATH=""
SIGNING_IDENTITY="${SIGNING_IDENTITY:-}"
DEBUG_MODE=0
FORCE_REINSTALL=0
OPEN_AFTER=0

LAUNCHER_MARKER="discord-drover-macos-launcher-v1"
INSTALL_FORMAT="2"

usage() {
    cat <<'EOF'
Usage: Scripts/drover-cli.sh [install|uninstall|status] [options]

In-place CLI installer and configurator for Discord Drover on macOS.
Patches Discord once so you can open Discord normally from your Dock or
Applications with full GPU acceleration and no extra launcher app running.
Saves an instant APFS backup before patching so uninstall restores stock Discord.

Actions:
  install              Install Drover into Discord or update settings (default)
  uninstall            Restore stock Discord from backup (or re-sign _orig fallback)
  status               Show current install state, engine, and saved settings

Options:
  --channel <name>     Discord channel: stable (default), canary, ptb, development, or phoenix
  --app <path>         Path to any Discord .app bundle (overrides --channel)
  --proxy <url>        Proxy URL or "direct" (default: direct)
                       Examples:
                         --proxy direct
                         --proxy http://127.0.0.1:8080
                         --proxy http://user:pass@127.0.0.1:8080
                         --proxy socks5://127.0.0.1:1080
                         --proxy socks5://user:pass@127.0.0.1:1080
  --packet <path|none> Path to custom drover-packet.bin, or "none" to disable
  --debug              Enable DROVER_DEBUG=1 lifecycle logging in drover-prefs.conf
  --shim <path>        Explicit path to libdrover.dylib
  --launcher <path>    Explicit path to drover-launcher
  --identity <id>      Codesign identity hash/name, or "-" for ad-hoc
  --reinstall          Force full re-patch and inside-out re-signing
  --open               Open Discord immediately after install
  -h, --help           Show this help message
EOF
}

if [[ $# -gt 0 ]]; then
    case "$1" in
        install|uninstall|status)
            ACTION="$1"
            shift
            ;;
    esac
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        --proxy)
            RAW_PROXY="${2:?Missing value for --proxy}"
            shift 2
            ;;
        --channel)
            CHANNEL="${2:?Missing value for --channel}"
            shift 2
            ;;
        --app)
            CUSTOM_APP="${2:?Missing value for --app}"
            shift 2
            ;;
        --packet)
            PACKET_ARG="${2:?Missing value for --packet}"
            shift 2
            ;;
        --shim)
            SHIM_PATH="${2:?Missing value for --shim}"
            shift 2
            ;;
        --launcher)
            LAUNCHER_PATH="${2:?Missing value for --launcher}"
            shift 2
            ;;
        --identity)
            SIGNING_IDENTITY="${2:?Missing value for --identity}"
            shift 2
            ;;
        --debug)
            DEBUG_MODE=1
            shift
            ;;
        --reinstall)
            FORCE_REINSTALL=1
            shift
            ;;
        --open)
            OPEN_AFTER=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1 (try --help)" >&2
            exit 2
            ;;
    esac
done

sanitize_profile_key() {
    local raw_name="$1"
    local no_spaces cleaned
    no_spaces="${raw_name// /}"
    cleaned="$(printf '%s' "$no_spaces" | LC_ALL=C sed 's/[^A-Za-z0-9_-]/-/g; s/^[-._]*//; s/[-._]*$//')"
    if [[ -z "$cleaned" ]]; then
        printf 'Discord'
    else
        printf '%s' "$cleaned"
    fi
}

SOURCE_APP=""
if [[ -n "$CUSTOM_APP" ]]; then
    while [[ "$CUSTOM_APP" == */ && "$CUSTOM_APP" != "/" ]]; do
        CUSTOM_APP="${CUSTOM_APP%/}"
    done
    if [[ ! -d "$CUSTOM_APP" || "$CUSTOM_APP" != *.app ]]; then
        echo "Invalid --app path '$CUSTOM_APP'. Expected an existing .app bundle." >&2
        exit 1
    fi
    SOURCE_APP="$(cd "$(dirname "$CUSTOM_APP")" && pwd)/$(basename "$CUSTOM_APP")"
    APP_NAME="$(basename "$SOURCE_APP")"
    EXEC_NAME="${APP_NAME%.app}"
    CHANNEL_KEY="$(sanitize_profile_key "${APP_NAME%.app}")"
else
    CHANNEL_LOWER="$(printf '%s' "$CHANNEL" | tr '[:upper:]' '[:lower:]')"
    case "$CHANNEL_LOWER" in
        stable|discord)
            CHANNEL_KEY="Discord"
            APP_NAME="Discord.app"
            EXEC_NAME="Discord"
            ;;
        canary)
            CHANNEL_KEY="DiscordCanary"
            APP_NAME="Discord Canary.app"
            EXEC_NAME="Discord Canary"
            ;;
        ptb)
            CHANNEL_KEY="DiscordPTB"
            APP_NAME="Discord PTB.app"
            EXEC_NAME="Discord PTB"
            ;;
        development|dev)
            CHANNEL_KEY="DiscordDevelopment"
            APP_NAME="Discord Development.app"
            EXEC_NAME="Discord Development"
            ;;
        phoenix)
            CHANNEL_KEY="DiscordPhoenix"
            APP_NAME="Discord Phoenix.app"
            EXEC_NAME="Discord Phoenix"
            ;;
        *)
            echo "Unsupported channel '$CHANNEL'. Use stable, canary, ptb, development, or phoenix (or pass --app)." >&2
            exit 2
            ;;
    esac

    for candidate in "/Applications/$APP_NAME" "$HOME/Applications/$APP_NAME"; do
        if [[ -d "$candidate" ]]; then
            SOURCE_APP="$candidate"
            break
        fi
    done
    if [[ -z "$SOURCE_APP" ]]; then
        echo "Could not find $APP_NAME in /Applications or ~/Applications." >&2
        echo "Install Discord from https://discord.com/download or pass --app /path/to/App.app." >&2
        exit 1
    fi
fi

PLIST_EXEC="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$SOURCE_APP/Contents/Info.plist" 2>/dev/null || true)"
if [[ -n "$PLIST_EXEC" ]]; then
    EXEC_NAME="$PLIST_EXEC"
fi

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SOURCE_APP/Contents/Info.plist" 2>/dev/null || true)"
if [[ -z "$BUNDLE_ID" ]]; then
    BUNDLE_ID="$(defaults read "$SOURCE_APP/Contents/Info.plist" CFBundleIdentifier 2>/dev/null || true)"
fi

ENGINE="phoenix"
if [[ -d "$SOURCE_APP/Contents/Frameworks/Electron Framework.framework" ]]; then
    ENGINE="electron"
fi

MAIN_EXEC="$SOURCE_APP/Contents/MacOS/$EXEC_NAME"
ORIG_EXEC="$SOURCE_APP/Contents/MacOS/${EXEC_NAME}_orig"
INSTALL_DYLIB="$SOURCE_APP/Contents/Frameworks/libdrover.dylib"
INSTALL_CONF="$SOURCE_APP/Contents/Resources/drover-install.conf"
BACKUP_DIR="$SUPPORT_DIR/Backups"
BACKUP_APP="$BACKUP_DIR/$CHANNEL_KEY.app"
USER_DATA_DIR="$SUPPORT_DIR/UserData/$CHANNEL_KEY"
SIGNING_STATE_DIR="$SUPPORT_DIR/SigningState"
SIGNING_STATE_FILE="$SIGNING_STATE_DIR/$CHANNEL_KEY.identity"
ENTITLEMENTS_DIR="$SUPPORT_DIR/Entitlements"
ENTITLEMENTS_FULL="$ENTITLEMENTS_DIR/drover-full.plist"
ENTITLEMENTS_GPU="$ENTITLEMENTS_DIR/drover-gpu.plist"
ENTITLEMENTS_RESTORE_FULL="$ENTITLEMENTS_DIR/drover-restore-full.plist"
ENTITLEMENTS_RESTORE_GPU="$ENTITLEMENTS_DIR/drover-restore-gpu.plist"

is_launcher_binary() {
    local target="$1"
    [[ -f "$target" ]] && LC_ALL=C grep -aFq "$LAUNCHER_MARKER" "$target"
}

read_conf_value() {
    local file="$1"
    local key="$2"
    [[ -f "$file" ]] || return 0
    awk -F= -v k="$key" '
        $1 == k {
            sub(/^[^=]*=/, "")
            gsub(/^[ \t]+|[ \t]+$/, "")
            print
            exit
        }
    ' "$file"
}

check_target_not_running() {
    if ps -eo args= | DROVER_MATCH_PREFIX="$SOURCE_APP/Contents/MacOS/" \
        awk 'BEGIN { p = ENVIRON["DROVER_MATCH_PREFIX"] } { sub(/^[ \t]+/, ""); if (index($0, p) == 1) { found=1; exit } } END { exit !found }'; then
        echo "$APP_NAME is currently running. Quit $APP_NAME first (Cmd+Q), then run this command again." >&2
        exit 1
    fi
}

identity_is_valid() {
    local candidate="$1"
    [[ -n "$candidate" ]] || return 1
    if [[ "$candidate" == "-" ]]; then
        return 0
    fi
    local identities line hash
    identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    while IFS= read -r line; do
        [[ "$line" == *"CSSMERR"* || "$line" == *"REVOKED"* ]] && continue
        [[ "$line" == *"\"" ]] || continue
        hash="$(printf '%s\n' "$line" | awk '{print $2}')"
        if [[ "$hash" == "$candidate" || "$line" == *"\"$candidate\"" ]]; then
            return 0
        fi
    done <<< "$identities"
    return 1
}

pick_signing_identity() {
    local identities line hash prefix match
    identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    for prefix in \
        "Apple Development:" \
        "Developer ID Application:" \
        "Apple Distribution:" \
        "Discord Drover Local Signing"; do
        while IFS= read -r line; do
            [[ "$line" == *"CSSMERR"* || "$line" == *"REVOKED"* ]] && continue
            [[ "$line" == *"\"" ]] || continue
            match=0
            if [[ "$prefix" == "Discord Drover Local Signing" ]]; then
                [[ "$line" == *"\"Discord Drover Local Signing\"" ]] && match=1
            else
                [[ "$line" == *"\"$prefix"* ]] && match=1
            fi
            if [[ "$match" -eq 1 ]]; then
                hash="$(printf '%s\n' "$line" | awk '{print $2}')"
                if [[ "$hash" =~ ^[0-9A-Fa-f]{40}$ ]]; then
                    printf '%s' "$hash"
                    return 0
                fi
            fi
        done <<< "$identities"
    done

    local macos_major
    macos_major="$(sw_vers -productVersion 2>/dev/null | cut -d. -f1 || echo 15)"
    if [[ "$macos_major" =~ ^[0-9]+$ ]] && (( 10#$macos_major >= 26 )); then
        echo "Warning: No codesigning certificate found on macOS $macos_major." >&2
        echo "macOS 26+ may block ad-hoc signed copies of Discord, and ad-hoc signing blocks Keybinds & Screen Sharing." >&2
        echo "Open Discord Drover.app -> Advanced & Troubleshooting -> Create Local Certificate, or pass --identity." >&2
    else
        echo "Warning: No codesigning certificate found; falling back to ad-hoc signing (-)." >&2
        echo "Ad-hoc signing blocks macOS Keybinds (Input Monitoring / Accessibility) and Screen Sharing." >&2
        echo "Open Discord Drover.app -> Create Local Certificate, or pass --identity." >&2
    fi
    printf '%s' "-"
}

reset_tcc_permissions() {
    local bundle_id="$1"
    [[ -n "$bundle_id" ]] || return 0
    local service
    for service in ScreenCapture AudioCapture ListenEvent Accessibility Microphone Camera; do
        /usr/bin/tccutil reset "$service" "$bundle_id" >/dev/null 2>&1 || true
    done
}

write_drover_entitlements() {
    mkdir -p "$ENTITLEMENTS_DIR"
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
}

write_restore_entitlements() {
    mkdir -p "$ENTITLEMENTS_DIR"
    cat > "$ENTITLEMENTS_RESTORE_FULL" <<'PLIST'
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

    cat > "$ENTITLEMENTS_RESTORE_GPU" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.cs.allow-unsigned-executable-memory</key>
    <true/>
    <key>com.apple.security.cs.disable-library-validation</key>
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
}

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

resign_bundle_inside_out() {
    local app_bundle="${1%/}"
    local main_exec_name="$2"
    local full_ent="${3:-$ENTITLEMENTS_FULL}"
    local gpu_ent="${4:-$ENTITLEMENTS_GPU}"
    local main_exec_path="$app_bundle/Contents/MacOS/$main_exec_name"
    local orig_exec_path="$app_bundle/Contents/MacOS/${main_exec_name}_orig"
    local bundle_id
    bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app_bundle/Contents/Info.plist" 2>/dev/null || true)"
    if [[ -z "$bundle_id" ]]; then
        bundle_id="$(defaults read "$app_bundle/Contents/Info.plist" CFBundleIdentifier 2>/dev/null || true)"
    fi

    xattr -cr "$app_bundle" 2>/dev/null || true

    # 1. All loose non-symlink native libraries across ALL of Contents/ (includes libdrover.dylib)
    while IFS= read -r lib; do
        [[ -n "$lib" ]] || continue
        sign_target "$lib" 0 ""
    done < <(
        find "$app_bundle/Contents" -type f ! -type l \( -name "*.dylib" -o -name "*.so" -o -name "*.node" \) \
            | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-
    )

    # 2. All standalone Mach-O executables across ALL of Contents/ (includes <exe>_orig, Phoenix helpers, crashpad, ShipIt)
    while IFS= read -r helper_bin; do
        [[ -n "$helper_bin" ]] || continue
        if [[ "$helper_bin" == "$main_exec_path" ]]; then
            continue
        fi
        local rel="${helper_bin#"$app_bundle/Contents/"}"
        if [[ "$rel" == *".app/Contents/MacOS/"* ]]; then
            continue
        fi
        if is_main_framework_binary "$helper_bin"; then
            continue
        fi
        if file -b "$helper_bin" | grep -q "Mach-O"; then
            if [[ "$helper_bin" == *".framework/"* ]]; then
                sign_target "$helper_bin" 1 ""
            elif [[ "$helper_bin" == "$orig_exec_path" && -n "$bundle_id" ]]; then
                sign_target "$helper_bin" 1 "$full_ent" "$bundle_id"
            else
                sign_target "$helper_bin" 1 "$full_ent"
            fi
        fi
    done < <(
        find "$app_bundle/Contents" -type f ! -type l -perm +111 \
            ! -name "*.dylib" ! -name "*.so" ! -name "*.node" \
            | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-
    )

    # 3. All nested .framework and .app bundles across ALL of Contents/ in one deepest-first pass
    while IFS= read -r bundle_path; do
        [[ -n "$bundle_path" ]] || continue
        case "$bundle_path" in
            *.framework)
                sign_target "$bundle_path" 1 ""
                ;;
            *.app)
                local helper_lower
                helper_lower="$(printf '%s' "${bundle_path##*/}" | tr '[:upper:]' '[:lower:]')"
                if [[ "$helper_lower" == *"(gpu)"* ]]; then
                    sign_target "$bundle_path" 1 "$gpu_ent"
                else
                    sign_target "$bundle_path" 1 "$full_ent"
                fi
                ;;
        esac
    done < <(
        find "$app_bundle/Contents" -type d \( -name "*.framework" -o -name "*.app" \) \
            | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-
    )

    # 4. Main .app bundle last (signs Contents/MacOS/$main_exec_name and seals CodeResources)
    sign_target "$app_bundle" 1 "$full_ent"
}

# --------------------------------------------------------------------------
# status subcommand
# --------------------------------------------------------------------------
if [[ "$ACTION" == "status" ]]; then
    echo "App:          $SOURCE_APP"
    echo "Engine:       $ENGINE"
    echo "Profile key:  $CHANNEL_KEY"
    if is_launcher_binary "$MAIN_EXEC" && [[ -x "$ORIG_EXEC" ]]; then
        echo "State:        Installed (in-place)"
        echo "Install conf: $INSTALL_CONF"
        if [[ -f "$INSTALL_CONF" ]]; then
            echo "  format:     $(read_conf_value "$INSTALL_CONF" install_format)"
            echo "  identity:   $(read_conf_value "$INSTALL_CONF" signing_identity)"
            echo "  config_dir: $(read_conf_value "$INSTALL_CONF" config_dir)"
        fi
    else
        echo "State:        Not installed (stock)"
    fi
    if [[ -d "$BACKUP_APP" ]]; then
        echo "Backup:       Present ($BACKUP_APP)"
    else
        echo "Backup:       None"
    fi
    if [[ -f "$SUPPORT_DIR/drover.ini" ]]; then
        ini_proxy="$(awk -F= 'tolower($1) ~ /^[ \t]*proxy[ \t]*$/ { sub(/^[^=]*=/, ""); gsub(/^[ \t]+|[ \t]+$/, ""); print; exit }' "$SUPPORT_DIR/drover.ini")"
        if [[ -n "$ini_proxy" ]]; then
            echo "Saved proxy:  configured (see $SUPPORT_DIR/drover.ini)"
        else
            echo "Saved proxy:  direct"
        fi
    fi
    if [[ -f "$SUPPORT_DIR/drover-prefs.conf" ]]; then
        echo "Prefs:        packet_enabled=$(read_conf_value "$SUPPORT_DIR/drover-prefs.conf" packet_enabled), debug=$(read_conf_value "$SUPPORT_DIR/drover-prefs.conf" debug)"
    fi
    if [[ -f "$SUPPORT_DIR/drover-shim.log" ]]; then
        log_bytes="$(stat -f '%z' "$SUPPORT_DIR/drover-shim.log" 2>/dev/null || wc -c < "$SUPPORT_DIR/drover-shim.log" | tr -d '[:space:]')"
        echo "Debug log:    $SUPPORT_DIR/drover-shim.log (${log_bytes} bytes)"
    fi
    exit 0
fi

# --------------------------------------------------------------------------
# uninstall subcommand
# --------------------------------------------------------------------------
if [[ "$ACTION" == "uninstall" ]]; then
    check_target_not_running

    if [[ -d "$BACKUP_APP" ]]; then
        PARENT_DIR="$(dirname "$SOURCE_APP")"
        if [[ ! -w "$PARENT_DIR" || ! -w "$SOURCE_APP" ]]; then
            echo "Cannot restore $SOURCE_APP (bundle or parent directory $PARENT_DIR is not writable). Run with sudo if root-owned." >&2
            exit 1
        fi
        echo "Restoring stock $APP_NAME from backup ($BACKUP_APP)..."
        STAGE_APP="$PARENT_DIR/.${APP_NAME}.drover-restore.$$"
        OLD_APP="$PARENT_DIR/.${APP_NAME}.drover-old.$$"
        rm -rf "$STAGE_APP" "$OLD_APP"
        cp -cRp "$BACKUP_APP" "$STAGE_APP" 2>/dev/null || ditto "$BACKUP_APP" "$STAGE_APP"
        mv "$SOURCE_APP" "$OLD_APP"
        if ! mv "$STAGE_APP" "$SOURCE_APP"; then
            mv "$OLD_APP" "$SOURCE_APP" 2>/dev/null || true
            rm -rf "$STAGE_APP"
            echo "Failed to swap restored backup into $SOURCE_APP." >&2
            exit 1
        fi
        rm -rf "$OLD_APP" "$BACKUP_APP"
        xattr -dr com.apple.quarantine "$SOURCE_APP" 2>/dev/null || true
        reset_tcc_permissions "$BUNDLE_ID"
        rm -f "$SIGNING_STATE_FILE" "$USER_DATA_DIR/.drover-signing-id"
        echo "Uninstalled Drover and restored stock $APP_NAME."
        exit 0
    fi

    if [[ ! -w "$SOURCE_APP" || ! -w "$SOURCE_APP/Contents/MacOS" ]]; then
        echo "Cannot modify $SOURCE_APP (not writable by current user). Run with sudo if it is root-owned." >&2
        exit 1
    fi

    if ! is_launcher_binary "$MAIN_EXEC"; then
        echo "Drover is not currently installed in $SOURCE_APP."
        exit 0
    fi
    if [[ ! -x "$ORIG_EXEC" ]] || is_launcher_binary "$ORIG_EXEC"; then
        echo "Cannot uninstall safely: $ORIG_EXEC is missing or invalid and no backup exists." >&2
        echo "Reinstall Discord from https://discord.com/download to restore stock files." >&2
        exit 1
    fi

    # Read recorded signing identity BEFORE deleting drover-install.conf so we can cleanly re-sign without dyld entitlements
    SAVED_ID="$(read_conf_value "$INSTALL_CONF" signing_identity)"
    if [[ -z "$SIGNING_IDENTITY" ]]; then
        if [[ -n "$SAVED_ID" ]] && identity_is_valid "$SAVED_ID"; then
            SIGNING_IDENTITY="$SAVED_ID"
        else
            SIGNING_IDENTITY="$(pick_signing_identity)"
        fi
    fi

    echo "Restoring original executable and cleanly re-signing $SOURCE_APP (identity: $SIGNING_IDENTITY)..."
    mv -f "$ORIG_EXEC" "$MAIN_EXEC"
    rm -f "$INSTALL_DYLIB" "$INSTALL_CONF"

    write_restore_entitlements
    resign_bundle_inside_out "$SOURCE_APP" "$EXEC_NAME" "$ENTITLEMENTS_RESTORE_FULL" "$ENTITLEMENTS_RESTORE_GPU"
    xattr -dr com.apple.quarantine "$SOURCE_APP" 2>/dev/null || true
    reset_tcc_permissions "$BUNDLE_ID"
    rm -f "$SIGNING_STATE_FILE" "$USER_DATA_DIR/.drover-signing-id"

    if ! codesign --verify --deep --strict "$SOURCE_APP" >/dev/null 2>&1; then
        echo "Warning: $SOURCE_APP was restored but failed deep code-signature verification." >&2
        echo "Reinstall Discord from https://discord.com/download for a fresh stock signature." >&2
        exit 1
    fi

    echo "Uninstalled Drover and cleanly re-signed $APP_NAME (no stock backup was present)."
    exit 0
fi

# --------------------------------------------------------------------------
# install subcommand
# --------------------------------------------------------------------------

# Locate libdrover.dylib and drover-launcher
if [[ -z "$SHIM_PATH" ]]; then
    for candidate in \
        "$ROOT/build/Discord Drover.app/Contents/Resources/libdrover.dylib" \
        "$HOME/Applications/Discord Drover.app/Contents/Resources/libdrover.dylib" \
        "/Applications/Discord Drover.app/Contents/Resources/libdrover.dylib"; do
        if [[ -f "$candidate" ]]; then
            SHIM_PATH="$candidate"
            break
        fi
    done
fi

if [[ -z "$LAUNCHER_PATH" ]]; then
    for candidate in \
        "$ROOT/build/Discord Drover.app/Contents/Resources/drover-launcher" \
        "$HOME/Applications/Discord Drover.app/Contents/Resources/drover-launcher" \
        "/Applications/Discord Drover.app/Contents/Resources/drover-launcher"; do
        if [[ -f "$candidate" ]]; then
            LAUNCHER_PATH="$candidate"
            break
        fi
    done
fi

if [[ -z "$SHIM_PATH" || ! -f "$SHIM_PATH" || -z "$LAUNCHER_PATH" || ! -f "$LAUNCHER_PATH" ]]; then
    echo "Bundled libdrover.dylib or drover-launcher not found; building Discord Drover first..."
    SKIP_TESTS=1 bash "$ROOT/Scripts/build-app.sh"
    SHIM_PATH="$ROOT/build/Discord Drover.app/Contents/Resources/libdrover.dylib"
    LAUNCHER_PATH="$ROOT/build/Discord Drover.app/Contents/Resources/drover-launcher"
fi

# Parse proxy URL (Direct, HTTP, SOCKS5; handles IPv6 [::1]:port and passwords with :, /, or @)
PROXY_MODE="direct"
PROXY_SCHEME=""
PROXY_HOST=""
PROXY_PORT=""
PROXY_USER=""
PROXY_PASS=""
INI_PROXY_VALUE=""

trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

RAW_PROXY="$(trim_ws "$RAW_PROXY")"
if [[ -n "$RAW_PROXY" && "$(printf '%s' "$RAW_PROXY" | tr '[:upper:]' '[:lower:]')" != "direct" ]]; then
    authority="$RAW_PROXY"
    if [[ "$authority" == *"://"* ]]; then
        scheme_raw="${authority%%://*}"
        authority="${authority#*://}"
        PROXY_SCHEME="$(printf '%s' "$scheme_raw" | tr '[:upper:]' '[:lower:]')"
    else
        PROXY_SCHEME="http"
    fi

    if [[ "$PROXY_SCHEME" == "https" ]]; then
        PROXY_SCHEME="http"
    fi
    if [[ "$PROXY_SCHEME" != "http" && "$PROXY_SCHEME" != "socks5" ]]; then
        echo "Unsupported proxy scheme '$PROXY_SCHEME'. Use http:// or socks5://." >&2
        exit 2
    fi

    # Split userinfo on LAST '@' FIRST so passwords containing '/' are preserved
    if [[ "$authority" == *"@"* ]]; then
        userinfo="${authority%@*}"
        hostport="${authority##*@}"
        if [[ "$userinfo" != *":"* ]]; then
            echo "Invalid proxy credentials in '$RAW_PROXY'. Expected user:password@host:port." >&2
            exit 2
        fi
        PROXY_USER="${userinfo%%:*}"
        PROXY_PASS="${userinfo#*:}"
        if [[ -z "$PROXY_USER" || -z "$PROXY_PASS" ]]; then
            echo "Both proxy username and password must be non-empty when '@' is specified." >&2
            exit 2
        fi
        if [[ "$PROXY_SCHEME" == "socks5" ]]; then
            local_ulen="$(LC_ALL=C printf '%s' "$PROXY_USER" | wc -c | tr -d '[:space:]')"
            local_plen="$(LC_ALL=C printf '%s' "$PROXY_PASS" | wc -c | tr -d '[:space:]')"
            if (( local_ulen > 255 || local_plen > 255 )); then
                echo "SOCKS5 username and password must each be 255 bytes or fewer." >&2
                exit 2
            fi
        fi
    else
        hostport="$authority"
    fi

    # Strip optional trailing path only from host:port (never from userinfo)
    hostport="${hostport%%/*}"

    if [[ "$hostport" == "["* ]]; then
        if [[ "$hostport" != *"]:"* ]]; then
            echo "Invalid IPv6 proxy host:port '$hostport'. Expected [addr]:port." >&2
            exit 2
        fi
        PROXY_HOST="${hostport%%]*}]"
        PROXY_PORT="${hostport##*]:}"
    else
        if [[ "$hostport" != *":"* ]]; then
            echo "Invalid proxy host:port '$hostport'. Expected host:port." >&2
            exit 2
        fi
        PROXY_HOST="${hostport%:*}"
        PROXY_PORT="${hostport##*:}"
        if [[ "$PROXY_HOST" == *:* ]]; then
            echo "Wrap IPv6 addresses in brackets, e.g. [::1]:1080 (got '$hostport')." >&2
            exit 2
        fi
    fi

    if [[ -z "$PROXY_HOST" || ! "$PROXY_PORT" =~ ^[0-9]+$ ]] || (( 10#$PROXY_PORT < 1 || 10#$PROXY_PORT > 65535 )); then
        echo "Invalid proxy host or port in '$RAW_PROXY'." >&2
        exit 2
    fi
    PROXY_PORT="$((10#$PROXY_PORT))"

    PROXY_MODE="$PROXY_SCHEME"
    if [[ -n "$PROXY_USER" && -n "$PROXY_PASS" ]]; then
        INI_PROXY_VALUE="${PROXY_SCHEME}://${PROXY_USER}:${PROXY_PASS}@${PROXY_HOST}:${PROXY_PORT}"
    else
        INI_PROXY_VALUE="${PROXY_SCHEME}://${PROXY_HOST}:${PROXY_PORT}"
    fi
fi

if [[ -z "$SIGNING_IDENTITY" ]]; then
    SIGNING_IDENTITY="$(pick_signing_identity)"
fi

mkdir -p "$ENTITLEMENTS_DIR" "$BACKUP_DIR" "$USER_DATA_DIR"

# Write mutable user config (drover.ini user-only 0600 + drover-prefs.conf)
printf '[drover]\nproxy = %s\n' "$INI_PROXY_VALUE" > "$SUPPORT_DIR/drover.ini"
chmod 600 "$SUPPORT_DIR/drover.ini"

PACKET_ENABLED=1
PACKET_LOWER="$(printf '%s' "$PACKET_ARG" | tr '[:upper:]' '[:lower:]')"
if [[ "$PACKET_LOWER" == "none" ]]; then
    PACKET_ENABLED=0
elif [[ -n "$PACKET_ARG" ]]; then
    if [[ ! -f "$PACKET_ARG" ]]; then
        echo "Custom packet file not found: $PACKET_ARG" >&2
        exit 1
    fi
    cp "$PACKET_ARG" "$SUPPORT_DIR/drover-packet.bin"
elif [[ ! -f "$SUPPORT_DIR/drover-packet.bin" ]]; then
    for default_pkt in \
        "$ROOT/Resources/drover-packet.bin" \
        "$ROOT/build/Discord Drover.app/Contents/Resources/drover-packet.bin" \
        "$HOME/Applications/Discord Drover.app/Contents/Resources/drover-packet.bin" \
        "/Applications/Discord Drover.app/Contents/Resources/drover-packet.bin"; do
        if [[ -f "$default_pkt" ]]; then
            cp "$default_pkt" "$SUPPORT_DIR/drover-packet.bin"
            break
        fi
    done
fi

printf 'packet_enabled=%d\ndebug=%d\n' "$PACKET_ENABLED" "$DEBUG_MODE" > "$SUPPORT_DIR/drover-prefs.conf"
write_drover_entitlements

has_drover_entitlement() {
    local target="$1"
    if [[ "$SIGNING_IDENTITY" != "-" ]]; then
        local info
        info="$(codesign -dv "$target" 2>&1 || true)"
        if printf '%s\n' "$info" | grep -Fq "Signature=adhoc"; then
            return 1
        fi
    fi
    codesign -d --entitlements - --xml "$target" 2>/dev/null \
        | grep -aFq "<key>com.apple.security.cs.allow-dyld-environment-variables</key>"
}

resign_downloaded_binaries_in_userdata() {
    local userdata_dir="$1"
    [[ -d "$userdata_dir" ]] || return 0

    local stamp_file="$userdata_dir/.drover-signing-id"
    local prev_identity
    prev_identity="$(cat "$stamp_file" 2>/dev/null || true)"
    local force_resign=0
    if [[ "$prev_identity" != "$SIGNING_IDENTITY" ]]; then
        force_resign=1
    fi

    local prune_cache=(
        \(
        -name "Cache" -o -name "Code Cache" -o -name "GPUCache"
        -o -name "DawnCache" -o -name "DawnWebGPUCache" -o -name "DawnGraphiteCache"
        -o -name "GrShaderCache" -o -name "ShaderCache" -o -name "IndexedDB"
        -o -name "Local Storage" -o -name "Session Storage" -o -name "Service Worker"
        -o -name "blob_storage" -o -name "WebStorage" -o -name "shared_proto_db"
        -o -name "Crashpad"
        \)
    )

    while IFS= read -r dl_app; do
        [[ -n "$dl_app" ]] || continue
        if [[ "$force_resign" -eq 0 ]] && has_drover_entitlement "$dl_app"; then
            continue
        fi
        local dl_exec
        dl_exec="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$dl_app/Contents/Info.plist" 2>/dev/null || basename "${dl_app%.app}")"
        echo "Re-signing downloaded app bundle in UserData: $dl_app"
        resign_bundle_inside_out "$dl_app" "$dl_exec" "$ENTITLEMENTS_FULL" "$ENTITLEMENTS_GPU"
    done < <(
        find "$userdata_dir" \
            \( -type d "${prune_cache[@]}" -prune \) -o \
            \( -type d -name "*.app" -prune -print \)
    )

    while IFS= read -r dl_bin; do
        [[ -n "$dl_bin" ]] || continue
        if file -b "$dl_bin" | grep -q "Mach-O"; then
            if [[ "$force_resign" -eq 0 ]] && has_drover_entitlement "$dl_bin"; then
                continue
            fi
            echo "Re-signing downloaded binary in UserData: $dl_bin"
            xattr -dr com.apple.quarantine "$dl_bin" 2>/dev/null || true
            sign_target "$dl_bin" 1 "$ENTITLEMENTS_FULL"
        fi
    done < <(
        find "$userdata_dir" \
            \( -type d \( -name "*.app" -o "${prune_cache[@]}" \) -prune \) -o \
            \( -type f ! -type l -perm +111 ! -name "*.dylib" ! -name "*.so" ! -name "*.node" -print \) \
            | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-
    )

    printf '%s' "$SIGNING_IDENTITY" > "$stamp_file"
}

# Fast path: if already installed with identical bundled shim, bundled launcher, conf, and valid signature, skip re-signing!
ALREADY_INSTALLED=0
if is_launcher_binary "$MAIN_EXEC" && [[ -x "$ORIG_EXEC" && -f "$INSTALL_DYLIB" && -f "$INSTALL_CONF" ]]; then
    ALREADY_INSTALLED=1
fi

SRC_SHIM_SHA="$(shasum -a 256 "$SHIM_PATH" | awk '{print $1}')"
SRC_LAUNCHER_SHA="$(shasum -a 256 "$LAUNCHER_PATH" | awk '{print $1}')"

NEED_PATCH=1
if [[ "$FORCE_REINSTALL" -eq 0 && "$ALREADY_INSTALLED" -eq 1 ]]; then
    rec_shim_sha="$(read_conf_value "$INSTALL_CONF" shim_sha256)"
    rec_launcher_sha="$(read_conf_value "$INSTALL_CONF" launcher_sha256)"
    cur_identity="$(read_conf_value "$INSTALL_CONF" signing_identity)"
    cur_config_dir="$(read_conf_value "$INSTALL_CONF" config_dir)"
    cur_profile_key="$(read_conf_value "$INSTALL_CONF" profile_key)"
    cur_install_format="$(read_conf_value "$INSTALL_CONF" install_format)"

    if [[ "$SRC_SHIM_SHA" == "$rec_shim_sha" \
        && "$SRC_LAUNCHER_SHA" == "$rec_launcher_sha" \
        && "$cur_identity" == "$SIGNING_IDENTITY" \
        && "$cur_config_dir" == "$SUPPORT_DIR" \
        && "$cur_profile_key" == "$CHANNEL_KEY" \
        && "$cur_install_format" == "$INSTALL_FORMAT" ]] \
        && codesign --verify --deep --strict "$SOURCE_APP" >/dev/null 2>&1; then
        NEED_PATCH=0
    fi
fi

if [[ "$NEED_PATCH" -eq 0 ]]; then
    echo "Updated settings in $SUPPORT_DIR (no re-signing needed)."
    echo "  App:     $SOURCE_APP"
    echo "  Mode:    $PROXY_MODE"
    echo "  Packet:  enabled=$PACKET_ENABLED"
    echo "  Debug:   $DEBUG_MODE"
else
    check_target_not_running
    if [[ ! -w "$SOURCE_APP" || ! -w "$SOURCE_APP/Contents/MacOS" ]]; then
        echo "Cannot modify $SOURCE_APP (bundle or Contents/MacOS is not writable). Run with sudo if it is root-owned." >&2
        exit 1
    fi

    WAS_STOCK=0
    PREV_BUNDLE_IDENTITY=""
    if [[ -f "$INSTALL_CONF" ]]; then
        PREV_BUNDLE_IDENTITY="$(read_conf_value "$INSTALL_CONF" signing_identity)"
    fi
    PREV_RECORDED_IDENTITY=""
    if [[ -f "$SIGNING_STATE_FILE" ]]; then
        PREV_RECORDED_IDENTITY="$(tr -d '[:space:]' < "$SIGNING_STATE_FILE" 2>/dev/null || true)"
    elif [[ -f "$USER_DATA_DIR/.drover-signing-id" ]]; then
        PREV_RECORDED_IDENTITY="$(tr -d '[:space:]' < "$USER_DATA_DIR/.drover-signing-id" 2>/dev/null || true)"
    fi

    if is_launcher_binary "$MAIN_EXEC"; then
        if [[ ! -x "$ORIG_EXEC" ]] || is_launcher_binary "$ORIG_EXEC"; then
            echo "Existing Drover install in $SOURCE_APP is incomplete ($ORIG_EXEC is missing or invalid)." >&2
            echo "Run 'drover-cli.sh uninstall' or reinstall Discord from https://discord.com/download first." >&2
            exit 1
        fi
    else
        WAS_STOCK=1
        # Stage stock backup atomically so a failed copy never deletes an existing good backup
        echo "Saving stock backup to $BACKUP_APP..."
        BACKUP_STAGE="$BACKUP_APP.staging.$$"
        BACKUP_OLD="$BACKUP_APP.old.$$"
        rm -rf "$BACKUP_STAGE" "$BACKUP_OLD"
        cp -cRp "$SOURCE_APP" "$BACKUP_STAGE" 2>/dev/null || ditto "$SOURCE_APP" "$BACKUP_STAGE"
        if [[ ! -d "$BACKUP_STAGE" ]]; then
            echo "Failed to create stock backup at $BACKUP_STAGE; aborting before modifying $SOURCE_APP." >&2
            exit 1
        fi
        if [[ -d "$BACKUP_APP" ]]; then
            mv "$BACKUP_APP" "$BACKUP_OLD"
        fi
        if ! mv "$BACKUP_STAGE" "$BACKUP_APP"; then
            if [[ -d "$BACKUP_OLD" ]]; then
                mv "$BACKUP_OLD" "$BACKUP_APP" 2>/dev/null || true
            fi
            rm -rf "$BACKUP_STAGE"
            echo "Failed to finalize stock backup at $BACKUP_APP; aborting before modifying $SOURCE_APP." >&2
            exit 1
        fi
        rm -rf "$BACKUP_OLD"
        mv "$MAIN_EXEC" "$ORIG_EXEC"
    fi

    echo "Installing Drover in-place into $SOURCE_APP ($ENGINE, signing identity: $SIGNING_IDENTITY)..."
    cp "$LAUNCHER_PATH" "$MAIN_EXEC"
    chmod 755 "$MAIN_EXEC" "$ORIG_EXEC"
    mkdir -p "$SOURCE_APP/Contents/Frameworks" "$SOURCE_APP/Contents/Resources"
    cp "$SHIM_PATH" "$INSTALL_DYLIB"
    chmod 755 "$INSTALL_DYLIB"

    # Write drover-install.conf BEFORE signing so _CodeSignature/CodeResources seals cleanly.
    # Store pre-sign SHA-256 of bundled shim and launcher so fast-path detection works even
    # after codesign embeds the signing identity and entitlements into the installed copies.
    printf 'install_format=%s\nprofile_key=%s\nsigning_identity=%s\nconfig_dir=%s\nshim_sha256=%s\nlauncher_sha256=%s\n' \
        "$INSTALL_FORMAT" "$CHANNEL_KEY" "$SIGNING_IDENTITY" "$SUPPORT_DIR" "$SRC_SHIM_SHA" "$SRC_LAUNCHER_SHA" > "$INSTALL_CONF"

    resign_bundle_inside_out "$SOURCE_APP" "$EXEC_NAME" "$ENTITLEMENTS_FULL" "$ENTITLEMENTS_GPU"
    codesign --verify --deep --strict "$SOURCE_APP"
    xattr -dr com.apple.quarantine "$SOURCE_APP" 2>/dev/null || true

    SHOULD_RESET_TCC=0
    if [[ -n "$PREV_BUNDLE_IDENTITY" ]]; then
        if [[ "$PREV_BUNDLE_IDENTITY" != "$SIGNING_IDENTITY" ]]; then
            SHOULD_RESET_TCC=1
        fi
    elif [[ "$WAS_STOCK" -eq 1 ]]; then
        if [[ "$SIGNING_IDENTITY" == "-" || "$PREV_RECORDED_IDENTITY" != "$SIGNING_IDENTITY" ]]; then
            SHOULD_RESET_TCC=1
        fi
    elif [[ "$PREV_RECORDED_IDENTITY" != "$SIGNING_IDENTITY" ]]; then
        SHOULD_RESET_TCC=1
    fi
    if [[ "$SHOULD_RESET_TCC" -eq 1 ]]; then
        reset_tcc_permissions "$BUNDLE_ID"
    fi
    mkdir -p "$SIGNING_STATE_DIR"
    printf '%s' "$SIGNING_IDENTITY" > "$SIGNING_STATE_FILE"

    resign_downloaded_binaries_in_userdata "$USER_DATA_DIR"

    # Clean up obsolete v1 Managed copy for this app if present (preserving UserData/)
    if [[ -d "$SUPPORT_DIR/Managed/$APP_NAME" ]]; then
        rm -rf "$SUPPORT_DIR/Managed/$APP_NAME" "$SUPPORT_DIR/Managed/$APP_NAME.drover-marker"
    fi

    echo "Installed Drover into $SOURCE_APP!"
    echo "  Engine:   $ENGINE"
    echo "  Mode:     $PROXY_MODE"
    echo "  Backup:   $BACKUP_APP"
    echo "  Open $APP_NAME normally from your Dock or Applications."
fi

if [[ "$OPEN_AFTER" -eq 1 ]]; then
    open "$SOURCE_APP"
fi
