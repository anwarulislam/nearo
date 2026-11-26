<p align="center">
  <img src="Nearo/Assets.xcassets/AppIcon.appiconset/icon_512x512.png" width="112" height="112" alt="Nearo app icon" />
</p>

<h1 align="center">Nearo</h1>

<p align="center">
  <strong>The ultra-lightweight, native macOS companion for Android.</strong><br />
  Notifications, inline replies, SMS sync, incoming calls, Finder phone drive, clipboard, and remote media — rebuilt natively in Swift & SwiftUI at less than 4&nbsp;MB.
</p>

<p align="center">
  <a href="https://github.com/anwarulislam/NearoDev/releases/latest"><img src="https://img.shields.io/github/v/release/anwarulislam/NearoDev?style=flat-square&color=2e6bf0&label=download" alt="Latest release" /></a>
  <img src="https://img.shields.io/badge/macOS-15%2B-black?style=flat-square" alt="macOS 15 or later" />
  <img src="https://img.shields.io/badge/Apple%20Silicon%20%26%20Intel-supported-black?style=flat-square" alt="Apple Silicon and Intel" />
  <img src="https://img.shields.io/badge/license-GPL--2.0-3b8f4a?style=flat-square" alt="GPL-2.0" />
</p>

<p align="center">
  <img src="docs/images/hero.jpg" alt="Nearo's main window and menu bar popover on macOS" />
</p>

**Nearo** brings Android and macOS together the way Apple designed Mac apps to feel. Built entirely with Swift and SwiftUI on top of the open **KDE Connect** protocol, Nearo connects directly to your phone without bloated Qt dependencies, D-Bus background daemons, or electron wrappers.

Pair once. Whenever your phone is nearby or connected to your Tailscale network, it appears automatically in your Mac's menu bar.

On macOS 26 or later, open **Control Center → Edit Controls** and search for **Nearo** to add Ring Phone, Send Clipboard, Send Files, or Play or Pause. Add **Switch Device** to open the device picker or **Now Playing on Phone** to open the selected device’s track, playback, volume, and seek controls.

Right-click the desktop, choose **Edit Widgets**, and add **Nearo → Device Status**. The small size shows connection and battery, and the medium size also shows playback. Right-click each copy and choose **Edit Widget → Device** to pin a paired device or select **Follow Nearo**.

---

## ⚡ Compare Features: Nearo vs Official KDE Connect

Nearo isn't just a skin — it's a complete ground-up native redesign that dramatically surpasses the official KDE Connect macOS port in performance, system integration, and feature set:

| Feature / Capability | **Nearo** (Native macOS) | **Official KDE Connect** (macOS) |
| :--- | :--- | :--- |
| **Technology & Architecture** | Pure native Swift & SwiftUI | Qt 5/6, QML, KDE Frameworks, kded5 |
| **Download & Install Size** | **~2.8 MB** disk image / **4.3 MB** app | ~87 MB download / **~370 MB** installed |
| **Idle Memory Consumption** | **~23 MB RAM** | 150 MB – 300 MB RAM |
| **Idle CPU Usage** | **0.0% CPU** (event-driven BSD sockets) | 1% – 5% continuous polling wakeups |
| **macOS Native UI & Themes** | Liquid Glass, Apple Sequoia materials, native Dark/Light mode | Linux Qt styling, non-standard window frame |
| **Notification Center Banners** | Native macOS banners with app icons and sender avatars | Generic desktop notification alerts |
| **Direct Inline Reply** | ✅ Type & send reply directly from banner (SMS, WhatsApp, Signal) | ❌ Broken / requires opening app window |
| **Smart 2FA / OTP Detection** | ✅ Auto-detects 2FA verification codes with 1-click "Copy Code" HUD | ❌ Not available |
| **Phone as Finder Drive** | ✅ Mounts phone storage directly in Finder (NFS/SFTP loopback) | ❌ Requires complex KIO / broken FUSE setup |
| **Messages (SMS/MMS)** | ✅ macOS Messages-style dual-pane UI with contact photos & dual-SIM support | ❌ Basic Linux SMS interface without photo sync |
| **Incoming Call HUD** | ✅ Floating glass caller card with contact photo & silence ringer action | ❌ Plain alert text banner |
| **Smart Call Media Pausing** | ✅ Auto-pauses Mac media (Music, Spotify, Podcasts) when call rings | ❌ No auto-pause on ring |
| **Share Menu Extension** | ✅ Native system Share Sheet ("Send with Nearo") across macOS | ❌ Drag & drop into window only |
| **Away Lock** | ✅ Automatically locks Mac when you step away with your phone | ❌ Not available on macOS |
| **Tailscale Remote Mesh** | ✅ Zero-config cellular/remote sync via Tailscale out of the box | ❌ Requires manual router port forwarding |
| **Instant Pair Migration** | ✅ Automatically imports existing KDE Connect paired keys & certs | ❌ Manual re-pairing required |
| **Daemon Dependencies** | **Zero** external daemons (single standalone self-contained binary) | Requires D-Bus daemon session running |

