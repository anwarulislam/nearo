# Running Nearo without a window

The desktop and browser clients use the Rust host in `rust/desktop`. It owns each profile exclusively and handles peer discovery, mutual TLS, pairing, plugins, storage and the local workspace API. The shared protocol and data models live in `rust/core`. The window uses the system webview to display the assets in `Nearo/Web`.

## Browser and portable desktop

```sh
cargo run --locked -p nearo-desktop -- --browser
```

Open the link printed to the terminal on the same computer. Ctrl-C stops the host. The default development profile is `Nearo/desktop` in the current user’s local application data directory. Use `--profile-dir DIRECTORY` for a distinct identity and store. Adding `--local-only` restricts phone networking to loopback and disables clipboard monitoring.

Windows and Linux packages include a `nearo` terminal client. It reads the current private link from the default profile. For a different host, set `NEARO_WORKSPACE_URL` to its private loopback link. Run `nearo --help` for supported commands. The terminal client uses the system curl executable.

## Bundled macOS service

```sh
scripts/dev.sh --build-only
nearo() { .build/Build/Products/Debug/Nearo.app/Contents/Helpers/nearo "$@"; }
nearo service start
nearo devices --json
nearo pair --device PHONE_ID
nearo status
nearo accept --device PHONE_ID --challenge CHALLENGE_UUID
nearo state messages --device PHONE_ID
nearo action sms --device PHONE_ID --to '+15550101234' --text 'On my way'
nearo send-files --device PHONE_ID "$PWD/photo.jpg"
nearo files list --device PHONE_ID DCIM/Camera
nearo web
nearo service stop
```

Replace placeholders with IDs from the host. Check the verification codes on both ends before approving a pair request. For an installed app, use `/Applications/Nearo.app/Contents/Helpers/nearo`. Opening the desktop window attaches to a running service. When the window owns the service itself, quitting the app stops both. Closing the window keeps the Mac menu bar available.

The private Unix socket checks the client’s UID and uses an exclusive owner lock. The bundled host reads the existing credentials from `~/Library/Application Support/Nearo` and maintains its Rust preferences under `Host/`. Device IDs and certificate pins survive the upgrade. Each connection and pairing has a separate lifetime so obsolete approvals and data transfers expire.

## Verification

```sh
cargo test --workspace --locked
python3 scripts/test-headless.py
scripts/test-updater.sh
scripts/dev.sh --build-only
```

The headless integration test runs loopback peers, the CLI and a browser client with temporary profiles. The Mac profile test generates a certificate and PKCS#12 file in the previous Mac format, reconnects a simulated pinned phone over TLS, rejects a changed certificate, and reopens a profile after forgetting a phone. The signed-update test uses a temporary certificate and sealed app bundles. On macOS, `NEARO_TEST_FINDER=1 cargo test -p nearo-desktop shared_folder_honors` also mounts the test phone’s temporary storage through the system WebDAV client, reads a file and ejects the volume. Bluetooth and handset permission prompts require physical hardware.
