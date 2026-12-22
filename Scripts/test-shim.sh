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

cleanup() {
    rm -rf "$TEMP_ROOT"
}
trap cleanup EXIT

mkdir -p "$CONFIG"
clang -std=c11 -Wall -Wextra -Werror \
    "$ROOT/Tests/ShimHarness/main.c" -o "$HARNESS" -lpthread

run_test() {
    local label="$1"
    local mode="$2"
    shift 2
    local pid
    local log="$TEMP_ROOT/$mode.log"
    local details
    local status

    echo "Testing $label..."
    env DROVER_CONFIG_DIR="$CONFIG" DROVER_DEBUG=1 DYLD_INSERT_LIBRARIES="$SHIM" ${@+"$@"} \
        "$HARNESS" "$mode" > "$log" 2>&1 &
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

# 1. Direct-mode UDP suite (magic check, non-discovery passthrough, 50ms pause, fd reuse, sendmsg, hot-reload, AF_UNIX exclusion)
printf '[drover]\nproxy = \n' > "$CONFIG/drover.ini"
printf 'packet-test' > "$CONFIG/drover-packet.bin"
run_test "Direct-mode UDP suite" udp

# 2. Direct-mode UDP with DROVER_PACKET_PATH=NONE (skips packet file even though it exists in DROVER_CONFIG_DIR)
printf 'packet-should-be-skipped' > "$CONFIG/drover-packet.bin"
run_test "Direct-mode UDP with DROVER_PACKET_PATH=NONE" udp-no-packet DROVER_PACKET_PATH=NONE

# 3. Direct-mode UDP with DROVER_UDP_STRICT=0 (accepts any 74-byte UDP packet)
run_test "Direct-mode UDP with DROVER_UDP_STRICT=0" udp-nonstrict DROVER_PACKET_PATH=NONE DROVER_UDP_STRICT=0

# 4. HTTP proxy Basic Auth injection (no User-Agent, lowercase dedup, sendmsg scattered iovecs)
rm -f "$CONFIG/drover-packet.bin"
printf '[drover]\nproxy = http://user:pass@127.0.0.1:8080\n' > "$CONFIG/drover.ini"
run_test "HTTP proxy Basic Auth suite" http

# 5. SOCKS5 CONNECT translation (IPv4+MSG_PEEK+partial recv, Domain, IPv6+recvmsg, 502 error, O_NONBLOCK)
printf '[drover]\nproxy = socks5://127.0.0.1:1080\n' > "$CONFIG/drover.ini"
run_test "SOCKS5 CONNECT translation suite" socks5

# 6. SOCKS5 RFC 1929 username/password authentication
printf '[drover]\nproxy = socks5://user:pass@127.0.0.1:1080\n' > "$CONFIG/drover.ini"
run_test "SOCKS5 RFC 1929 authentication" socks5-auth

echo "All Drover shim integration tests passed."
