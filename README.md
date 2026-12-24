# Discord Drover for macOS

[![Build & Release macOS](https://github.com/choso2006/discord-drover-macos/actions/workflows/build-macos.yml/badge.svg)](https://github.com/choso2006/discord-drover-macos/actions/workflows/build-macos.yml)
[![Latest Release](https://img.shields.io/github/v/release/choso2006/discord-drover-macos)](https://github.com/choso2006/discord-drover-macos/releases/latest)
![macOS 13+](https://img.shields.io/badge/macOS-13%2B-blue)

A macOS port of [hdrover/discord-drover](https://github.com/hdrover/discord-drover) for Apple Silicon and Intel Macs running macOS 13 or later.

Install it once into Discord, close Discord Drover, and open regular Discord straight from your Dock or Applications folder as usual. There is no background wrapper app to keep open, and Discord runs with full Apple Metal GPU acceleration.

If Discord voice chat gets stuck on "RTC Connecting" or jumps to 5,000 ms ping on your network (common in the UAE and other restricted regions), the injected shim sends the UDP voice prelude (`drover-packet.bin`, `0x00`, `0x01`, 50 ms wait) before Discord's 74-byte IP Discovery packet. HTTP and SOCKS5 proxies are also supported.

All Discord builds work: Discord Stable, Canary, PTB, Development, **Discord Phoenix** (the native Rust client, including in-app "Switch to Phoenix" relaunches), third-party desktop clients (such as Vesktop, Equibop, and Legcord), and any custom `.app` bundle via **Choose App...**.

## Install

Make sure regular [Discord](https://discord.com/download) is installed in `/Applications` first.

### Option 1: Download a release build

1. Download `Discord-Drover-macOS.dmg` (or `Discord-Drover-macOS.zip`) from the [Releases](../../releases) page.
2. Open the DMG and drag **Discord Drover** into **Applications**.
3. Automated GitHub builds are not notarized with Apple, so macOS will block the first launch:
   - Control-click (right-click) **Discord Drover** in Applications, pick **Open**, and confirm.
   - On macOS 15 Sequoia and newer, if the dialog only shows **Done**, open **System Settings -> Privacy & Security**, scroll down, and click **Open Anyway**.

### Option 2: Build locally on your Mac

If you downloaded the source folder or cloned this repo:

1. Unzip the folder anywhere (Desktop or Downloads is fine).
2. Double-click **`Build and Open Discord Drover.command`**.
   - If macOS says the file isn't executable, run this once in Terminal from the folder:
     ```bash
     chmod +x "Build and Open Discord Drover.command"
     open "Build and Open Discord Drover.command"
     ```
3. If Apple's Command Line Tools aren't installed yet, macOS will pop up an installer prompt. Click **Install** and wait for it to finish (the full Xcode app is not needed).
4. The script compiles `Discord Drover.app`, runs the shim and launcher self-tests, copies the app into `~/Applications/Discord Drover.app`, and opens it.

## Usage

1. Open **Discord Drover**.
2. Select your Discord app (or click **Choose App...** for a custom bundle).
3. Keep **Mode** set to **Direct** if you only need voice chat working. The default `drover-packet.bin` is already bundled and enabled.
   - If you also want to tunnel Discord through a proxy, switch **Mode** to **HTTP** or **SOCKS5** and fill in the host, port, and optional username/password.
4. Click **Install** (if Discord is already open, click **Quit Discord & Install** in the banner).
5. Close **Discord Drover**, then open regular **Discord** from your Dock or Applications folder (or click **Open Discord**).
6. On your first launch after installing:
   - Sign in to Discord once. Because macOS blocks a re-signed Discord bundle from reading the stock Discord data folder, Drover keeps a separate profile under `~/Library/Application Support/Discord Drover/UserData/`.
   - Allow **Microphone** (and Camera) permission for **Discord** when macOS asks.

To change between Direct, HTTP, and SOCKS5 later, reopen **Discord Drover**, edit your settings, and click **Save Settings**. Settings live outside the app bundle, so changes take effect immediately without re-signing Discord. Click **Uninstall** anytime to restore your unmodified stock Discord from backup.

## How it works on macOS (and signing on macOS 26 / 27)

Before modifying anything, Discord Drover saves an APFS copy-on-write backup of your stock Discord bundle in `~/Library/Application Support/Discord Drover/Backups/` (essentially instant and uses almost zero extra disk space). It then installs a tiny native C launcher (`drover-launcher`) in place of `Contents/MacOS/Discord` while renaming the real binary to `Discord_orig`, places `libdrover.dylib` in `Contents/Frameworks/`, writes install metadata to `Contents/Resources/drover-install.conf`, and re-signs the bundle inside-out across all of `Contents/`.

When you click Discord in your Dock, `drover-launcher` reads your saved `drover.ini`, sets `DYLD_INSERT_LIBRARIES` and profile/proxy settings, and calls `execv` on `Discord_orig` in under 1 ms (zero extra processes).

For **Discord Phoenix** and Discord's Rust updater (`updater_client`), `libdrover.dylib` also spoofs macOS system proxy APIs (`CFNetworkCopySystemProxySettings` and `SCDynamicStoreCopyProxies`) when HTTP or SOCKS5 mode is enabled, and hooks `posix_spawn`/`execve` to carry Drover's environment into child processes and re-sign freshly downloaded `UserData` binaries (such as `phoenix-*/Discord` or `discord_media`) automatically. Electron bundles receive Chromium proxy/profile flags, while Phoenix/native bundles rely on environment variables and the spoofed macOS proxy APIs.

### macOS 13-15 vs. macOS 26 / 27

- **macOS 13, 14, and 15:** Ad-hoc signing works with no extra setup.
- **macOS 26 / 27:** Apple blocks ad-hoc signed copies of Electron/Discord (or crashes the renderer). Discord Drover gives you two ways to sign Discord:
  1. **Local signing certificate (no Xcode needed):** Click **Create Local Certificate** in the warning banner (or under **Advanced & Troubleshooting**). Approve the Touch ID / password prompt so macOS trusts `"Discord Drover Local Signing"` in your login Keychain, then click **Install**.
  2. **Free Apple Development certificate:** If your macOS version insists on an Apple-issued cert, open Xcode -> **Settings -> Accounts**, sign in with any free Apple ID (the paid $99 membership is not needed), click **Manage Certificates -> + -> Apple Development**, then click **Install** again (pick **Always Allow** if Keychain prompts for `codesign`).

In Automatic mode, Discord Drover picks the first valid identity it finds in this order:
`Apple Development` -> `Developer ID Application` -> `Apple Distribution` -> `Discord Drover Local Signing` -> ad-hoc (`-`, on macOS < 26).

## Proxy modes

- **Direct:** TCP stays direct; UDP voice prelude runs on new 74-byte Discord IP Discovery sockets (`00 01 00 46`).
- **HTTP:** Launches Discord with HTTP proxy env vars (`--proxy-server=http://host:port` on Electron) and injects `Proxy-Authorization: Basic ...` into `CONNECT` requests when credentials are set. UDP voice prelude remains active.
- **SOCKS5:** Routes Discord through your SOCKS5 endpoint and translates child HTTP `CONNECT` handshakes to SOCKS5 (including RFC 1929 username/password auth when credentials are set). UDP voice prelude remains active.

## Troubleshooting

- **Gatekeeper says Discord Drover cannot be verified:** Open **System Settings -> Privacy & Security** and click **Open Anyway**, or run:
  ```bash
  xattr -dr com.apple.quarantine "/Applications/Discord Drover.app"
  ```
- **Microphone not picking up voice:** Open **System Settings -> Privacy & Security -> Microphone** and make sure **Discord** is turned on, then restart Discord.
- **Voice still stuck on "RTC Connecting":** Open **Advanced & Troubleshooting -> UDP Voice Packet** in Discord Drover. Click **Import .bin...** to try a different `drover-packet.bin` (it is re-read on every new voice connection, so you don't even have to restart Discord), toggle the packet file off to test `0x00`/`0x01` only, or click **Restore Built-in** to go back to the default packet.
- **Discord updated itself and Drover stopped working:** A full Discord desktop update replaces the app bundle with a fresh stock copy. Reopen **Discord Drover** (it will show **Not Installed**) and click **Install** again.
- **Settings, backups, and diagnostics:** Open **Advanced & Troubleshooting** to click **Open Support Folder**, **Open Debug Log** (`Cmd+Shift+L`), or **Copy Diagnostics** (proxy passwords are automatically redacted). Debug logging is off by default for zero overhead; when enabled, `drover-launcher` writes shim logs to `drover-shim.log` even when Discord is launched from the Dock or Finder. All Drover files live in `~/Library/Application Support/Discord Drover/`:
  - `drover.ini` - saved proxy config
  - `drover-prefs.conf` - packet toggle and debug preference
  - `drover-packet.bin` - active UDP prelude packet
  - `drover-shim.log` - shim debug log (created only when debug logging is enabled)
  - `Backups/` - APFS backups of stock Discord bundles for 1-click Uninstall
  - `UserData/` - per-channel Discord profiles

## Building, testing, and CLI usage

Requires macOS 13+ and Xcode Command Line Tools (`xcode-select --install`).

```bash
# Native build + shim and launcher integration tests
bash Scripts/build-app.sh

# Universal (arm64 + x86_64) build + tests
UNIVERSAL=1 bash Scripts/build-app.sh

# Run shim + DroverLauncher end-to-end tests directly
bash Scripts/test-shim.sh \
  "build/Discord Drover.app/Contents/Resources/libdrover.dylib" \
  "build/Discord Drover.app/Contents/Resources/drover-launcher"

# Download official Discord and test real in-place install, direct launch, and clean uninstall
bash Scripts/test-discord-launch.sh \
  "build/Discord Drover.app/Contents/Resources/libdrover.dylib" \
  "build/Discord Drover.app/Contents/Resources/drover-launcher"

# Package DMG and ZIP
bash Scripts/package-dmg.sh   # build/Discord-Drover-macOS.dmg
bash Scripts/package-zip.sh   # build/Discord-Drover-macOS.zip
```

For signed and notarized public distribution with a Developer ID certificate:

```bash
UNIVERSAL=1 SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)" bash Scripts/build-app.sh
SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)" bash Scripts/package-dmg.sh
xcrun notarytool submit "build/Discord-Drover-macOS.dmg" --keychain-profile "notarytool-profile" --wait
xcrun stapler staple "build/Discord-Drover-macOS.dmg"
```

### CLI installer

If you prefer managing installs from Terminal without opening the GUI:

```bash
# Install into Discord Stable in Direct mode (default)
bash Scripts/drover-cli.sh install

# Install into Discord Phoenix, Development, or any custom .app bundle
bash Scripts/drover-cli.sh install --channel phoenix
bash Scripts/drover-cli.sh install --channel development
bash Scripts/drover-cli.sh install --app "/Applications/Vesktop.app"

# Configure HTTP or SOCKS5 proxy (updates settings in place if already installed)
bash Scripts/drover-cli.sh install --proxy http://user:pass@127.0.0.1:8080
bash Scripts/drover-cli.sh install --channel canary --proxy socks5://127.0.0.1:1080 --packet none

# Check status or restore stock Discord
bash Scripts/drover-cli.sh status
bash Scripts/drover-cli.sh uninstall

bash Scripts/drover-cli.sh --help
```

### CI releases

`.github/workflows/build-macos.yml` runs on `macos-15-intel` by default (with `macos-15` and `macos-26` selectable on manual workflow dispatch), builds universal (`arm64` + `x86_64`) `DiscordDrover`, `libdrover.dylib`, and `drover-launcher`, runs both `test-shim.sh` (including `DroverLauncher` end-to-end tests) and `test-discord-launch.sh` (real official Discord in-place install, direct launch, and uninstall), packages `.dmg`, `.zip`, and `SHA256SUMS.txt`, and publishes a GitHub Release automatically on `v*` tags.

## Credits

Based on the Windows protocol and Direct-mode UDP handling from [hdrover/discord-drover](https://github.com/hdrover/discord-drover). Independent port, not affiliated with Discord Inc. or hdrover.

## License

MIT. See [LICENSE](LICENSE).
