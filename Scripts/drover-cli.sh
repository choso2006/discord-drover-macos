#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SUPPORT_DIR="${DROVER_CONFIG_DIR:-$HOME/Library/Application Support/Discord Drover}"
CHANNEL="stable"
RAW_PROXY=""
PACKET_ARG=""
SHIM_PATH=""
SIGNING_IDENTITY="${SIGNING_IDENTITY:-}"
DEBUG_MODE=0
DISABLE_GPU=0
FORCE_REBUILD=0
FOREGROUND=0

usage() {
    cat <<'EOF'
Usage: Scripts/drover-cli.sh [options]

CLI launcher for Discord Drover on macOS (Direct, HTTP, or SOCKS5 mode).
Leaves stock Discord in /Applications untouched and runs a managed signed copy
under ~/Library/Application Support/Discord Drover/Managed/.

Options:
  --proxy <url>        Proxy URL or "direct" (default: direct)
                       Examples:
                         --proxy direct
                         --proxy http://127.0.0.1:8080
                         --proxy http://user:pass@127.0.0.1:8080
                         --proxy socks5://127.0.0.1:1080
                         --proxy socks5://user:pass@127.0.0.1:1080
  --channel <name>     Discord channel: stable (default), canary, or ptb
  --packet <path|none> Path to custom drover-packet.bin, or "none" to disable
  --shim <path>        Explicit path to libdrover.dylib
  --identity <id>      Codesign identity hash/name, or "-" for ad-hoc
  --debug              Enable DROVER_DEBUG=1 lifecycle logging
  --disable-gpu        Launch Discord with --disable-gpu (blank window workaround)
  --rebuild            Force rebuilding the managed Discord copy
  --foreground         Stay attached to Discord instead of launching in background
  -h, --help           Show this help message
EOF
}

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
        --packet)
            PACKET_ARG="${2:?Missing value for --packet}"
            shift 2
            ;;
        --shim)
            SHIM_PATH="${2:?Missing value for --shim}"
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
        --disable-gpu)
            DISABLE_GPU=1
            shift
            ;;
        --rebuild)
            FORCE_REBUILD=1
            shift
            ;;
        --foreground)
            FOREGROUND=1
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

case "$CHANNEL" in
    stable|Stable|discord|Discord)
        CHANNEL_KEY="Discord"
        APP_NAME="Discord.app"
        EXEC_NAME="Discord"
        ;;
    canary|Canary)
        CHANNEL_KEY="DiscordCanary"
        APP_NAME="Discord Canary.app"
        EXEC_NAME="Discord Canary"
        ;;
    ptb|PTB)
        CHANNEL_KEY="DiscordPTB"
        APP_NAME="Discord PTB.app"
        EXEC_NAME="Discord PTB"
        ;;
    *)
        echo "Unsupported channel '$CHANNEL'. Use stable, canary, or ptb." >&2
        exit 2
        ;;
esac

# Locate stock Discord installation
SOURCE_APP=""
for candidate in "/Applications/$APP_NAME" "$HOME/Applications/$APP_NAME"; do
    if [[ -d "$candidate" ]]; then
        SOURCE_APP="$candidate"
        break
    fi
done
if [[ -z "$SOURCE_APP" ]]; then
    echo "Could not find $APP_NAME in /Applications or ~/Applications." >&2
    echo "Install Discord from https://discord.com/download first." >&2
    exit 1
fi

# Locate libdrover.dylib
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
if [[ -z "$SHIM_PATH" || ! -f "$SHIM_PATH" ]]; then
    echo "libdrover.dylib not found; building Discord Drover first..."
    SKIP_TESTS=1 bash "$ROOT/Scripts/build-app.sh"
    SHIM_PATH="$ROOT/build/Discord Drover.app/Contents/Resources/libdrover.dylib"
fi

