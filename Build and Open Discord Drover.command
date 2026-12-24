#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
INSTALL_DIR="$HOME/Applications"
DEST_APP="$INSTALL_DIR/Discord Drover.app"

pause_on_error() {
    local status=$?
    if [[ "$status" -ne 0 ]]; then
        echo
        echo "Something went wrong while building Discord Drover (exit code $status)."
        echo "You can copy or screenshot the messages above if you need help."
        echo
        read -r -p "Press Return to close this window..."
    fi
}
trap pause_on_error EXIT

echo "========================================================"
echo "  Discord Drover for macOS - Build & Install"
echo "========================================================"
echo

clt_ready() {
    xcode-select -p >/dev/null 2>&1 || return 1
    xcrun --find swift >/dev/null 2>&1 || return 1
    xcrun --find clang >/dev/null 2>&1 || return 1
    swift --version >/dev/null 2>&1 || return 1
    clang --version >/dev/null 2>&1 || return 1
}

if ! clt_ready; then
    echo "Apple Command Line Tools are needed to build Discord Drover on your Mac."
    echo "(This is a small Apple download; the full Xcode app is not needed.)"
    echo
    echo "If a macOS popup appears, click 'Install' and wait for it to finish..."
    xcode-select --install >/dev/null 2>&1 || true

    elapsed=0
    while (( elapsed < 900 )); do
        if clt_ready; then
            echo "Command Line Tools are installed and ready!"
            echo
            break
        fi
        sleep 5
        elapsed=$((elapsed + 5))
        if (( elapsed % 25 == 0 )); then
            echo "  Still waiting for Command Line Tools (${elapsed}s)..."
        fi
    done

    if ! clt_ready; then
        echo "Timed out waiting for Command Line Tools."
        echo "Please finish installing them (or run: xcode-select --install), then double-click this file again."
        exit 1
    fi
fi

echo "Building Discord Drover and running built-in verification tests..."
bash "$ROOT/Scripts/build-app.sh"

echo
echo "Installing Discord Drover.app into $INSTALL_DIR..."
if pgrep -x "DiscordDrover" >/dev/null 2>&1; then
    osascript -e 'tell application "Discord Drover" to quit' >/dev/null 2>&1 || true
    sleep 1
    if pgrep -x "DiscordDrover" >/dev/null 2>&1; then
        pkill -x "DiscordDrover" >/dev/null 2>&1 || true
        sleep 1
    fi
fi
mkdir -p "$INSTALL_DIR"
rm -rf "$DEST_APP"
ditto "$ROOT/build/Discord Drover.app" "$DEST_APP"
xattr -dr com.apple.quarantine "$DEST_APP" 2>/dev/null || true
codesign --verify --deep --strict "$DEST_APP"

echo
echo "Success! Opening Discord Drover now..."
echo "Tip: Click Install inside Discord Drover, then close it and open regular Discord from your Dock."
echo
open "$DEST_APP"
