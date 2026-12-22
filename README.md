# Discord Drover for macOS

A macOS port of [hdrover/discord-drover](https://github.com/hdrover/discord-drover) for Apple Silicon and Intel Macs running macOS 13 or later.

If Discord voice chat gets stuck on "RTC Connecting" or spikes to 5,000 ms ping on your network (common in the UAE and other restricted regions), Discord Drover launches Discord with a small network shim that sends the UDP voice prelude (`drover-packet.bin`, `0x00`, `0x01`, 50 ms wait) before Discord's 74-byte IP Discovery packet. It also supports routing Discord through an HTTP or SOCKS5 proxy.

Your stock `/Applications/Discord.app` is never modified. All Discord builds are supported: Discord Stable, Canary, PTB, Development, **Discord Phoenix** (the native Rust client, including in-app "Switch to Phoenix" relaunches), third-party desktop clients (such as Vesktop, Equibop, and Legcord), and any custom `.app` bundle via **Choose App...**.

## Install

Make sure regular [Discord](https://discord.com/download) is installed in `/Applications` first.

### Option 1: Download a release build

1. Download `Discord-Drover-macOS.dmg` (or `Discord-Drover-macOS.zip`) from the [Releases](../../releases) page.
2. Open the DMG and drag **Discord Drover** into **Applications**.
3. The automated GitHub builds are not notarized with Apple, so macOS will block the first launch:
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
4. The script compiles `Discord Drover.app`, runs the shim self-tests, copies the app into `~/Applications/Discord Drover.app`, and opens it.

## Usage

1. Open **Discord Drover**.
2. Keep **Mode** set to **Direct** if you just need voice chat working. The default `drover-packet.bin` is already bundled and enabled.
   - If you also need to tunnel Discord through a proxy, switch **Mode** to **HTTP** or **SOCKS5** and fill in the host, port, and optional username/password.
3. Click **Launch Discord**. If Discord is already running, click **Quit Discord & Launch** in the banner that appears.
4. On your first launch:
   - Sign in to Discord once. Because macOS blocks a re-signed copy of Discord from accessing the stock Discord data folder, Drover keeps a separate profile under `~/Library/Application Support/Discord Drover/UserData/`.
   - When macOS asks for **Microphone** (or Camera) permission for **Discord Drover**, click **Allow**. macOS attributes the launched Discord process's mic access to Discord Drover.

Start Discord through Discord Drover whenever you want the shim active. Pinning Discord Drover to the Dock makes this a single click.

## How it works on macOS (and signing on macOS 26 / 27)

On Windows, Drover loads alongside Discord as `version.dll`. macOS does not allow injecting a dylib into stock signed `/Applications/Discord.app`, so Discord Drover copies your installed Discord bundle into:

```text
~/Library/Application Support/Discord Drover/Managed/
```

It re-signs that private copy from the inside out across all of `Contents/` (native libraries, standalone Mach-O helpers, frameworks including `Electron Framework.framework`, helper apps with JIT/audio/camera entitlements, and the main bundle) and launches it with `DYLD_INSERT_LIBRARIES` pointing to `libdrover.dylib`. When stock Discord updates, Discord Drover detects the version change and refreshes the managed copy automatically on the next **Launch Discord**.

For **Discord Phoenix** and Discord's Rust updater (`updater_client`), the shim also spoofs macOS system proxy APIs (`CFNetworkCopySystemProxySettings` and `SCDynamicStoreCopyProxies`) when HTTP or SOCKS5 mode is enabled, and hooks `posix_spawn`/`execve` to carry Drover's environment into child processes and re-sign freshly downloaded `UserData` binaries (such as `phoenix-*/Discord` or `discord_media`) automatically. Electron bundles receive Chromium proxy/profile flags, while Phoenix/native bundles rely on environment variables and the spoofed macOS proxy APIs.

### macOS 13-15 vs. macOS 26 / 27

- **macOS 13, 14, and 15:** Ad-hoc signing works with no extra setup.
- **macOS 26 / 27:** Apple blocks ad-hoc signed copies of Electron/Discord (or crashes the renderer). Discord Drover gives you two ways to sign the managed copy:
  1. **Local signing certificate (no Xcode needed):** Click **Create Local Certificate** in the warning banner (or under **Advanced & Troubleshooting**). Approve the Touch ID / password prompt so macOS trusts `"Discord Drover Local Signing"` in your login Keychain, then click **Launch Discord**.
  2. **Free Apple Development certificate:** If your macOS version insists on an Apple-issued cert, open Xcode -> **Settings -> Accounts**, sign in with any free Apple ID (the paid $99 membership is not needed), click **Manage Certificates -> + -> Apple Development**, then click **Launch Discord** again (pick **Always Allow** if Keychain prompts for `codesign`).

In Automatic mode, Discord Drover picks the first valid identity it finds in this order:
`Apple Development` -> `Developer ID Application` -> `Apple Distribution` -> `Discord Drover Local Signing` -> ad-hoc (`-`, on macOS < 26).

## Proxy modes

- **Direct:** TCP stays direct; UDP voice prelude runs on new 74-byte Discord IP Discovery sockets (`00 01 00 46`).
- **HTTP:** Launches Discord with `--proxy-server=http://host:port` and `http_proxy`/`https_proxy`, and injects `Proxy-Authorization: Basic ...` into `CONNECT` requests when credentials are set. UDP voice prelude remains active.
- **SOCKS5:** Launches Discord with `--proxy-server=socks5://host:port` and translates child HTTP `CONNECT` handshakes to SOCKS5 (including RFC 1929 username/password auth when credentials are set). UDP voice prelude remains active.

## Troubleshooting

- **Gatekeeper says the app cannot be verified:** Open **System Settings -> Privacy & Security** and click **Open Anyway**, or run:
  ```bash
  xattr -dr com.apple.quarantine "/Applications/Discord Drover.app"
  ```
- **Microphone not picking up voice:** Open **System Settings -> Privacy & Security -> Microphone** and make sure **Discord Drover** (and **Discord**, if listed) is enabled, then relaunch Discord from Drover.
- **Blank or black Discord window:** Expand **Advanced & Troubleshooting** and enable **Disable GPU acceleration (only if Discord shows a blank window)**, then launch again. On macOS 26+, verify you are signing with a certificate rather than ad-hoc.
- **Voice still stuck on "RTC Connecting":** Open **Advanced & Troubleshooting -> UDP Voice Packet**. Click **Import .bin...** to try a different `drover-packet.bin` (it is re-read on every new voice connection, so you don't need to restart Discord), toggle the packet file off to test `0x00`/`0x01` only, or click **Restore Built-in** to go back to the default packet.
- **Managed copy broke after a Discord update:** Click **Remove Managed Copy** under **Advanced & Troubleshooting**, then click **Launch Discord** to rebuild it fresh.
- **Logs and diagnostics:** Click **Open Launch Log** or **Copy Diagnostics** (proxy passwords are automatically redacted). All app files live in `~/Library/Application Support/Discord Drover/`:
  - `drover.ini` - saved proxy config
  - `drover-packet.bin` - active UDP prelude packet
  - `discord-launch.log` - launch and shim log
  - `Managed/` - re-signed Discord copy
  - `UserData/` - per-channel Discord profile

## Building, testing, and CLI usage

Requires macOS 13+ and Xcode Command Line Tools (`xcode-select --install`).

```bash
# Native build + C shim integration test suite
bash Scripts/build-app.sh

# Universal (arm64 + x86_64) build + tests
UNIVERSAL=1 bash Scripts/build-app.sh

# Run only the shim socket tests (UDP, HTTP auth, SOCKS5, RFC 1929 auth)
bash Scripts/test-shim.sh "build/Discord Drover.app/Contents/Resources/libdrover.dylib"

# Download official Discord and verify launch + shim load
bash Scripts/test-discord-launch.sh "build/Discord Drover.app/Contents/Resources/libdrover.dylib"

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

### CLI launcher

If you prefer launching from Terminal without the GUI:

```bash
# Direct mode (default: Discord Stable)
bash Scripts/drover-cli.sh

# Discord Phoenix or Development channels, or any custom .app bundle
bash Scripts/drover-cli.sh --channel phoenix
bash Scripts/drover-cli.sh --channel development
bash Scripts/drover-cli.sh --app "/Applications/Vesktop.app"

# HTTP proxy with auth and debug logs
bash Scripts/drover-cli.sh --proxy http://user:pass@127.0.0.1:8080 --debug

# SOCKS5 proxy on Discord Canary with optional packet disabled
bash Scripts/drover-cli.sh --channel canary --proxy socks5://127.0.0.1:1080 --packet none

bash Scripts/drover-cli.sh --help
```

### CI releases

`.github/workflows/build-macos.yml` runs on macOS 15 (`macos-15-intel` by default, with `macos-15` and `macos-26` selectable via manual dispatch), builds a universal (`arm64` + `x86_64`) app, runs both `test-shim.sh` and `test-discord-launch.sh`, packages `.dmg`, `.zip`, and `SHA256SUMS.txt`, and publishes a GitHub Release automatically on `v*` tags.

## Credits

Based on the Windows protocol and Direct-mode UDP handling from [hdrover/discord-drover](https://github.com/hdrover/discord-drover). Independent port, not affiliated with Discord Inc. or hdrover.

## License

MIT. See [LICENSE](LICENSE).