# Percent-encode a string for http_proxy / https_proxy credentials (RFC 3986 unreserved kept raw)
url_encode() {
    local LC_ALL=C
    local input="$1"
    local i ch hex
    for (( i = 0; i < ${#input}; i++ )); do
        ch="${input:i:1}"
        case "$ch" in
            [a-zA-Z0-9._~-]) printf '%s' "$ch" ;;
            *)
                printf -v hex '%%%02X' "'$ch"
                printf '%s' "$hex"
                ;;
        esac
    done
}

# Parse proxy URL (Direct, HTTP, SOCKS5; handles IPv6 [::1]:port and passwords with : or @)
PROXY_MODE="direct"
PROXY_SCHEME=""
PROXY_HOST=""
PROXY_PORT=""
PROXY_USER=""
PROXY_PASS=""
INI_PROXY_VALUE=""
ENV_PROXY_URL=""
CHROME_PROXY_ARG=""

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

    CHROME_PROXY_ARG="--proxy-server=${PROXY_SCHEME}://${PROXY_HOST}:${PROXY_PORT}"
    if [[ "$PROXY_SCHEME" == "http" ]]; then
        if [[ -n "$PROXY_USER" && -n "$PROXY_PASS" ]]; then
            ENC_USER="$(url_encode "$PROXY_USER")"
            ENC_PASS="$(url_encode "$PROXY_PASS")"
            ENV_PROXY_URL="http://${ENC_USER}:${ENC_PASS}@${PROXY_HOST}:${PROXY_PORT}"
        else
            ENV_PROXY_URL="http://${PROXY_HOST}:${PROXY_PORT}"
        fi
    else
        # SOCKS5: point child HTTP proxy-aware tools at the SOCKS5 endpoint via http:// so
        # DroverShim intercepts CONNECT and translates it to SOCKS5 (with optional RFC 1929 auth).
        ENV_PROXY_URL="http://${PROXY_HOST}:${PROXY_PORT}"
    fi
fi

# Discover signing identity if not explicitly set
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
        echo "macOS 26+ may block ad-hoc signed copies of Discord." >&2
        echo "Open Discord Drover.app -> Advanced & Troubleshooting -> Create Local Certificate, or pass --identity." >&2
    fi
    printf '%s' "-"
}

if [[ -z "$SIGNING_IDENTITY" ]]; then
    SIGNING_IDENTITY="$(pick_signing_identity)"
fi

mkdir -p "$SUPPORT_DIR/Managed" "$SUPPORT_DIR/UserData/$CHANNEL_KEY" "$SUPPORT_DIR/Entitlements"

# Write drover.ini
printf '[drover]\nproxy = %s\n' "$INI_PROXY_VALUE" > "$SUPPORT_DIR/drover.ini"

# Configure drover-packet.bin
PACKET_ENV_VALUE=""
PACKET_LOWER="$(printf '%s' "$PACKET_ARG" | tr '[:upper:]' '[:lower:]')"
if [[ "$PACKET_LOWER" == "none" ]]; then
    PACKET_ENV_VALUE="NONE"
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

# Install and sign libdrover.dylib with the exact same identity as managed Discord
INSTALLED_SHIM="$SUPPORT_DIR/libdrover.dylib"
SHIM_HASH="$(shasum -a 256 "$SHIM_PATH" | awk '{print $1}')"
cp "$SHIM_PATH" "$INSTALLED_SHIM"
xattr -cr "$INSTALLED_SHIM" 2>/dev/null || true

ENTITLEMENTS_FULL="$SUPPORT_DIR/Entitlements/drover-full.plist"
ENTITLEMENTS_GPU="$SUPPORT_DIR/Entitlements/drover-gpu.plist"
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

sign_target "$INSTALLED_SHIM" 0 ""

# Read actual CFBundleExecutable from Info.plist (fallback to channel default)
PLIST_EXEC="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$SOURCE_APP/Contents/Info.plist" 2>/dev/null || true)"
if [[ -n "$PLIST_EXEC" ]]; then
    EXEC_NAME="$PLIST_EXEC"
fi

# Compute rebuild marker (shared path with GUI so GUI and CLI stay in sync)
MANAGED_APP="$SUPPORT_DIR/Managed/$APP_NAME"
MARKER_FILE="$SUPPORT_DIR/Managed/$APP_NAME.drover-marker"
SRC_SHORT_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SOURCE_APP/Contents/Info.plist" 2>/dev/null || echo unknown)"
SRC_BUILD_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$SOURCE_APP/Contents/Info.plist" 2>/dev/null || echo unknown)"
SRC_MTIME="$(stat -f '%m' "$SOURCE_APP/Contents/MacOS/$EXEC_NAME" 2>/dev/null || echo 0)"
EXPECTED_MARKER="drover-cli-v1|${SOURCE_APP}|${SRC_SHORT_VER}|${SRC_BUILD_VER}|${SRC_MTIME}|${SIGNING_IDENTITY}|${SHIM_HASH}"
CURRENT_MARKER="$(cat "$MARKER_FILE" 2>/dev/null || true)"

