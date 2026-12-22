#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SHIM="${1:?Usage: Scripts/test-shim.sh /path/to/libdrover.dylib}"

if [[ ! -f "$SHIM" ]]; then
    echo "Shim dylib not found at $SHIM" >&2
    exit 1
fi
SHIM="$(cd "$(dirname "$SHIM")" && pwd)/$(basename "$SHIM")"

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

echo "All Drover shim integration tests passed."
