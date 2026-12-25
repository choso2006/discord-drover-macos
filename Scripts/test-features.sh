#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_BINARY="${1:-$ROOT/build/Discord Drover.app/Contents/MacOS/DiscordDrover}"
SHIM_PATH="${2:-$ROOT/build/Discord Drover.app/Contents/Resources/libdrover.dylib}"
LAUNCHER_PATH="${3:-$ROOT/build/Discord Drover.app/Contents/Resources/drover-launcher}"
PACKET_PATH="${4:-$ROOT/build/Discord Drover.app/Contents/Resources/drover-packet.bin}"

require_file() {
    local label="$1"
    local path="$2"
    if [[ ! -f "$path" ]]; then
        echo "::error title=Missing build artifact::$label not found at $path" >&2
        exit 1
    fi
}

require_file "DiscordDrover binary" "$APP_BINARY"
require_file "libdrover.dylib" "$SHIM_PATH"
require_file "drover-launcher" "$LAUNCHER_PATH"
require_file "drover-packet.bin" "$PACKET_PATH"

if [[ ! -x "$APP_BINARY" ]]; then
    echo "::error title=Invalid build artifact::DiscordDrover binary is not executable at $APP_BINARY" >&2
    exit 1
fi

APP_BINARY="$(cd "$(dirname "$APP_BINARY")" && pwd)/$(basename "$APP_BINARY")"
SHIM_PATH="$(cd "$(dirname "$SHIM_PATH")" && pwd)/$(basename "$SHIM_PATH")"
LAUNCHER_PATH="$(cd "$(dirname "$LAUNCHER_PATH")" && pwd)/$(basename "$LAUNCHER_PATH")"
PACKET_PATH="$(cd "$(dirname "$PACKET_PATH")" && pwd)/$(basename "$PACKET_PATH")"

TEMP_ROOT="$(mktemp -d)"
SERVER_PID=""
TEST_INDEX=0
TEMP_KEYCHAIN=""
KEYCHAIN_MODIFIED=0
ORIG_KEYCHAINS=()

cleanup() {
    if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    if [[ "$KEYCHAIN_MODIFIED" -eq 1 ]]; then
        if [[ "${#ORIG_KEYCHAINS[@]}" -gt 0 ]]; then
            security list-keychains -d user -s "${ORIG_KEYCHAINS[@]}" 2>/dev/null || true
        else
            security list-keychains -d user -s 2>/dev/null || true
        fi
    fi
    if [[ -n "$TEMP_KEYCHAIN" && -f "$TEMP_KEYCHAIN" ]]; then
        security delete-keychain "$TEMP_KEYCHAIN" 2>/dev/null || true
    fi
    rm -rf "$TEMP_ROOT"
}
trap cleanup EXIT

TEST_USER="droveruser"
GOOD_PASS="Dr0v3r_Good#Pass!2026"
BAD_PASS="Sup3r_S3cr3t_Wrong#Pass!9999"
GOOD_B64="$(printf '%s:%s' "$TEST_USER" "$GOOD_PASS" | base64 | tr -d '\r\n')"
BAD_B64="$(printf '%s:%s' "$TEST_USER" "$BAD_PASS" | base64 | tr -d '\r\n')"

PORTS_FILE="$TEMP_ROOT/ports.json"
UDP_STATS_FILE="$TEMP_ROOT/udp_stats.json"
SERVER_LOG="$TEMP_ROOT/mock_servers.log"
SERVER_SCRIPT="$TEMP_ROOT/mock_servers.py"

cat > "$SERVER_SCRIPT" <<'PY'
import base64
import json
import os
import socket
import struct
import sys
import threading
import time

packet_path, ports_file, udp_stats_file, expected_user, expected_pass = sys.argv[1:6]
with open(packet_path, "rb") as f:
    EXPECTED_PACKET = f.read()

EXPECTED_AUTH_B64 = base64.b64encode(
    f"{expected_user}:{expected_pass}".encode("utf-8")
).decode("ascii")

STUN_MAGIC = b"\x21\x12\xa4\x42"

udp_lock = threading.Lock()
udp_stats = {
    "verified_sequences": 0,
    "mismatched_sequences": 0,
    "last_lengths": [],
}


def write_udp_stats():
    tmp = udp_stats_file + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(udp_stats, f)
    os.replace(tmp, udp_stats_file)


