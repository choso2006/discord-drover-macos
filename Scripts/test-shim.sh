#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SHIM="${1:?Usage: Scripts/test-shim.sh /path/to/libdrover.dylib [/path/to/drover-launcher]}"
LAUNCHER="${2:-}"

if [[ ! -f "$SHIM" ]]; then
    echo "Shim dylib not found at $SHIM" >&2
    exit 1
fi
SHIM="$(cd "$(dirname "$SHIM")" && pwd)/$(basename "$SHIM")"

if [[ -n "$LAUNCHER" ]]; then
    if [[ ! -f "$LAUNCHER" ]]; then
        echo "DroverLauncher binary not found at $LAUNCHER" >&2
        exit 1
    fi
    LAUNCHER="$(cd "$(dirname "$LAUNCHER")" && pwd)/$(basename "$LAUNCHER")"
fi

TEMP_ROOT="$(mktemp -d)"
HARNESS="$TEMP_ROOT/shim-harness"
CONFIG="$TEMP_ROOT/config"
TEST_INDEX=0

cleanup() {
    rm -rf "$TEMP_ROOT"
}
trap cleanup EXIT

mkdir -p "$CONFIG"
clang -std=c11 -Wall -Wextra -Werror \
    "$ROOT/Tests/ShimHarness/main.c" -o "$HARNESS" \
    -lpthread -framework CoreFoundation -framework CFNetwork -framework SystemConfiguration

