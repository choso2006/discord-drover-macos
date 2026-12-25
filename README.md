<p align="center">
  <img src="docs/headings/title-main.svg" alt="Discord Drover for macOS">
</p>

<p align="center">
  <a href="https://github.com/choso2006/discord-drover-macos/releases/latest"><img src="https://img.shields.io/badge/Download-DMG-0095F6?style=flat&logo=apple&logoColor=white" alt="Download DMG"></a>
  <a href="https://github.com/choso2006/discord-drover-macos/releases/latest"><img src="https://img.shields.io/github/v/release/choso2006/discord-drover-macos?style=flat&color=19C2FF&label=release" alt="Latest Release"></a>
  <a href="https://github.com/choso2006/discord-drover-macos/actions/workflows/build-macos.yml"><img src="https://github.com/choso2006/discord-drover-macos/actions/workflows/build-macos.yml/badge.svg" alt="Build & Release macOS"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-12B864?style=flat" alt="macOS 13+">
  <img src="https://img.shields.io/badge/arch-Apple%20Silicon%20%2B%20Intel-00A8E8?style=flat" alt="Apple Silicon + Intel">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-10A35A?style=flat" alt="MIT License"></a>
</p>

macOS port of [hdrover/discord-drover](https://github.com/hdrover/discord-drover) for Apple Silicon and Intel Macs (macOS 13+). It patches Discord in place so voice chat works on networks that block or throttle Discord UDP (stuck on "RTC Connecting" or 5,000 ms ping, common in the UAE and similar regions), and optionally routes Discord through an HTTP or SOCKS5 proxy.

Works with Discord Stable, Canary, PTB, Development, Discord Phoenix (the native Rust client, including in-app "Switch to Phoenix" relaunches), Vesktop, Equibop, Legcord, and any custom `.app` bundle via `Choose App...`. After installing once, close Discord Drover and launch Discord normally from your Dock or Applications with full Metal GPU acceleration.

<p align="center">
  <img src="docs/app-preview.png" alt="Discord Drover for macOS window" width="700">
</p>

## <img src="docs/headings/h2-install.svg" alt="Install">

Install [Discord](https://discord.com/download) in `/Applications` first.

### <img src="docs/headings/h3-release-build.svg" alt="Release build">

1. Grab `Discord-Drover-macOS.dmg` (or `Discord-Drover-macOS.zip`) from [Releases](../../releases).
2. Open the DMG and drag `Discord Drover` to `Applications`.
3. Open `Discord Drover` from `Applications`.

> [!NOTE]
> Release builds are not Apple-notarized, so macOS blocks the first launch. Control-click `Discord Drover` in `Applications`, pick `Open`, and confirm. On macOS 15 Sequoia and newer, if the prompt only shows `Done`, open `System Settings -> Privacy & Security` and click `Open Anyway`.

### <img src="docs/headings/h3-build-locally.svg" alt="Build locally">

Double-click `Build and Open Discord Drover.command` in the repo root. If macOS complains about permissions, run:

```bash
chmod +x "Build and Open Discord Drover.command"
open "Build and Open Discord Drover.command"
```

If Xcode Command Line Tools are missing, macOS will prompt to install them (the full Xcode app is not needed). The script builds `Discord Drover.app`, runs the self-tests, copies the app to `~/Applications/Discord Drover.app`, and opens it.

## <img src="docs/headings/h2-usage.svg" alt="Usage">

1. Open `Discord Drover` and select your Discord app (or click `Choose App...`).
2. Leave Mode on `Direct` if you only need voice chat working; the default `drover-packet.bin` is bundled and enabled. For a proxy, switch to `HTTP` or `SOCKS5` and enter your host, port, and optional credentials. Click `Test Connection` (`Cmd+T`) to verify TCP / proxy reachability (including proxy auth) and the Voice UDP prelude before installing.
3. Click `Install` (if Discord is open, click `Quit Discord & Install`).
4. Close `Discord Drover` and open `Discord` normally (or click `Open Discord`).

> [!IMPORTANT]
> On first launch after installing, sign in to Discord once and allow Microphone (and Camera) access when macOS asks. macOS blocks a re-signed bundle from reading the stock Discord data directory, so Drover keeps a separate profile under `~/Library/Application Support/Discord Drover/UserData/`.

To change proxy settings later, reopen `Discord Drover`, update your settings, and click `Save Settings`. Config files live outside the app bundle, so changes apply without re-signing Discord. Click `Uninstall` to restore the original stock Discord bundle from backup.

## <img src="docs/headings/h2-proxy-modes.svg" alt="Proxy modes">

The UDP voice prelude (`drover-packet.bin`, `0x00`, `0x01`, 50 ms wait before each new 74-byte `00 01 00 46` Discord IP Discovery socket) runs in every mode.

| Mode | TCP traffic |
| --- | --- |
| `Direct` | Untouched. |
| `HTTP` | Sets HTTP proxy env vars (and `--proxy-server=http://host:port` on Electron) and injects `Proxy-Authorization: Basic ...` into `CONNECT` requests when credentials are configured. |
| `SOCKS5` | Routes Discord through your SOCKS5 proxy and translates child HTTP `CONNECT` handshakes to SOCKS5, including RFC 1929 username/password auth when credentials are set. |

## <img src="docs/headings/h2-how-it-works.svg" alt="How it works">

<p align="center">
  <img src="docs/how-it-works.png" alt="How Discord Drover works on macOS" width="780">
</p>

Before touching Discord, Drover makes an APFS copy-on-write backup of the stock bundle in `~/Library/Application Support/Discord Drover/Backups/`. It renames `Contents/MacOS/Discord` to `Discord_orig`, puts a small C launcher (`drover-launcher`) in its place, copies `libdrover.dylib` into `Contents/Frameworks/`, writes install metadata to `Contents/Resources/drover-install.conf`, and re-signs everything inside `Contents/` from the inside out.

Launching Discord runs `drover-launcher`, which reads `drover.ini`, sets `DYLD_INSERT_LIBRARIES` along with profile and proxy settings, and calls `execv` on `Discord_orig` in under 1 ms with no wrapper process left running.

For Discord Phoenix and Discord's Rust updater (`updater_client`), `libdrover.dylib` also spoofs `CFNetworkCopySystemProxySettings` and `SCDynamicStoreCopyProxies` when HTTP or SOCKS5 mode is active, and hooks `posix_spawn`/`execve` to keep Drover's environment on child processes and re-sign downloaded `UserData` binaries (`phoenix-*/Discord`, `discord_media`). Electron bundles receive Chromium proxy/profile flags; Phoenix/native bundles use environment variables and the spoofed macOS proxy APIs.

### <img src="docs/headings/h3-code-signing.svg" alt="Code signing on macOS 13-15 vs. macOS 26 / 27">

On all macOS versions (13 through 27), Drover automatically creates and trusts a 1-click Local Signing Certificate (`"Discord Drover Local Signing"`) during `Install` when Code Signing is set to `Automatic` and no certificate is found yet. Signing with a trusted certificate ensures macOS **Keybinds** (Input Monitoring / Accessibility), **Screen Sharing** (Screen & System Audio Recording), and **Microphone** permissions work cleanly with patched Discord and stay remembered across Discord updates.

Ad-hoc signing (`-`) is still available as an opt-in fallback under `Advanced & Troubleshooting -> Code Signing` on macOS 13–15, but ad-hoc signatures break macOS Input Monitoring and Screen Recording (because macOS pins the launcher binary's CDHash instead of the bundle identifier), and macOS 26 / 27 blocks ad-hoc signed copies of Electron/Discord or crashes the renderer.

> [!TIP]
> You have two ways to sign without a paid developer account:
> 1. Local signing certificate (default, no Xcode needed): click `Install` (or `Create Local Certificate` in the banner / `Advanced & Troubleshooting`) and approve the Touch ID / password prompt once so macOS trusts `"Discord Drover Local Signing"` in your login Keychain.
> 2. Free Apple Development certificate: if your macOS build insists on an Apple-issued cert, open Xcode -> `Settings -> Accounts`, sign in with any free Apple ID ($99 membership not required), go to `Manage Certificates -> + -> Apple Development`, and click `Install` again (pick `Always Allow` when Keychain prompts for `codesign`).

In Automatic mode, Drover picks the first valid signing identity in this order:

`Apple Development` -> `Developer ID Application` -> `Apple Distribution` -> `Discord Drover Local Signing` (auto-created on Install)

## <img src="docs/headings/h2-troubleshooting.svg" alt="Troubleshooting">

### <img src="docs/headings/h3-gatekeeper.svg" alt="Gatekeeper blocks Discord Drover">
Open `System Settings -> Privacy & Security` and click `Open Anyway`, or strip quarantine manually:

```bash
xattr -dr com.apple.quarantine "/Applications/Discord Drover.app"
```

### <img src="docs/headings/h3-keybinds-screenshare.svg" alt="Keybinds or Screen Sharing not working">
1. Open `Discord Drover`. If the signing certificate banner is visible (for example, if Discord was previously installed with ad-hoc signing or an older Drover build), click `Create Certificate & Reinstall` so Discord is signed with a trusted certificate and matching bundle identifier.
2. If permissions are still stale, expand `Advanced & Troubleshooting -> Permissions (Keybinds & Screen Sharing)` and click `Reset Permissions`, then quit and reopen Discord.
3. Use the `Input Monitoring`, `Accessibility`, and `Screen Recording` buttons (or open `System Settings -> Privacy & Security`) to make sure `Discord` is enabled under **Input Monitoring**, **Accessibility**, and **Screen & System Audio Recording**, then restart Discord.

### <img src="docs/headings/h3-microphone.svg" alt="Microphone does not pick up voice">
Check `System Settings -> Privacy & Security -> Microphone`, make sure `Discord` is enabled, and restart Discord.

### <img src="docs/headings/h3-rtc-connecting.svg" alt="Voice still stuck on RTC Connecting">
Open `Advanced & Troubleshooting -> UDP Voice Packet` in Discord Drover. Use `Import .bin...` to test a different `drover-packet.bin` (re-read on every new voice connection, no restart required), toggle the packet file off to test `0x00`/`0x01` only, or click `Restore Built-in` to revert.

### <img src="docs/headings/h3-discord-update.svg" alt="Drover stopped working after a Discord update">
Full Discord desktop updates replace the app bundle with a stock copy. Open `Discord Drover` (it will show `Not Installed`) and click `Install` again, or turn on `Auto-repatch after Discord updates (LaunchAgent)` under `Advanced & Troubleshooting -> Automatic Updates` (requires `Discord Drover.app` to be copied out of the DMG into `/Applications` or `~/Applications`). The LaunchAgent uses macOS `WatchPaths` (zero CPU while idle), never quits an open Discord session, and is automatically removed when you click `Uninstall`.

### <img src="docs/headings/h3-logs-files.svg" alt="Logs, files, and diagnostics">
Under `Advanced & Troubleshooting`, you can click `Open Support Folder`, `Open Debug Log` (`Cmd+Shift+L`), or `Copy Diagnostics` (proxy passwords are redacted). Debug logging is off by default; when turned on, `drover-launcher` writes shim logs to `drover-shim.log` even when Discord is launched from the Dock or Finder.

All Drover data lives in `~/Library/Application Support/Discord Drover/`:

| Path | Contents |
| --- | --- |
| `drover.ini` | Saved proxy config |
| `drover-prefs.conf` | Packet toggle and debug setting |
| `drover-packet.bin` | Active UDP prelude packet |
| `drover-shim.log` | Shim debug log (only created when debug logging is enabled) |
| `auto-repatch.log` | Auto-repatch LaunchAgent log (rotated at 256 KB) |
| `Backups/` | APFS backups of stock Discord bundles used by Uninstall |
| `UserData/` | Per-channel Discord profiles |

## <img src="docs/headings/h2-building-cli.svg" alt="Building, testing, and CLI">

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

<details>
<summary>Signed and notarized distribution (Developer ID)</summary>

```bash
UNIVERSAL=1 SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)" bash Scripts/build-app.sh
SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)" bash Scripts/package-dmg.sh
xcrun notarytool submit "build/Discord-Drover-macOS.dmg" --keychain-profile "notarytool-profile" --wait
xcrun stapler staple "build/Discord-Drover-macOS.dmg"
```

</details>

### <img src="docs/headings/h3-cli-installer.svg" alt="CLI installer">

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

### <img src="docs/headings/h3-ci-releases.svg" alt="CI releases">

`.github/workflows/build-macos.yml` builds universal (`arm64` + `x86_64`) `DiscordDrover`, `libdrover.dylib`, and `drover-launcher` on `macos-15-intel` (`macos-15` and `macos-26` selectable via manual dispatch), runs `test-shim.sh` and `test-discord-launch.sh`, and uploads `.dmg`, `.zip`, and `SHA256SUMS.txt`. Pushing a `v*` tag publishes a GitHub Release automatically.

## <img src="docs/headings/h2-credits.svg" alt="Credits">

Based on the Windows protocol and Direct-mode UDP handling in [hdrover/discord-drover](https://github.com/hdrover/discord-drover). Independent port, not affiliated with Discord Inc. or hdrover.

## <img src="docs/headings/h2-license.svg" alt="License">

MIT. See [LICENSE](LICENSE).