if [[ "$FORCE_REBUILD" -eq 1 || "$CURRENT_MARKER" != "$EXPECTED_MARKER" || ! -x "$MANAGED_APP/Contents/MacOS/$EXEC_NAME" ]]; then
    echo "Preparing managed copy of $APP_NAME (signing identity: $SIGNING_IDENTITY)..."
    rm -f "$MARKER_FILE"
    rm -rf "$MANAGED_APP"
    ditto "$SOURCE_APP" "$MANAGED_APP"
    xattr -cr "$MANAGED_APP" 2>/dev/null || true

    while IFS= read -r lib; do
        [[ -n "$lib" ]] || continue
        sign_target "$lib" 0 ""
    done < <(
        find "$MANAGED_APP/Contents" -type f ! -type l \( -name "*.dylib" -o -name "*.so" -o -name "*.node" \) \
            | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-
    )

    while IFS= read -r helper_bin; do
        [[ -n "$helper_bin" ]] || continue
        if is_main_framework_binary "$helper_bin"; then
            continue
        fi
        if file -b "$helper_bin" | grep -q "Mach-O"; then
            sign_target "$helper_bin" 1 ""
        fi
    done < <(
        find "$MANAGED_APP/Contents/Frameworks" -type f ! -type l -perm +111 \
            ! -name "*.dylib" ! -name "*.so" ! -name "*.node" \
            ! -path "*.app/Contents/MacOS/*" \
            | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-
    )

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
        find "$MANAGED_APP/Contents/Frameworks" -type d \( -name "*.framework" -o -name "*.app" \) \
            | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-
    )

    sign_target "$MANAGED_APP" 1 "$ENTITLEMENTS_FULL"
    printf '%s' "$EXPECTED_MARKER" > "$MARKER_FILE"
fi

xattr -dr com.apple.quarantine "$MANAGED_APP" 2>/dev/null || true

USER_DATA_DIR="$SUPPORT_DIR/UserData/$CHANNEL_KEY"
LAUNCH_LOG="$SUPPORT_DIR/discord-launch.log"

ENV_CMD=(env)

if [[ -n "$PACKET_ENV_VALUE" ]]; then
    ENV_CMD+=("DROVER_PACKET_PATH=$PACKET_ENV_VALUE")
else
    ENV_CMD+=(-u DROVER_PACKET_PATH)
fi

if [[ "$DEBUG_MODE" -eq 1 ]]; then
    ENV_CMD+=("DROVER_DEBUG=1")
else
    ENV_CMD+=(-u DROVER_DEBUG)
fi

DISCORD_ARGS=("--user-data-dir=$USER_DATA_DIR")
if [[ "$PROXY_MODE" == "direct" ]]; then
    ENV_CMD+=(-u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY)
else
    ENV_CMD+=(
        -u no_proxy -u NO_PROXY
        "http_proxy=$ENV_PROXY_URL"
        "https_proxy=$ENV_PROXY_URL"
        "HTTP_PROXY=$ENV_PROXY_URL"
        "HTTPS_PROXY=$ENV_PROXY_URL"
    )
    DISCORD_ARGS+=("$CHROME_PROXY_ARG")
fi

ENV_CMD+=(
    "DYLD_INSERT_LIBRARIES=$INSTALLED_SHIM"
    "DROVER_CONFIG_DIR=$SUPPORT_DIR"
    "DISCORD_USER_DATA_DIR=$USER_DATA_DIR"
)

if [[ "$DISABLE_GPU" -eq 1 ]]; then
    DISCORD_ARGS+=(--disable-gpu)
fi

echo "Launching $APP_NAME via Drover CLI..."
echo "  Mode:       $PROXY_MODE"
echo "  Managed:    $MANAGED_APP"
echo "  User data:  $USER_DATA_DIR"
echo "  Log file:   $LAUNCH_LOG"

if [[ "$FOREGROUND" -eq 1 ]]; then
    exec "${ENV_CMD[@]}" \
        "$MANAGED_APP/Contents/MacOS/$EXEC_NAME" "${DISCORD_ARGS[@]}"
else
    "${ENV_CMD[@]}" \
        "$MANAGED_APP/Contents/MacOS/$EXEC_NAME" "${DISCORD_ARGS[@]}" > "$LAUNCH_LOG" 2>&1 &
    PID=$!
    echo "Started Discord (PID $PID)."
fi
