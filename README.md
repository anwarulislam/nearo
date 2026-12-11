# Nearo

**Your Android, on your desktop.** Nearo connects to Android phones using the KDE Connect protocol. The macOS, Windows and Linux apps run the same Rust host and display the same HTML and CSS workspace as the browser. On macOS, the app also includes a menu bar popover, a Finder drive and a Share extension.

![Nearo workspace with a paired Pixel](docs/screenshots/overview.jpg)

[Website](https://anwar.bd/nearo/) · [Published releases](https://github.com/anwarulislam/nearo/releases) · [Launch gallery](docs/features.md)

## Connect a phone

1. On Windows, run **Nearo-Setup.exe** and open Nearo from Start. The installer adds the `nearo` command to your user PATH. Open a new terminal and run `nearo status` to check the connection. On macOS, install the disk image for your processor. On Linux, extract the desktop package and run `nearo-desktop`.
2. Open Nearo for Android or KDE Connect on the phone. Connect both devices to the same network. KDE Connect is available on [Google Play](https://play.google.com/store/apps/details?id=org.kde.kdeconnect_tp) and [F-Droid](https://f-droid.org/packages/org.kde.kdeconnect_tp/).
3. Select a nearby phone or enter its network address. Compare the verification codes on both devices and accept.

**Upgrading an existing Mac installation** — quit the old app and its service, then open the new app under the same macOS account. The bundled host reads the original Mac device ID, TLS certificate, private key and saved phone certificate pins. It also imports supported preferences, saved commands, contacts and call history. The original identity files stay in Application Support. If the existing identity or pairing archive is damaged, startup reports the problem so you can restore it before creating a new identity. Opening the packaged Mac app exercises this upgrade path. A Cargo run uses a separate development profile.

## Workspace and Mac integrations

- Read and send SMS, browse contacts, review call history, reply to supported notifications and copy verification codes.
- Transfer files, share clipboard text, browse phone photos, control phone media and ring the phone. The last photo index and previously viewed thumbnails remain available offline for each paired phone. Storage access uses folders the phone grants through KDE Connect. For a phone already authorized for Android wireless debugging, choose ADB under Settings → Devices and enter its address and port. Nearo uses Android platform tools for this connection and can fall back to the phone’s SFTP export.
- Define commands in the desktop window and run them from a paired phone. Local command definitions run with your desktop account’s permissions.
- Choose the theme, light or dark appearance and reduced motion in Settings. The desktop and browser share those preferences.
- On macOS, use the menu bar for phone selection, battery, ringing, clipboard, file sharing and media. Finder mounts phone storage through the system WebDAV client and the selected phone storage connection. Turn on **Settings → Permissions → Finder menu** to send files from Finder’s context menu. The macOS share sheet can send files, links and text. Desktop widgets and Control Center extensions were removed in the Rust migration.
- Open **Settings → General → Open in browser** for the private loopback workspace. The link’s fragment is a credential. The service authenticates API calls with a bearer token.

The Rust host uses LAN, Bonjour, manual addresses and optional Tailscale for phone connections. Bluetooth call-history import on macOS uses the paired phone’s phone book service. The previous experimental Bluetooth packet listener and optional Apache browser address were retired. Desktop notifications, clipboard, file sharing, phone media controls and the browser workspace are available across platforms. Finder, Apple Shortcuts, Mac playback and volume, and Mac input controls use macOS system services.

## Build and run

Use a current stable Rust toolchain. Windows uses the system WebView2 runtime. On Ubuntu 24.04, install the build dependencies with `sudo apt install build-essential pkg-config libwebkit2gtk-4.1-dev libxdo-dev libssl-dev`. The Mac build needs Apple’s command-line tools, including the macOS SDK, Clang and signing tools. Cargo builds the host and CLI. The Mac build statically links its SSH crypto dependency.

```sh
cargo run --locked -p nearo-desktop
cargo run --locked -p nearo-desktop -- --browser
```

The first command opens the desktop window. The second prints a private link for a browser on the same computer. Use `--profile-dir DIRECTORY --local-only` to exercise the host with an isolated identity and loopback-only phone networking.

On macOS 15 or later, build the app and both architecture-specific installers from the checkout.

```sh
rustup target add aarch64-apple-darwin x86_64-apple-darwin
scripts/dev.sh --build-only
scripts/release.sh
```

The Debug app appears in `.build/Build/Products/Debug/Nearo.app`. Release packaging writes disk images and updater ZIPs to `dist/`, verifies the app signatures and disk images, and checks each installer against a **5,000,000-byte** limit. Local builds use ad-hoc signing by default. Each push to `rust` publishes a GitHub prerelease after the Windows, macOS and Linux CI jobs succeed. It includes the Windows x64 installer, an Apple Silicon disk image for macOS 15 or later, and a Linux x86-64 tarball built on Ubuntu 24.04. The release notes include SHA-256 digests for all three downloads.

On Windows, install Inno Setup 6.3 or newer and Python 3, then build the installer in `dist/` with these commands.

```powershell
cargo build --locked --release -p nearo-desktop -p nearo --bins
python scripts/build-windows.py
```

The bundled Mac CLI can start a service without a window. Run `/Applications/Nearo.app/Contents/Helpers/nearo widget-status --json` to read paired-device status without launching Nearo. See the [service guide](docs/headless-architecture.md) for commands, protocol tests and profile locations.

## Credits

Created by [Anwarul Islam](https://github.com/anwarulislam). Nearo is independent of the KDE project and uses the KDE Connect protocol. See the [project license](LICENSE) and [MediaRemoteAdapter license](Vendor/MediaRemoteAdapter/LICENSE).
