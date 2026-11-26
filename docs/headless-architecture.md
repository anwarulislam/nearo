# A headless runtime for Nearo

Engineering review of commit `b4ed95c`. The goal is to let a logged-in Mac user pair a phone, use it from a browser or terminal, and close or omit the native interface while transfers, discovery, and device state continue.

### Implementation status

The first in-process milestone covers device listing, connection status, ringing a device, and sending clipboard text. The Mac UI, native controls, and browser route these commands to the current verified connection. Manual sends require a device ID. Automatic clipboard sync checks each connected device's sharing preference. The browser also exposes the directory at `GET /api/v1/devices` using the existing private session. [Device API](../Packages/NearoKit/Sources/NearoAPI/DeviceAccess.swift) · [Live adapter](../Nearo/Network/PeerNetworkRuntime.swift)

SMS history, pagination, and reply validation now run in NearoKit. The Mac and browser use the same per-device conversations. The transport checks the active connection and pairing before it accepts an SMS or completed attachment. Unpairing clears that phone’s history and attachment directory. Earlier builds stored attachments together without ownership metadata. Those files stay in the legacy cache and are never attached to a conversation by this version. [SMS history](../Packages/NearoKit/Sources/NearoCore/SMSHistory.swift) · [Two-phone integration tests](../NearoTests/SMSPluginTests.swift)

The photo library indexes the selected mount’s backing transport. It scopes metadata, thumbnails, display previews, and pending work to the device and pairing. The native gallery and browser share previews. A freshly paired device rebuilds its index on its next mount. [Photo library](../Nearo/Services/PhotoLibraryService.swift) · [Image loading](../Nearo/Services/PhotoThumbnailService.swift)

The foreground host now runs discovery, TLS pairing, device listing, ring, and targeted clipboard sends with the GUI closed. The native app uses the same network lifecycle and device command adapter in process. The foreground host keeps a separate identity, certificate pins, and preferences for each named profile. The foreground host can list shared phone folders and return thumbnails or display previews over SFTP. The CLI and browser share one preview service. Finder mounts, the native workspace, and SMS transport still run in the app. [Shared transport](../Nearo/Network/PeerNetworkRuntime.swift) · [Foreground service](../Headless/nearod/Service.swift)

## Run the foreground service

From the repository root, build once and start the service in a terminal.

```sh
swift build --scratch-path .build/headless
.build/headless/debug/nearod --profile development --web
```

In a second terminal, discover devices, request a pairing, and compare the verification code with the phone. For an incoming request, use the challenge UUID from `status` to accept or decline. A timeout, disconnect, or completed decision invalidates that request.

```sh
.build/headless/debug/nearo devices --json
.build/headless/debug/nearo pair --device DEVICE_ID
.build/headless/debug/nearo status
.build/headless/debug/nearo accept --device DEVICE_ID --challenge CHALLENGE_UUID
.build/headless/debug/nearo ring --device DEVICE_ID
printf 'Hello from Nearo' | .build/headless/debug/nearo clipboard --device DEVICE_ID
.build/headless/debug/nearo web
```

Enable **Filesystem expose** for Nearo in KDE Connect and grant access to the storage you want to browse. In the private browser console, choose **Browse files** on the connected phone, then a folder or photo. In Terminal, use the paths printed by the listing. An empty path lists the storage root. Phones sharing several volumes show a folder for each volume.

```sh
.build/headless/debug/nearo files list --device DEVICE_ID
.build/headless/debug/nearo files list --device DEVICE_ID DCIM/Camera --json
.build/headless/debug/nearo photos preview --device DEVICE_ID 'DCIM/Camera/example.jpg' --output preview.jpg
```

`photos preview` writes a JPEG up to 2048 pixels on its longest edge. Add `--thumbnail` for a grid image or redirect stdout to a file. The host checks the current pairing and file metadata before returning bytes. Its memory and disk caches are scoped by profile, device, pairing, path, file revision, and rendition size. Set `NEARO_PHOTO_TIMING=1` when starting the host to log the size and duration of each original transfer.

The CLI defaults to the `development` profile. Pass `--profile NAME` on both executables to select another. The `web` command prints a private loopback URL when the service was started with `--web`. Closing the browser or ending a CLI invocation leaves discovery and pairing active. Ctrl-C in the service terminal stops the host. To test two service instances on one Mac, use `--local-only` to restrict peer traffic to loopback and use `connect --device ID --host 127.0.0.1 --port PORT` with the other profile’s ID and port from `status`.