---

## 🚀 Key Features

- **Rich Notifications & Inline Replies:** Phone notifications mirror directly to macOS Notification Center. Reply inline to SMS, WhatsApp, Signal, or Telegram directly from the notification banner without touching your phone. Dismissing an alert on your Mac clears it from your phone.
- **Smart 2FA / OTP Code Detection:** When a banking, login, or verification SMS arrives, Nearo detects the one-time passcode and offers a 1-click **Copy Code** button or copies it directly to your clipboard.
- **Phone Mounted as a Finder Drive:** Browse your Android phone's photos, downloads, and storage volumes right inside Apple Finder as a native drive. Stream videos directly without waiting for a full file download.
- **Dedicated Messages Studio:** Dual-pane SMS & MMS viewer with contact avatar resolution, search, and dual-SIM selector with carrier labelling.
- **Call history.** Open **Calls** in the Mac or browser workspace to see the last 200 calls. To sync earlier calls, pair the phone in macOS Bluetooth settings and allow contact and call history sharing for this Mac on the phone. Nearo also records live call events from KDE Connect. The history stays available offline and is removed when you unpair.
- **Incoming Call Glass HUD:** When your phone rings, an interactive caller card appears in the top corner with the caller's photo. Click **Silence** to mute your phone ringer immediately. Currently playing Mac media (Apple Music, Spotify, YouTube) pauses automatically during the call.
- **Bidirectional Clipboard & Media Sync:** Universal copy and paste between Mac and phone. Control phone media playback and volume from your Mac, or control Mac playback from your Android lockscreen.
- **Native Share Extension:** Right-click any file, photo, or link and select **Share › Nearo** to beam it directly to your phone.
- **Away Lock:** Nearo senses when your phone leaves Bluetooth/Wi-Fi proximity and automatically locks your Mac screen.
- **Trackpad & Presentation Remote:** Use your phone screen as a low-latency multi-touch touchpad with smooth scrolling, keyboard typing, and presentation laser pointer overlay.
- **Tailscale Cellular Sync:** Connect to your phone from anywhere over LTE/5G when both devices are logged into your Tailscale network.

<p align="center">
  <img src="docs/images/messages.jpg" alt="Nearo Messages view with a reply from a notification banner" />
</p>

---

## Open Nearo in a browser

In **Settings → General → Web access**, turn on **Serve Nearo in a browser** and choose **Open in Browser**. Use **Copy private link** to open the workspace in another browser on the same Mac. The seven device sections use live app data. You can send messages, reply to notifications, save photos, run your configured commands, and choose files with the Mac file picker.

Settings shows the domain and the loopback IP address. Both open the workspace at the domain. Nearo uses `http://nearo.local/` when port 80 is free or a local reverse proxy forwards that hostname to `127.0.0.1:8765` with the original Host header. For the built-in Apache server, select **Use Apache for a portless address** in Nearo Settings. Nearo checks for a working route first. macOS requests administrator approval only if you choose this option and installation is needed. Turn it off to use the direct port again. A [sample virtual host](docs/nearo-apache.conf) is available for manual setups.