def recv_exact(conn, count):
    buf = bytearray()
    while len(buf) < count:
        chunk = conn.recv(count - len(buf))
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


def start_tcp_listener():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(32)
    port = srv.getsockname()[1]

    def loop():
        while True:
            try:
                conn, _ = srv.accept()
            except OSError:
                break
            try:
                conn.settimeout(0.5)
                conn.close()
            except OSError:
                pass

    threading.Thread(target=loop, daemon=True).start()
    return port


def start_http_proxy(require_auth):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(32)
    port = srv.getsockname()[1]

    def handle(conn):
        try:
            conn.settimeout(5.0)
            raw = b""
            while b"\r\n\r\n" not in raw and len(raw) < 16384:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                raw += chunk

            text = raw.decode("utf-8", errors="replace")
            lines = text.split("\r\n")
            if not lines or not lines[0].upper().startswith("CONNECT "):
                conn.sendall(b"HTTP/1.1 400 Bad Request\r\n\r\n")
                return

            if require_auth:
                auth_header = None
                for line in lines[1:]:
                    if ":" in line:
                        k, v = line.split(":", 1)
                        if k.strip().lower() == "proxy-authorization":
                            auth_header = v.strip()
                            break
                expected_value = f"Basic {EXPECTED_AUTH_B64}"
                if auth_header != expected_value:
                    conn.sendall(
                        b"HTTP/1.1 407 Proxy Authentication Required\r\n"
                        b'Proxy-Authenticate: Basic realm="DroverTest"\r\n'
                        b"Content-Length: 0\r\n\r\n"
                    )
                    return

            conn.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        except OSError:
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def loop():
        while True:
            try:
                conn, _ = srv.accept()
            except OSError:
                break
            threading.Thread(target=handle, args=(conn,), daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()
    return port


def start_socks5_proxy(require_auth):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(32)
    port = srv.getsockname()[1]

    def handle(conn):
        try:
            conn.settimeout(5.0)
            hdr = recv_exact(conn, 2)
            if not hdr or hdr[0] != 0x05:
                return
            nmethods = hdr[1]
            methods = recv_exact(conn, nmethods)
            if methods is None:
                return

            if require_auth:
                if 0x02 not in methods:
                    conn.sendall(b"\x05\xff")
                    return
                conn.sendall(b"\x05\x02")

                auth_hdr = recv_exact(conn, 2)
                if not auth_hdr or auth_hdr[0] != 0x01:
                    conn.sendall(b"\x01\x01")
                    return
                ulen = auth_hdr[1]
                user_bytes = recv_exact(conn, ulen)
                plen_raw = recv_exact(conn, 1)
                if user_bytes is None or plen_raw is None:
                    conn.sendall(b"\x01\x01")
                    return
                plen = plen_raw[0]
                pass_bytes = recv_exact(conn, plen)
                if pass_bytes is None:
                    conn.sendall(b"\x01\x01")
                    return

                if (
                    user_bytes.decode("utf-8", errors="strict") == expected_user
                    and pass_bytes.decode("utf-8", errors="strict") == expected_pass
                ):
                    conn.sendall(b"\x01\x00")
                else:
                    conn.sendall(b"\x01\x01")
                    return
            else:
                if 0x00 not in methods:
                    conn.sendall(b"\x05\xff")
                    return
                conn.sendall(b"\x05\x00")

            req_hdr = recv_exact(conn, 4)
            if not req_hdr or req_hdr[0] != 0x05 or req_hdr[1] != 0x01:
                conn.sendall(b"\x05\x07\x00\x01\x00\x00\x00\x00\x00\x00")
                return
            atyp = req_hdr[3]
            if atyp == 0x01:
                if recv_exact(conn, 4) is None:
                    return
            elif atyp == 0x03:
                dlen = recv_exact(conn, 1)
                if dlen is None or recv_exact(conn, dlen[0]) is None:
                    return
            elif atyp == 0x04:
                if recv_exact(conn, 16) is None:
                    return
            else:
                conn.sendall(b"\x05\x08\x00\x01\x00\x00\x00\x00\x00\x00")
                return

            port_bytes = recv_exact(conn, 2)
            if port_bytes is None:
                return
            dst_port = struct.unpack("!H", port_bytes)[0]
            conn.sendall(
                b"\x05\x00\x00\x01\x7f\x00\x00\x01" + struct.pack("!H", dst_port)
            )
        except (OSError, UnicodeDecodeError):
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def loop():
        while True:
            try:
                conn, _ = srv.accept()
            except OSError:
                break
            threading.Thread(target=handle, args=(conn,), daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()
    return port


def start_udp_stun_server():
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    write_udp_stats()

    client_history = {}

    def loop():
        while True:
            try:
                data, addr = sock.recvfrom(65535)
            except OSError:
                break

            is_stun_req = (
                len(data) == 20
                and data[0:4] == b"\x00\x01\x00\x00"
                and data[4:8] == STUN_MAGIC
            )
            if is_stun_req:
                hist = client_history.pop(addr, [])
                expected = [EXPECTED_PACKET, b"\x00", b"\x01"]
                with udp_lock:
                    udp_stats["last_lengths"] = [len(x) for x in hist]
                    if hist == expected:
                        udp_stats["verified_sequences"] += 1
                        write_udp_stats()
                        tx_id = data[8:20]
                        response = b"\x01\x01\x00\x00" + STUN_MAGIC + tx_id
                        try:
                            sock.sendto(response, addr)
                        except OSError:
                            pass
                    else:
                        udp_stats["mismatched_sequences"] += 1
                        write_udp_stats()
            else:
                hist = client_history.setdefault(addr, [])
                hist.append(data)
                if len(hist) > 8:
                    del hist[:-8]

    threading.Thread(target=loop, daemon=True).start()
    return port


ports = {
    "tcp": start_tcp_listener(),
    "http_noauth": start_http_proxy(require_auth=False),
    "http_auth": start_http_proxy(require_auth=True),
    "socks5_noauth": start_socks5_proxy(require_auth=False),
    "socks5_auth": start_socks5_proxy(require_auth=True),
    "udp_stun": start_udp_stun_server(),
}

tmp_ports = ports_file + ".tmp"
with open(tmp_ports, "w", encoding="utf-8") as f:
    json.dump(ports, f)
os.replace(tmp_ports, ports_file)

while True:
    time.sleep(1.0)
PY

echo "Starting local loopback TCP/HTTP/SOCKS5/UDP-STUN mock servers..."
python3 "$SERVER_SCRIPT" "$PACKET_PATH" "$PORTS_FILE" "$UDP_STATS_FILE" "$TEST_USER" "$GOOD_PASS" > "$SERVER_LOG" 2>&1 &
SERVER_PID=$!

for _ in {1..50}; do
    if [[ -f "$PORTS_FILE" ]]; then
        break
    fi
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
        echo "::error title=Feature test harness failed::Mock server exited prematurely." >&2
        cat "$SERVER_LOG" >&2
        exit 1
    fi
    sleep 0.1
done

if [[ ! -f "$PORTS_FILE" ]]; then
    echo "::error title=Feature test harness timed out::Mock servers did not report ports." >&2
    cat "$SERVER_LOG" >&2
    exit 1
fi

read_port() {
    python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$PORTS_FILE" "$1"
}

TCP_PORT="$(read_port tcp)"
HTTP_NOAUTH_PORT="$(read_port http_noauth)"
HTTP_AUTH_PORT="$(read_port http_auth)"
SOCKS5_NOAUTH_PORT="$(read_port socks5_noauth)"
SOCKS5_AUTH_PORT="$(read_port socks5_auth)"
UDP_STUN_PORT="$(read_port udp_stun)"

echo "Mock servers ready: tcp=$TCP_PORT http=$HTTP_NOAUTH_PORT http-auth=$HTTP_AUTH_PORT socks5=$SOCKS5_NOAUTH_PORT socks5-auth=$SOCKS5_AUTH_PORT udp-stun=$UDP_STUN_PORT"

run_conn_test() {
    local label="$1"
    local expected_exit="$2"
    local expected_overall="$3"
    local expected_tcp_kind="$4"
    local expected_udp_kind="$5"
    local expected_detail_substr="$6"
    local forbidden_secret="$7"
    local forbidden_b64="$8"
    shift 8

    TEST_INDEX=$((TEST_INDEX + 1))
    local out_log="$TEMP_ROOT/conn-${TEST_INDEX}.out"
    local err_log="$TEMP_ROOT/conn-${TEST_INDEX}.err"
    local pid status details

    echo "Testing Feature 2: $label..."
    "$APP_BINARY" --test-connection "$@" > "$out_log" 2> "$err_log" &
    pid=$!

    status=""
    for _ in {1..15}; do
        if ! kill -0 "$pid" 2>/dev/null; then
            set +e
            wait "$pid"
            status=$?
            set -e
            break
        fi
        sleep 1
    done

    if [[ -z "$status" ]]; then
        kill -9 "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        echo "::error title=Feature 2 test timed out::$label timed out after 15 seconds." >&2
        cat "$out_log" "$err_log" >&2 || true
        exit 1
    fi

    if [[ "$status" -ne "$expected_exit" ]]; then
        details="$(cat "$out_log" "$err_log" | tail -c 1500 | tr '\n' ' ' | sed 's/::/--/g')"
        echo "::error title=Feature 2 test failed::$label exited with $status (expected $expected_exit). $details" >&2
        cat "$out_log" "$err_log" >&2
        exit 1
    fi

    if [[ -n "$forbidden_secret" ]]; then
        if grep -Fq "$forbidden_secret" "$out_log" "$err_log"; then
            echo "::error title=Proxy password leaked::$label printed raw proxy password in stdout/stderr!" >&2
            exit 1
        fi
    fi
    if [[ -n "$forbidden_b64" ]]; then
        if grep -Fq "$forbidden_b64" "$out_log" "$err_log"; then
            echo "::error title=Proxy credentials leaked::$label printed base64 proxy credentials in stdout/stderr!" >&2
            exit 1
        fi
    fi

    python3 - "$out_log" "$label" "$expected_overall" "$expected_tcp_kind" "$expected_udp_kind" "$expected_detail_substr" <<'PY'
import json, sys

out_path, label, exp_overall, exp_tcp, exp_udp, exp_substr = sys.argv[1:7]
with open(out_path, "r", encoding="utf-8") as f:
    raw = f.read()

try:
    report = json.loads(raw)
except Exception as exc:
    print(f"::error title=Invalid connection test JSON::{label} did not emit valid JSON: {exc}", file=sys.stderr)
    print(raw, file=sys.stderr)
    sys.exit(1)

if report.get("overallKind") != exp_overall:
    print(f"::error title=Feature 2 assertion failed::{label}: expected overallKind={exp_overall}, got {report.get('overallKind')}", file=sys.stderr)
    print(raw, file=sys.stderr)
    sys.exit(1)

steps = report.get("steps", [])
tcp_steps = [s for s in steps if s.get("name", "").startswith("TCP")]
udp_steps = [s for s in steps if s.get("name") == "Voice UDP"]

if not tcp_steps or tcp_steps[0].get("kind") != exp_tcp:
    print(f"::error title=Feature 2 assertion failed::{label}: expected TCP step kind={exp_tcp}, got {tcp_steps}", file=sys.stderr)
    print(raw, file=sys.stderr)
    sys.exit(1)

if not udp_steps or udp_steps[0].get("kind") != exp_udp:
    print(f"::error title=Feature 2 assertion failed::{label}: expected Voice UDP step kind={exp_udp}, got {udp_steps}", file=sys.stderr)
    print(raw, file=sys.stderr)
    sys.exit(1)

if exp_substr and exp_substr not in tcp_steps[0].get("detail", ""):
    print(f"::error title=Feature 2 assertion failed::{label}: expected '{exp_substr}' in TCP detail '{tcp_steps[0].get('detail')}'", file=sys.stderr)
    print(raw, file=sys.stderr)
    sys.exit(1)

print(f"  PASS: {label} -> overall={report['overallKind']} | TCP={tcp_steps[0]['kind']} | UDP={udp_steps[0]['kind']}")
PY
}

# 1. Direct TCP + UDP prelude + STUN Binding Response
run_conn_test \
    "Direct TCP + UDP loopback STUN" \
    0 "success" "success" "success" "" "" "" \
    --mode direct \
    --tcp-host 127.0.0.1 --tcp-port "$TCP_PORT" \
    --stun-host 127.0.0.1 --stun-port "$UDP_STUN_PORT" \
    --packet-path "$PACKET_PATH"

# 2. HTTP CONNECT no-auth
run_conn_test \
    "HTTP CONNECT (no auth)" \
    0 "success" "success" "success" "" "" "" \
    --mode http --host 127.0.0.1 --port "$HTTP_NOAUTH_PORT" \
    --tcp-host 127.0.0.1 --tcp-port "$TCP_PORT" \
    --stun-host 127.0.0.1 --stun-port "$UDP_STUN_PORT" \
    --packet-path "$PACKET_PATH"

# 3. HTTP CONNECT Basic Auth (valid credentials)
run_conn_test \
    "HTTP CONNECT (Basic Auth valid)" \
    0 "success" "success" "success" "" "$GOOD_PASS" "$GOOD_B64" \
    --mode http --host 127.0.0.1 --port "$HTTP_AUTH_PORT" \
    --user "$TEST_USER" --pass "$GOOD_PASS" \
    --tcp-host 127.0.0.1 --tcp-port "$TCP_PORT" \
    --stun-host 127.0.0.1 --stun-port "$UDP_STUN_PORT" \
    --packet-path "$PACKET_PATH"

# 4. HTTP CONNECT Basic Auth (wrong credentials -> 407, exit 1, zero password leak)
run_conn_test \
    "HTTP CONNECT (Basic Auth wrong credentials -> 407)" \
    1 "error" "error" "success" "407" "$BAD_PASS" "$BAD_B64" \
    --mode http --host 127.0.0.1 --port "$HTTP_AUTH_PORT" \
    --user "$TEST_USER" --pass "$BAD_PASS" \
    --tcp-host 127.0.0.1 --tcp-port "$TCP_PORT" \
    --stun-host 127.0.0.1 --stun-port "$UDP_STUN_PORT" \
    --packet-path "$PACKET_PATH"

# 5. SOCKS5 no-auth
run_conn_test \
    "SOCKS5 CONNECT (no auth)" \
    0 "success" "success" "success" "" "" "" \
    --mode socks5 --host 127.0.0.1 --port "$SOCKS5_NOAUTH_PORT" \
    --tcp-host 127.0.0.1 --tcp-port "$TCP_PORT" \
    --stun-host 127.0.0.1 --stun-port "$UDP_STUN_PORT" \
    --packet-path "$PACKET_PATH"

# 6. SOCKS5 RFC 1929 auth (valid credentials)
run_conn_test \
    "SOCKS5 RFC 1929 Auth (valid)" \
    0 "success" "success" "success" "" "$GOOD_PASS" "$GOOD_B64" \
    --mode socks5 --host 127.0.0.1 --port "$SOCKS5_AUTH_PORT" \
    --user "$TEST_USER" --pass "$GOOD_PASS" \
    --tcp-host 127.0.0.1 --tcp-port "$TCP_PORT" \
    --stun-host 127.0.0.1 --stun-port "$UDP_STUN_PORT" \
    --packet-path "$PACKET_PATH"

# 7. SOCKS5 RFC 1929 auth (wrong password -> exit 1, zero password leak)
run_conn_test \
    "SOCKS5 RFC 1929 Auth (wrong password)" \
    1 "error" "error" "success" "" "$BAD_PASS" "$BAD_B64" \
    --mode socks5 --host 127.0.0.1 --port "$SOCKS5_AUTH_PORT" \
    --user "$TEST_USER" --pass "$BAD_PASS" \
    --tcp-host 127.0.0.1 --tcp-port "$TCP_PORT" \
    --stun-host 127.0.0.1 --stun-port "$UDP_STUN_PORT" \
    --packet-path "$PACKET_PATH"

# 8. Verify UDP loopback server confirmed every prelude (drover-packet.bin + 0x00 + 0x01) + STUN request
python3 - "$UDP_STATS_FILE" <<'PY'
import json, sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    stats = json.load(f)

verified = stats.get("verified_sequences", 0)
mismatched = stats.get("mismatched_sequences", 0)
if verified < 7 or mismatched != 0:
    print(f"::error title=Voice UDP prelude verification failed::Expected >=7 verified sequences and 0 mismatches, got {stats}", file=sys.stderr)
    sys.exit(1)

print(f"  PASS: UDP loopback server verified {verified} exact [drover-packet.bin, 0x00, 0x01, STUN] sequences (0 mismatches).")
PY

# Stop mock servers now that Feature 2 tests are complete
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""

# ==============================================================================
# Feature 3: Headless Auto-Repatch (--auto-repatch) live E2E tests
# ==============================================================================
echo "Testing Feature 3: Headless --auto-repatch on minimal fake .app bundle..."

TEST_HOME="$TEMP_ROOT/repatch-home"
FAKE_APP="$TEMP_ROOT/FakeDiscord.app"
FAKE_SRC="$TEMP_ROOT/fake_discord.c"
FAKE_EXE="$FAKE_APP/Contents/MacOS/FakeDiscord"
FAKE_ORIG="$FAKE_APP/Contents/MacOS/FakeDiscord_orig"
FAKE_SHIM="$FAKE_APP/Contents/Frameworks/libdrover.dylib"
FAKE_CONF="$FAKE_APP/Contents/Resources/drover-install.conf"

mkdir -p "$TEST_HOME/Library/Application Support/Discord Drover"
mkdir -p "$FAKE_APP/Contents/MacOS" "$FAKE_APP/Contents/Resources"

cat > "$FAKE_SRC" <<'C'
int main(void) {
    return 0;
}
C

clang -O2 "$FAKE_SRC" -o "$FAKE_EXE"
chmod 755 "$FAKE_EXE"

cat > "$FAKE_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>FakeDiscord</string>
    <key>CFBundleIdentifier</key>
    <string>com.drover.test.FakeDiscord</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>FakeDiscord</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
</dict>
</plist>
PLIST

codesign --force --sign - --timestamp=none "$FAKE_APP"
codesign --verify --deep --strict "$FAKE_APP"

REPATCH_LOG_1="$TEMP_ROOT/repatch-run1.log"
REPATCH_LOG_2="$TEMP_ROOT/repatch-run2.log"

# Run 1: fresh unpatched app -> must patch, install shim + launcher, and pass deep strict codesign
echo "Running --auto-repatch (Run 1: initial patch)..."
if ! HOME="$TEST_HOME" "$APP_BINARY" --auto-repatch "$FAKE_APP" \
    --shim "$SHIM_PATH" \
    --launcher "$LAUNCHER_PATH" \
    --packet "$PACKET_PATH" \
    --no-debounce \
    -drover.signingPreference - > "$REPATCH_LOG_1" 2>&1; then
    echo "::error title=Feature 3 auto-repatch Run 1 failed::--auto-repatch exited non-zero on fresh bundle." >&2
    cat "$REPATCH_LOG_1" >&2
    cat "$TEST_HOME/Library/Application Support/Discord Drover/auto-repatch.log" >&2 || true
    exit 1
fi

if [[ ! -x "$FAKE_EXE" ]] || ! grep -aFq "discord-drover-macos-launcher-v1" "$FAKE_EXE"; then
    echo "::error title=Feature 3 verification failed::$FAKE_EXE is not drover-launcher after Run 1." >&2
    exit 1
fi

if [[ ! -x "$FAKE_ORIG" ]] || grep -aFq "discord-drover-macos-launcher-v1" "$FAKE_ORIG"; then
    echo "::error title=Feature 3 verification failed::$FAKE_ORIG missing or corrupted after Run 1." >&2
    exit 1
fi

if [[ ! -f "$FAKE_SHIM" ]]; then
    echo "::error title=Feature 3 verification failed::$FAKE_SHIM missing after Run 1." >&2
    exit 1
fi

if [[ ! -f "$FAKE_CONF" ]]; then
    echo "::error title=Feature 3 verification failed::$FAKE_CONF missing after Run 1." >&2
    exit 1
fi

if ! grep -Fq 'install_format=2' "$FAKE_CONF"; then
    echo "::error title=Feature 3 verification failed::$FAKE_CONF missing install_format=2 after Run 1." >&2
    cat "$FAKE_CONF" >&2
    exit 1
fi

codesign --verify --deep --strict "$FAKE_APP"

FAKE_APP_CS="$(codesign -dv "$FAKE_APP" 2>&1)"
FAKE_ORIG_CS="$(codesign -dv "$FAKE_ORIG" 2>&1)"
FAKE_APP_ID="$(printf '%s\n' "$FAKE_APP_CS" | awk -F= '$1 == "Identifier" && !found { print $2; found=1 }')"
FAKE_ORIG_ID="$(printf '%s\n' "$FAKE_ORIG_CS" | awk -F= '$1 == "Identifier" && !found { print $2; found=1 }')"
if [[ "$FAKE_APP_ID" != "com.drover.test.FakeDiscord" || "$FAKE_ORIG_ID" != "com.drover.test.FakeDiscord" ]]; then
    echo "::error title=Feature 3 identifier mismatch::Expected both FakeDiscord.app and FakeDiscord_orig to have Identifier=com.drover.test.FakeDiscord (got app='$FAKE_APP_ID', orig='$FAKE_ORIG_ID')." >&2
    exit 1
fi

echo "  PASS: Run 1 patched FakeDiscord.app (install_format=2), preserved FakeDiscord_orig, stamped Identifier=$FAKE_ORIG_ID on both, installed libdrover.dylib, and passed codesign --verify --deep --strict."

ORIG_SHA_1="$(shasum -a 256 "$FAKE_ORIG" | awk '{print $1}')"
ORIG_STAT_1="$(stat -f '%i:%m:%z' "$FAKE_ORIG")"
EXE_STAT_1="$(stat -f '%i:%m:%z' "$FAKE_EXE")"

# Ensure filesystem mtime resolution would catch an unintended rewrite
sleep 1

# Run 2: already-patched app -> must fast no-op exit 0 without modifying FakeDiscord_orig or FakeDiscord
echo "Running --auto-repatch (Run 2: fast no-op idempotency)..."
if ! HOME="$TEST_HOME" "$APP_BINARY" --auto-repatch "$FAKE_APP" \
    --shim "$SHIM_PATH" \
    --launcher "$LAUNCHER_PATH" \
    --packet "$PACKET_PATH" \
    --no-debounce \
    -drover.signingPreference - > "$REPATCH_LOG_2" 2>&1; then
    echo "::error title=Feature 3 auto-repatch Run 2 failed::Second --auto-repatch run exited non-zero." >&2
    cat "$REPATCH_LOG_2" >&2
    exit 1
fi

ORIG_SHA_2="$(shasum -a 256 "$FAKE_ORIG" | awk '{print $1}')"
ORIG_STAT_2="$(stat -f '%i:%m:%z' "$FAKE_ORIG")"
EXE_STAT_2="$(stat -f '%i:%m:%z' "$FAKE_EXE")"

if [[ "$ORIG_SHA_2" != "$ORIG_SHA_1" || "$ORIG_STAT_2" != "$ORIG_STAT_1" ]]; then
    echo "::error title=Feature 3 idempotency failed::FakeDiscord_orig changed during second --auto-repatch run ($ORIG_SHA_1/$ORIG_STAT_1 -> $ORIG_SHA_2/$ORIG_STAT_2)." >&2
    exit 1
fi

if [[ "$EXE_STAT_2" != "$EXE_STAT_1" ]]; then
    echo "::error title=Feature 3 idempotency failed::FakeDiscord launcher was rewritten during second --auto-repatch run ($EXE_STAT_1 -> $EXE_STAT_2)." >&2
    exit 1
fi

codesign --verify --deep --strict "$FAKE_APP"
echo "  PASS: Run 2 exited 0 via fast no-op without modifying FakeDiscord_orig or FakeDiscord."

# ==============================================================================
# TCC Designated Requirement Parity Test (ephemeral self-signed certificate)
# ==============================================================================
echo "Testing TCC Designated Requirement parity with ephemeral self-signed certificate..."

TEMP_KEYCHAIN="$TEMP_ROOT/drover-ci-tcc.keychain-db"
KC_PASS="drover-ci-kc-$$-$(date +%s)"
P12_PASS="drover-ci-p12-$$-$(date +%s)"
OPENSSL_CNF="$TEMP_ROOT/tcc-codesign.cnf"
CERT_KEY="$TEMP_ROOT/tcc-local.key"
CERT_PEM="$TEMP_ROOT/tcc-local.crt"
CERT_P12="$TEMP_ROOT/tcc-local.p12"

cat > "$OPENSSL_CNF" <<'CNF'
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_codesign
prompt = no

[req_distinguished_name]
CN = Discord Drover CI Ephemeral Signing
O = Discord Drover

[v3_codesign]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
CNF

/usr/bin/openssl req \
    -x509 \
    -newkey rsa:2048 \
    -nodes \
    -sha256 \
    -days 1 \
    -keyout "$CERT_KEY" \
    -out "$CERT_PEM" \
    -config "$OPENSSL_CNF" \
    -extensions v3_codesign 2>/dev/null

/usr/bin/openssl pkcs12 \
    -export \
    -in "$CERT_PEM" \
    -inkey "$CERT_KEY" \
    -out "$CERT_P12" \
    -name "Discord Drover CI Ephemeral Signing" \
    -certpbe PBE-SHA1-3DES \
    -keypbe PBE-SHA1-3DES \
    -macalg sha1 \
    -passout "pass:$P12_PASS"

CERT_HASH="$(/usr/bin/openssl x509 -in "$CERT_PEM" -noout -fingerprint -sha1 | sed 's/^.*=//; s/://g' | tr '[:lower:]' '[:upper:]')"
if [[ ! "$CERT_HASH" =~ ^[0-9A-F]{40}$ ]]; then
    echo "::error title=TCC DR test setup failed::Could not extract 40-char SHA-1 fingerprint for ephemeral certificate (got '$CERT_HASH')." >&2
    exit 1
fi

while IFS= read -r kc; do
    kc="${kc#"${kc%%[![:space:]]*}"}"
    kc="${kc%"${kc##*[![:space:]]}"}"
    kc="${kc#\"}"
    kc="${kc%\"}"
    [[ -n "$kc" ]] && ORIG_KEYCHAINS+=("$kc")
done < <(security list-keychains -d user 2>/dev/null || true)

security create-keychain -p "$KC_PASS" "$TEMP_KEYCHAIN"
security set-keychain-settings -lut 21600 "$TEMP_KEYCHAIN"
security unlock-keychain -p "$KC_PASS" "$TEMP_KEYCHAIN"

if [[ "${#ORIG_KEYCHAINS[@]}" -gt 0 ]]; then
    security list-keychains -d user -s "$TEMP_KEYCHAIN" "${ORIG_KEYCHAINS[@]}"
else
    security list-keychains -d user -s "$TEMP_KEYCHAIN"
fi
KEYCHAIN_MODIFIED=1

security import "$CERT_P12" \
    -k "$TEMP_KEYCHAIN" \
    -P "$P12_PASS" \
    -T /usr/bin/codesign \
    -T /usr/bin/security >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PASS" "$TEMP_KEYCHAIN" >/dev/null

# Sign patched FakeDiscord.app inside-out with ephemeral cert (matching SigningManager.resignApplicationInsideOut)
codesign --force --keychain "$TEMP_KEYCHAIN" --sign "$CERT_HASH" --timestamp=none "$FAKE_SHIM"
codesign --force --keychain "$TEMP_KEYCHAIN" --sign "$CERT_HASH" --timestamp=none --options runtime --identifier com.drover.test.FakeDiscord "$FAKE_ORIG"
codesign --force --keychain "$TEMP_KEYCHAIN" --sign "$CERT_HASH" --timestamp=none --options runtime "$FAKE_APP"
codesign --verify --deep --strict "$FAKE_APP"

DR_RAW="$(codesign -d -r- "$FAKE_APP" 2>&1)"
DR="$(printf '%s\n' "$DR_RAW" | awk '/^designated => / && !found { sub(/^designated => /, ""); print; found=1 }')"

if [[ -z "$DR" ]]; then
    echo "::error title=TCC DR test failed::Could not extract designated requirement from $FAKE_APP." >&2
    printf '%s\n' "$DR_RAW" >&2
    exit 1
fi

if [[ "$DR" != *'identifier "com.drover.test.FakeDiscord"'* ]]; then
    echo "::error title=TCC DR test failed::Designated requirement does not contain identifier \"com.drover.test.FakeDiscord\": $DR" >&2
    exit 1
fi

if [[ "$DR" == cdhash* ]]; then
    echo "::error title=TCC DR test failed::Designated requirement unexpectedly starts with cdhash: $DR" >&2
    exit 1
fi

if ! codesign --verify -R "=$DR" "$FAKE_ORIG"; then
    echo "::error title=TCC DR parity failed::FakeDiscord_orig did not satisfy FakeDiscord.app designated requirement ($DR)." >&2
    codesign -dv "$FAKE_APP" 2>&1 || true
    codesign -dv "$FAKE_ORIG" 2>&1 || true
    exit 1
fi

echo "  PASS: TCC Designated Requirement parity verified ($DR) — FakeDiscord_orig satisfies FakeDiscord.app DR."

echo "All Feature 2 (Connection Test), Feature 3 (Auto-Repatch), and TCC Designated Requirement parity tests passed."