Run `python3 scripts/test-headless.py` for a two-process TLS test with temporary profiles and `swift test --package-path Packages/NearoKit` for the core tests. For a physical-device photo timing, launch the native development app with `NEARO_PHOTO_TIMING=1 scripts/dev.sh` and open a camera photo. The terminal reports successful direct reads by transport, original size, and time to the display preview. Open the same photo again to measure a cached reopen. [Photo preview](../Nearo/Views/Main/PhotosPane.swift)

## Where the dependency runs today

The SwiftUI app starts discovery, the share inbox, updates, drive mounting, and web access. Its observable app model also classifies devices by trust and connection state, loads history, starts photo scans, publishes the Share extension's device list, and tells the drive controller which phones to mount. Removing the window code alone would leave essential background work in a view model. [App startup](../Nearo/NearoApp.swift#L75) · [Device reconciliation](../Nearo/ViewModels/NearoAppModel.swift#L164)

The browser already shares many native actions. Its dependency is a mutable `DeviceViewModel` with optional callbacks, artwork as `NSImage`, and a draft recipient. The HTTP adapter builds page-specific dictionaries, opens a Mac file picker to send files, and uses the photo download service for local saves. In the opposite direction, an incoming call packet can construct a native call card. These are concrete dependencies to cut. [Device model](../Nearo/ViewModels/DeviceViewModel.swift#L36) · [Web actions](../Nearo/Web/WebWorkspace.swift#L202) · [Photo downloads](../Nearo/Services/PhotoSource.swift) · [Telephony](../Nearo/Plugins/TelephonyPlugin.swift#L70)

## Findings to fix first

| Priority | Finding and consequence | Change |
| --- | --- | --- |
| Fixed | Two phones could merge unrelated conversations when their Android thread IDs matched. | History, paging, SIM selection, replies, and attachment files use the verified sender or destination. [SMS adapter](../Nearo/Plugins/SMSPlugin.swift) |
| Fixed | A display-name mount lookup and path-only thumbnail keys could show another phone’s photo. | The drive registry supplies the mount and transport. The index rebuilds from directory listings, and both clients reuse device-, revision-, and size-specific images. [Photo tests](../NearoTests/PhotosTests.swift) |
| High | The menu's explicit Send Clipboard action broadcasts to every eligible device. The web action and Control Center target one device. A user selecting one phone can send the clipboard to several. [Menu](../Nearo/Views/MenuBarView.swift#L95) · [Action wiring](../Nearo/ViewModels/NearoAppModel.swift#L305) · [Control Center](../Nearo/Controls/NativeControlIntent.swift#L50) | Give manual sends a required device ID. Keep automatic synchronization as an explicit broadcast operation with per-device preferences. |
| High before release | The packaging script and release workflow sign ad hoc. The signing guide promises a fixed certificate. When the running app has no signer certificate, the verifier accepts a valid bundle seal without establishing Nearo's publisher identity. [Packaging](../scripts/release.sh#L77) · [Release workflow](../.github/workflows/release.yml#L81) · [Verifier](../Nearo/Updates/BundleSignature.swift#L25) · [Signing guide](signing.md) | Use one release packaging path with an explicit signer. Require a trusted publisher for in-app installation, offer manual download when that identity is unavailable, and test the packaged artifact against the shipping update policy. |
| Privacy | Clipboard sync logs the leading text in both directions. A notification reply path logs the reply itself. The logger prints and appends to a fixed temporary file. [Clipboard](../Nearo/Plugins/ClipboardPlugin.swift#L53) · [Replies](../Nearo/Plugins/NotificationPlugin.swift#L492) · [Logger](../Nearo/Utils/NearoLog.swift#L9) | Log operation, outcome, and byte count. Omit message and clipboard contents. |

## Duplication worth removing

A content-hash scan found no byte-identical tracked Swift files. Exact file matches include icon renditions at equivalent pixel sizes, asset catalog metadata, and the two widget/control extension plists. The higher-value work is removing decisions that two callers can make differently.

| Repeated decision or definition | Owner after extraction |
| --- | --- |
| Both sides of the Share handoff declare the pasteboard names, notification name, and eight field keys. The device list is encoded and decoded as dictionaries. [Writer](../NearoShare/ShareHandoff.swift#L11) · [Reader](../Nearo/Services/ShareInbox.swift#L17) | One shared extension-safe contract and round-trip fixture. Preserve today's wire names during migration. |
| SwiftUI and web each create a command copy and validate edits. Native validation trims whitespace, while the Swift web handler checks raw emptiness. Both also wire the Shortcuts preference to a refresh. [Native editor](../Nearo/Views/Main/CommandsPane.swift#L95) · [Web handler](../Nearo/Web/WebWorkspace.swift#L272) | One command catalog with create, edit, duplicate, and delete operations. A settings service owns each preference's side effects. |
| Media state projection and the volume setter both decide whether the target is the active player or an output sink. A player can be present before its now-playing state arrives. [Projection](../Nearo/ViewModels/NearoAppModel.swift#L426) · [Setter](../Nearo/Services/NearoService.swift#L534) | Resolve the volume target once per device. Use the result for both the displayed level and the write. |
| The packet and payload channels repeat socket callbacks and TLS context setup. Their short-read and would-block behavior differs. [Packet connection](../Nearo/Network/DeviceConnection.swift#L11) · [Payload connection](../Nearo/Network/PayloadTransfer.swift#L91) | Consolidate common configuration in the existing `SocketTLS` after characterizing partial I/O, EOF, timeouts, and peer verification for each channel. This can ship independently of the UI work. |
| Two native helpers use the same battery symbol thresholds. [BatteryLabel](../Nearo/Views/Components/DesignSystem.swift#L52) · [DeviceSymbols](../Nearo/Views/Components/Glass.swift#L275) | Keep one presentation helper if both callers survive cleanup. Keep SF Symbols in the client. |

## Target architecture

```mermaid
flowchart LR
    Mac["SwiftUI / menu"] --> IPC["Local client API"]
    CLI["nearo CLI"] --> IPC
    Extensions["Intents / Share"] --> IPC
    Browser["Browser"] --> Web["Opt-in loopback HTTP"]
    Web --> Core["NearoCore in nearod"]
    IPC --> Core
    Core --> Ports["Device transport, storage and Mac capability interfaces"]
    Ports --> KDE["KDE Connect plugins / SFTP / ADB"]
    Ports --> OS["macOS adapters"]
    Core --> Snapshot["Read-only widget snapshot"]
```

- **NearoAPI** is a small Swift package target with typed identifiers, commands, queries, results, and events. For example, sending clipboard text takes an explicit device and text. Ringing an offline phone returns a typed error. Transfers return an operation ID with progress and a terminal result. Each client owns navigation, formatting, and drafts.
- **NearoCore** owns feature behavior, per-device state, trust and capability checks, and cancellation. Queries return immutable `Sendable` values. Mutations revalidate the target at execution time. Events identify the device and feature that changed. A reconnecting client can request a fresh snapshot. Commands configured on the Mac remain a Mac-level catalog.
- **Adapters** implement packet I/O, credential and preference storage, media, Bluetooth, pasteboard, notifications, and drive mounting. Reuse the existing `NearoPlugin` and actor-based `PhoneFileTransport` seams. Emit a call event once so call history, media pausing, and the optional floating card can each consume it. The core can build and run tests with Foundation and fake adapters. [Plugin interface](../Nearo/Plugins/PluginProtocol.swift#L8) · [File transport](../Nearo/Files/PhoneFileTransport.swift#L15)
- **nearod** is the sole per-user owner of discovery sockets, device sessions, stores, and mounts. Start with a foreground executable usable from Terminal. For the installed app, prototype a bundled LaunchAgent with the project's actual release signature. Validate Bluetooth, Accessibility, notifications, and login-item approval under that identity. Surface a permission-required result with a recovery action when macOS needs the user. [Apple's LaunchAgent example](https://developer.apple.com/documentation/servicemanagement/updating-your-app-package-installer-to-use-the-new-service-management-api)
- **Clients** call the same feature handlers. Use a user-private Unix socket for the CLI and Mac app, and verify extension sandbox access before choosing direct IPC or a narrow host bridge for each extension. The CLI can start the service and obtain a private browser link with the GUI closed. Preserve the web listener's opt-in, loopback, bearer-token, Host, and Origin checks. Disabling web access ends browser sessions while local IPC remains usable. [Existing web boundary](../Nearo/Web/WebAccess.swift#L267)

For example, a proposed `nearo files send --device <id> photo.jpg`, a browser upload, and a Finder share would each submit an input stream to the same transfer operation. The caller gets a transfer ID once Nearo accepts the input and can observe bytes sent, completion, or failure. Only the native client presents a Mac file picker. A CLI script can use `nearo devices --json` to choose its target independently of the selection in any window.

## Migration and acceptance

| Step | Deliverable | Acceptance test |
| --- | --- | --- |
| 1. Protect the current behavior | Add two-phone fixtures for colliding SMS thread IDs, identical photo paths and display names, and manual clipboard targeting. Fix the ownership issues above. Inventory existing operations across views, web actions, plugins, Intents, Share, and widgets. Record which operations need pairing, connectivity, or macOS permission. | Each phone sees its own data. Disconnecting, unpairing, or re-pairing one phone cannot redirect a command or republish stale asynchronous results. |
| 2. Extract one end-to-end feature | Add API and core targets. Start with device listing, status, ring, and targeted clipboard. Inject one in-process implementation into the existing app. Adapt the menu, web handlers, and applicable Intents to it. Keep existing browser routes compatible. | The same fixture produces the same target, result, and error on every client. The core tests run via `swift test` without an app host, windows, Keychain access, or a live phone. |
| 3. Run that feature with the GUI absent | Add the foreground agent, local IPC, CLI, and pairing challenge API. Extract explicit runtime startup and shutdown. Exercise the new host in an isolated profile while the shipping app uses the in-process implementation. Give the browser and CLI the same request identity for accepting or declining a pending pair. | Start the agent alone. List devices, complete a pairing challenge, ring a phone, and inspect state from the CLI and browser. A superseded pairing request returns an error. Closing either client leaves the device session alive. |
| 4. Migrate the remaining features | Move messages, contacts, calls, notifications, media, preferences, command catalog, and transfers behind the contract. Expose file listing and reads through the existing transport. Browser uploads and CLI file arguments feed a streaming transfer service. Return photo bytes for browser download and let native Save/Reveal remain client actions. Expose status/commands for input, presentation, and update features where the host supports them. | In the feature inventory, every operation has a headless command, query, or observable event. Interface gestures map to an underlying operation. Permission denial, unavailable capabilities, interrupted transfers, and offline reads have tested outcomes. |
| 5. Switch the shipping app to the agent | Package the agent and move widget publishing, share delivery, and background services off app-model lifetime. Point it at the existing device identity, pinned certificates, preferences domain, and offline stores. Drain the old runtime before the agent starts. Preserve that single-owner rule on rollback. Move native views to disposable projections of core state. | Build and exercise the CLI and web host with the GUI target excluded. Upgrade an existing paired install without re-pairing. Quit the GUI during a transfer and verify completion. Restart the agent and verify reconnection, widget freshness, and clean drive shutdown. |

SMS ingestion now sorts each affected thread once per packet and publishes once for the batch. Measure a large sync and the cost of polling the browser state every 3.5 seconds. Add the core suite and a headless integration job to CI. The current CI workflow builds both architectures on the `build` branch, and the existing unit test target requires the app executable. Keep live-phone tests opt-in and run the existing browser and native-adapter tests separately. [SMS ingestion](../Packages/NearoKit/Sources/NearoCore/SMSHistory.swift) · [Subscriptions](../Nearo/ViewModels/NearoAppModel.swift#L130) · [Browser polling](../Nearo/Web/NearoWeb.js#L1346) · [CI](../.github/workflows/ci.yml#L3) · [Hosted test target](../Nearo.xcodeproj/project.pbxproj#L747)

Give extracted targets explicit actor isolation. The app target defaults to the main actor in Swift 5 language mode. The test build already reports isolation warnings for the NFS server's weak reference and concurrent captures of ADB process output. Keep main-actor isolation on the macOS adapters that require it and give transport state a single owner. Enable strict concurrency on each new target as it is introduced. [App build settings](../Nearo.xcodeproj/project.pbxproj#L670) · [NFS callback](../Nearo/Files/NFS/PhoneNFSServer.swift#L127) · [ADB output](../Nearo/Files/ADBTransport.swift#L88)