run_test() {
    local label="$1"
    local mode="$2"
    shift 2
    TEST_INDEX=$((TEST_INDEX + 1))

    local env_args=(DROVER_CONFIG_DIR="$CONFIG" DROVER_DEBUG=1 DYLD_INSERT_LIBRARIES="$SHIM")
    local harness_args=("$mode")
    while [[ $# -gt 0 ]]; do
        if [[ "$1" == "--" ]]; then
            shift
            while [[ $# -gt 0 ]]; do
                harness_args+=("$1")
                shift
            done
            break
        fi
        env_args+=("$1")
        shift
    done

    local pid
    local log="$TEMP_ROOT/${TEST_INDEX}-${mode}.log"
    local details
    local status

    echo "Testing $label..."
    env "${env_args[@]}" "$HARNESS" "${harness_args[@]}" > "$log" 2>&1 &
    pid=$!

    for _ in {1..20}; do
        if ! kill -0 "$pid" 2>/dev/null; then
            set +e
            wait "$pid"
            status=$?
            set -e
            if [[ "$status" -eq 0 ]]; then
                cat "$log"
                return
            fi
            details="$(tail -c 1500 "$log" | tr '\n' ' ' | sed 's/::/--/g')"
            echo "::error title=Shim integration test failed::$label exited with status $status. $details"
            cat "$log" >&2
            exit 1
        fi
        sleep 1
    done

    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    details="$(tail -c 1500 "$log" | tr '\n' ' ' | sed 's/::/--/g')"
    echo "::error title=Shim integration test timed out::$label timed out after 20 seconds. $details"
    cat "$log" >&2
    exit 1
}

# 1. Direct-mode UDP suite (magic check, non-discovery passthrough, 50ms pause, fd reuse, sendmsg, connected send, hot-reload, AF_UNIX exclusion)
printf '[drover]\nproxy = \n' > "$CONFIG/drover.ini"
printf 'packet-test' > "$CONFIG/drover-packet.bin"
run_test "Direct-mode UDP suite" udp

# 2. Direct-mode UDP with DROVER_PACKET_PATH=NONE (skips packet file even though it exists in DROVER_CONFIG_DIR)
printf 'packet-should-be-skipped' > "$CONFIG/drover-packet.bin"
run_test "Direct-mode UDP with DROVER_PACKET_PATH=NONE" udp-no-packet DROVER_PACKET_PATH=NONE

# 3. Direct-mode UDP with DROVER_UDP_STRICT=0 (accepts any 74-byte UDP packet)
run_test "Direct-mode UDP with DROVER_UDP_STRICT=0" udp-nonstrict DROVER_PACKET_PATH=NONE DROVER_UDP_STRICT=0

# 4. HTTP proxy Basic Auth injection (no User-Agent, lowercase dedup, sendmsg/write/writev)
rm -f "$CONFIG/drover-packet.bin"
printf '[drover]\nproxy = http://user:pass@127.0.0.1:8080\n' > "$CONFIG/drover.ini"
run_test "HTTP proxy Basic Auth suite" http

# 5. macOS System Proxy API spoofing (HTTP mode)
run_test "macOS System Proxy API (HTTP)" sysproxy -- 127.0.0.1 8080

# 6. SOCKS5 CONNECT translation (IPv4+MSG_PEEK+partial recv, Domain, IPv6+recvmsg, 502, O_NONBLOCK, read/write, readv/writev, recvfrom, [::1]:443)
printf '[drover]\nproxy = socks5://127.0.0.1:1080\n' > "$CONFIG/drover.ini"
run_test "SOCKS5 CONNECT translation suite" socks5

# 7. macOS System Proxy API spoofing (SOCKS5 mode -> HTTP CONNECT endpoint for Rust/CFNetwork)
run_test "macOS System Proxy API (SOCKS5)" sysproxy -- 127.0.0.1 1080

# 8. SOCKS5 RFC 1929 username/password authentication
printf '[drover]\nproxy = socks5://user:pass@127.0.0.1:1080\n' > "$CONFIG/drover.ini"
run_test "SOCKS5 RFC 1929 authentication" socks5-auth

# 9. macOS System Proxy API passthrough (Direct mode)
printf '[drover]\nproxy = \n' > "$CONFIG/drover.ini"
run_test "macOS System Proxy API (Direct)" sysproxy -- direct

# 10. Phoenix child process spawn propagation + runtime auto-resign of downloaded UserData binary
USERDATA="$TEMP_ROOT/userdata"
MANAGED="$TEMP_ROOT/managed"
PHOENIX_DIR="$USERDATA/phoenix-1.0"
PHOENIX_CHILD="$PHOENIX_DIR/discord_media"
ENTITLEMENTS="$TEMP_ROOT/drover-full.plist"
mkdir -p "$PHOENIX_DIR" "$MANAGED"

cat > "$ENTITLEMENTS" <<'PLIST'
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

cp "$HARNESS" "$PHOENIX_CHILD"
chmod 755 "$PHOENIX_CHILD"
codesign --force --sign - --timestamp=none "$PHOENIX_CHILD"

printf '[drover]\nproxy = \n' > "$CONFIG/drover.ini"
printf 'phoenix-packet-ok' > "$CONFIG/drover-packet.bin"
run_test "Phoenix child spawn + auto-resign + env restore" phoenix-spawn \
    "DISCORD_USER_DATA_DIR=$USERDATA" \
    "DROVER_MANAGED_ROOT=$MANAGED" \
    "DROVER_SIGNING_IDENTITY=-" \
    "DROVER_ENTITLEMENTS_PATH=$ENTITLEMENTS" \
    -- "$PHOENIX_CHILD"

if ! codesign -d --entitlements - --xml "$PHOENIX_CHILD" 2>/dev/null \
    | grep -aFq "<key>com.apple.security.cs.allow-dyld-environment-variables</key>"; then
    echo "::error title=Phoenix child auto-resign verification failed::Spawned UserData binary is missing allow-dyld-environment-variables entitlement after drover_posix_spawn."
    exit 1
fi
echo "Verified spawned Phoenix child binary was re-signed with Drover entitlements."

# 11. In-place DroverLauncher end-to-end tests (Electron, Phoenix, log rotation, IPv6/special-char proxies, missing config_dir)
if [[ -n "$LAUNCHER" ]]; then
    prepare_mock_app() {
        local app_dir="$1"
        local profile_key="$2"
        local is_electron="$3"
        local conf_dir="$4"

        rm -rf "$app_dir"
        mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Frameworks" "$app_dir/Contents/Resources"
        if [[ "$is_electron" == "1" ]]; then
            mkdir -p "$app_dir/Contents/Frameworks/Electron Framework.framework"
        fi

        cp "$LAUNCHER" "$app_dir/Contents/MacOS/Discord"
        cp "$HARNESS" "$app_dir/Contents/MacOS/Discord_orig"
        cp "$SHIM" "$app_dir/Contents/Frameworks/libdrover.dylib"
        chmod 755 \
            "$app_dir/Contents/MacOS/Discord" \
            "$app_dir/Contents/MacOS/Discord_orig" \
            "$app_dir/Contents/Frameworks/libdrover.dylib"

        printf 'profile_key=%s\nsigning_identity=-\nconfig_dir=%s\n' \
            "$profile_key" "$conf_dir" > "$app_dir/Contents/Resources/drover-install.conf"

        codesign --force --sign - --timestamp=none "$app_dir/Contents/Frameworks/libdrover.dylib"
        codesign --force --sign - --timestamp=none --entitlements "$ENTITLEMENTS" \
            "$app_dir/Contents/MacOS/Discord_orig"
        codesign --force --sign - --timestamp=none --entitlements "$ENTITLEMENTS" \
            "$app_dir/Contents/MacOS/Discord"
    }

    invoke_mock_app() {
        local label="$1"
        local app_dir="$2"
        local probe_mode="$3"
        TEST_INDEX=$((TEST_INDEX + 1))
        local log="$TEMP_ROOT/${TEST_INDEX}-${probe_mode}.log"
        local pid status details

        echo "Testing $label..."
        env -i \
            HOME="$TEMP_ROOT/launcher-home" \
            PATH="/usr/bin:/bin" \
            no_proxy="localhost" \
            NO_PROXY="localhost" \
            "$app_dir/Contents/MacOS/Discord" "$probe_mode" > "$log" 2>&1 &
        pid=$!

        for _ in {1..20}; do
            if ! kill -0 "$pid" 2>/dev/null; then
                set +e
                wait "$pid"
                status=$?
                set -e
                if [[ "$status" -eq 0 ]]; then
                    cat "$log"
                    return
                fi
                details="$(tail -c 1500 "$log" | tr '\n' ' ' | sed 's/::/--/g')"
                echo "::error title=DroverLauncher E2E test failed::$label exited with status $status. $details"
                cat "$log" >&2
                exit 1
            fi
            sleep 1
        done

        kill -9 "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        details="$(tail -c 1500 "$log" | tr '\n' ' ' | sed 's/::/--/g')"
        echo "::error title=DroverLauncher E2E test timed out::$label timed out after 20 seconds. $details"
        cat "$log" >&2
        exit 1
    }

    mkdir -p "$TEMP_ROOT/launcher-home" "$CONFIG/Entitlements"
    cp "$ENTITLEMENTS" "$CONFIG/Entitlements/drover-full.plist"
    printf '[drover]\nproxy = http://user:pass@127.0.0.1:8080\n' > "$CONFIG/drover.ini"
    printf 'packet_enabled=1\ndebug=1\n' > "$CONFIG/drover-prefs.conf"
    printf 'launcher-pkt-ok' > "$CONFIG/drover-packet.bin"

    # Pre-seed drover-shim.log with 2.5 MiB (2,621,440 bytes) to prove >2 MiB rotation/truncation works!
    dd if=/dev/zero bs=65536 count=40 2>/dev/null | tr '\0' 'X' > "$CONFIG/drover-shim.log"

    prepare_mock_app "$TEMP_ROOT/MockElectron.app" "MockElectron" "1" "$CONFIG"
    invoke_mock_app \
        "DroverLauncher E2E (Mock Electron bundle + >2 MiB log rotation)" \
        "$TEMP_ROOT/MockElectron.app" \
        "launcher-probe"

    ROTATED_SIZE="$(stat -f '%z' "$CONFIG/drover-shim.log" 2>/dev/null || echo 0)"
    if (( ROTATED_SIZE <= 0 || ROTATED_SIZE >= 2097152 )) || ! grep -Fq '[drover] loaded' "$CONFIG/drover-shim.log"; then
        echo "::error title=DROVER_LOG_FILE rotation failed::Expected rotated drover-shim.log size in (0, 2097152) containing '[drover] loaded', got size=$ROTATED_SIZE."
        exit 1
    fi
    echo "Verified drover-shim.log rotated from 2.5 MiB down to ${ROTATED_SIZE} bytes and contains '[drover] loaded'."

    prepare_mock_app "$TEMP_ROOT/MockPhoenix.app" "MockPhoenix" "0" "$CONFIG"
    invoke_mock_app \
        "DroverLauncher E2E (Mock Phoenix/Native bundle, clean env)" \
        "$TEMP_ROOT/MockPhoenix.app" \
        "launcher-probe-phoenix"

    # IPv6 bracketed SOCKS5 proxy + special-char password
    printf '[drover]\nproxy = socks5://user:p@ss:w%%rd /1@[::1]:1080\n' > "$CONFIG/drover.ini"
    invoke_mock_app \
        "DroverLauncher E2E (SOCKS5 IPv6 + special-char password)" \
        "$TEMP_ROOT/MockElectron.app" \
        "launcher-probe-socks5-ipv6"

    # IPv6 bracketed HTTP proxy + special-char username & password (percent-encoding check)
    printf '[drover]\nproxy = http://u@c:p@ss:w%% 1/2@[::1]:8080\n' > "$CONFIG/drover.ini"
    invoke_mock_app \
        "DroverLauncher E2E (HTTP IPv6 + special-char credentials)" \
        "$TEMP_ROOT/MockElectron.app" \
        "launcher-probe-http-ipv6"

    # Deleted / missing config_dir recovery probe (must recreate UserData/<profile_key> and launch Direct mode)
    MISSING_CFG="$TEMP_ROOT/deleted-config-dir"
    rm -rf "$MISSING_CFG"
    prepare_mock_app "$TEMP_ROOT/MockMissingCfg.app" "MockMissingCfg" "1" "$MISSING_CFG"
    invoke_mock_app \
        "DroverLauncher E2E (missing config_dir recovery -> Direct mode)" \
        "$TEMP_ROOT/MockMissingCfg.app" \
        "launcher-probe-missing-config"
fi

echo "All Drover shim and launcher integration tests passed."