Web access is off by default. Closing the main window keeps the web workspace available while Nearo runs in the menu bar. Turning the setting off or quitting Nearo ends the session. Use the new private link in Settings the next time the server starts.

Local clients can list devices with `GET /api/v1/devices` on the domain and port in the private link. Send the link's fragment as an `Authorization: Bearer <token>` header. The JSON array includes each device's ID, name, type, connection status, and last-seen time when available.

## 📥 Download & Installation

### Option 1: Direct Download (DMG)

Download the disk image for your Mac architecture from the **[Releases Page](https://github.com/anwarulislam/Nearo/releases/latest)**:

| Mac Model | Processor / Architecture | Release File |
| :--- | :--- | :--- |
| **Apple Silicon** | M1, M2, M3, M4 and newer | `Nearo-<version>-AppleSilicon.dmg` |
| **Intel** | Intel Core i5, i7, i9, Xeon | `Nearo-<version>-Intel.dmg` |

Drag **Nearo.app** into your `/Applications` folder.

> [!NOTE]
> Nearo is open source and self-signed. If macOS displays an "unidentified developer" prompt the first time you open it, go to **System Settings → Privacy & Security**, scroll down to **Security**, and click **Open Anyway**, or run in Terminal:
> ```bash
> xattr -cr /Applications/Nearo.app
> ```

### Option 2: On Your Android Phone

Install the free **KDE Connect** companion app on your phone:
- **Google Play:** [KDE Connect on Google Play](https://play.google.com/store/apps/details?id=org.kde.kdeconnect_tp)
- **F-Droid:** [KDE Connect on F-Droid](https://f-droid.org/packages/org.kde.kdeconnect_tp/)

---

## 🔗 Connection & Pairing

1. Ensure your Mac and phone are on the same Wi-Fi network (or both connected to your Tailscale tailnet).
2. Open **Nearo** on your Mac — the Nearo glyph appears in your menu bar.
3. On your phone, open **KDE Connect**. Your Mac will appear in the device list.
4. Tap your Mac and select **Request Pairing** (or click **Pair** on the Nearo incoming pair request popup).
5. Verify the matching confirmation key, and you're connected!

*Already have KDE Connect installed on your Mac?* Nearo automatically detects and imports your existing paired devices and encryption keys from `~/Library/Preferences/kdeconnect` so you don't even have to re-pair!

---

## 🛠️ Building from Source

Nearo requires **Xcode 26+** and macOS 15+. It has zero third-party package manager dependencies.

```bash
# Clone repository
git clone https://github.com/anwarulislam/Nearo.git
cd Nearo

# Build and run tests
xcodebuild test -project Nearo.xcodeproj -scheme Nearo -destination "platform=macOS"

# Build the Release application
./build_native_app.sh

# Or build the release DMGs for both Apple Silicon and Intel
./scripts/release.sh

# Run the app in dev mode, attached to the terminal (close it or Ctrl+C
# and the app quits). --watch rebuilds and restarts on source changes;
# extra args like -NearoDemoData pass through
scripts/dev.sh
```

---

A foreground service and CLI are available from source for device listing, pairing, ringing, sending clipboard text, browsing shared folders, and opening photo previews with the GUI closed. The service uses its own development profile. [Run the foreground service](docs/headless-architecture.md#run-the-foreground-service)

## 🔒 Privacy & Security

- **Direct End-to-End Encryption:** All socket connections and file transfers use TLS encryption.
- **Zero Cloud / Zero Telemetry:** Nearo runs 100% locally on your network. No external servers, no tracking, no analytics.
- **Device Key Pinning:** Cryptographic certificates are pinned upon pairing to prevent man-in-the-middle attacks.

---

## 👤 Author & Credits

Created by **[Anwarul Islam](https://github.com/anwarulislam)**  
Website: **[anwar.bd](https://anwar.bd)**  
Email: `anwaarulislaam@gmail.com`  
Repository: [github.com/anwarulislam/Nearo](https://github.com/anwarulislam/Nearo)

Nearo is open source software distributed under the **GPL-2.0** license, compatible with the KDE Connect protocol. Nearo is an independent native macOS project and is not affiliated with the KDE project.
