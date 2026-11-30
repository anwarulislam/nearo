# Running Nearo without the native UI

The service bundled in the Mac edition owns phone discovery, connections, pairing, plug-ins, message history, transfers, phone drives, widget publishing, browser access, and update checks. One service can serve several clients. Starting it from a terminal creates no Nearo window or menu bar item. Opening the native app attaches to it. Quitting the last client leaves the service running.

## Start and stop

Build with `scripts/dev.sh --build-only`, then run the bundled CLI. Here is a shell function for the rest of these examples.

```sh
nearo() { .build/Build/Products/Debug/Nearo.app/Contents/Helpers/nearo "$@"; }
nearo service start
nearo status --json
nearo service stop
```

Use `nearo service run` to keep the service attached to a terminal and see startup errors. Ctrl-C stops it and drains its phone mounts. The installed CLI finds its enclosing app bundle. A CLI built with SwiftPM accepts an explicit bundle with `nearo service run --app /path/to/Nearo.app`. Quit a pre-service version of Nearo before starting the new one so it can release the phone connections.

The runtime uses the existing macOS app identity, pairing store, and permissions. Phone features that use Bluetooth, the clipboard, notifications, Finder, or Accessibility require the appropriate macOS login session and permissions. A paired phone must also grant the corresponding Android permissions. Nearo can run with its window closed throughout a session. First-time macOS permission prompts still require user interaction.

## Pair and operate a phone

Find the device ID in `devices`. For pairing, compare the codes on both sides. An incoming request includes a challenge UUID in `status`.

```sh
nearo devices --json
nearo pair --device PHONE_ID
nearo status
nearo accept --device PHONE_ID --challenge CHALLENGE_UUID
nearo state contacts --device PHONE_ID
nearo state messages --device PHONE_ID --thread THREAD_ID
nearo action sms --device PHONE_ID --id THREAD_ID --text 'See you soon'
nearo action volume --device PHONE_ID --text 0.5
nearo action remoteInput --device PHONE_ID --text '{"key":"Hello"}'
nearo files list --device PHONE_ID DCIM/Camera
nearo photos preview --device PHONE_ID DCIM/Camera/photo.jpg --output photo.jpg
nearo send-files --device PHONE_ID "$PWD/document.pdf"
nearo state preferences --device PHONE_ID
nearo setting receiveFolder "$HOME/Downloads" --device PHONE_ID
nearo setting web true
nearo web
```

`state` prints JSON. Use it for calls, notifications, photos, transfers, commands, SIMs, media, drives, settings, web access, and updates. For ordinary shell access to phone files, run `nearo action mount --device PHONE_ID` and read the mount path from `nearo state drives`. The CLI browser and Finder share the configured SFTP or ADB transport. Use `nearo action eject --device PHONE_ID` to finish.

Actions return a nonzero exit status on rejection. Acknowledgement for a transfer or sync means the service accepted the request. Read its state for progress. The private browser link includes a credential. Treat its output accordingly.

## Code ownership

| Location | Responsibilities |
| --- | --- |
| `Packages/NearoKit/Sources/NearoAPI` and `NearoCore` | Shared Swift device types and operations, the Swift SDK’s message-history API, storage and photo contracts. |
| `Packages/NearoKit/Sources/LocalControl` | Versioned workspace snapshots, Swift clients for framed requests and replies, and service startup. |
| `Nearo/Runtime` | Desktop service lifecycle, workspace commands and queries, state projection for native clients, and macOS presentation events. |
| `Nearo/Network`, `Plugins`, `Services`, and `Files` | Protocol and macOS integrations used by the service. |
| `Nearo/Views` and `Nearo/Web` | Shared HTML, CSS and JavaScript workspace, a local WebKit host, and native Mac presentation. The desktop window uses a private bridge even when browser access is disabled. Browser actions and CLI actions share the workspace command handler. |
| `rust/src/control.rs`, `service.rs`, and `cli.rs` | Rust CLI, private IPC listener, peer ownership checks and framed responses. The SwiftPM CLI entry delegates to the same Rust executable. |
| `rust/core` | Shared discovery, identity decoding, pairing decisions and verification codes, SMS, SIM routing, vCards, call history, clipboard and theme palettes. |
| `rust/src/phone.rs` and `clipboard.rs` | C interfaces used by the Mac app and its protocol harness. |
| `rust/desktop` | Standalone Rust desktop and browser host for macOS, Windows and Linux, including LAN transport, mutual TLS, trust persistence, file transfers, SFTP photos and the loopback workspace API. |

The native client and the service run as separate processes from the same signed executable. The `--serve` entry point starts a macOS event loop without starting SwiftUI. Both processes currently link the macOS frameworks and share some observable model types. The local Unix socket accepts only the same user, in a private directory, and allows a single owner per profile. The native client sends commands to that socket and reads snapshots. It owns UI selection, drafts, windows, and file pickers. The optional browser listener stays on loopback.

## Standalone host

Run `cargo run --locked -p nearo-desktop -- --browser` to start the Rust service and open the printed link in a browser on that computer. Omit `--browser` to open the same assets in a desktop window. Each process owns its profile exclusively. Use `--profile-dir DIRECTORY` for an isolated identity and `--local-only` for loopback-only networking with clipboard monitoring disabled. The default standalone profile is `Nearo/desktop` in the OS's local application data directory. The native Mac edition continues to use its existing keychain, preferences, and private CLI socket.

## Development profiles and tests

The source-built `nearod` starts the full service by default. A named development profile runs the smaller protocol harness with a separate identity and store. Its loopback mode lets two real peers exercise the wire protocol on one Mac.

```sh
cargo fetch --locked
swift run --scratch-path .build/headless nearod --profile development --local-only
swift run --scratch-path .build/headless nearo --profile development status
swift test --package-path Packages/NearoKit
python3 scripts/test-headless.py
xcodebuild test -scheme Nearo -destination 'platform=macOS' -parallel-testing-enabled NO
```

The Xcode suite includes a native-client/CLI integration test against a separate service with synthetic phone data. The headless test covers discovery by address, TLS, pairing, disconnects, and actions in isolated profiles. It also pairs the standalone Rust service with the existing Mac peer. `cargo test --locked -p nearo-core -p nearo-desktop` includes an end-to-end Rust pairing, SMS and encrypted file-transfer test.
