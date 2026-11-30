# Local development

Run `scripts/dev.sh --build-only` to build and verify the Mac Debug app. Run `scripts/dev.sh --watch` to rebuild and relaunch on source changes. The watcher keeps the running app available if a rebuild fails. The default packaged app uses the Mac account’s existing Nearo profile.

For a separate test identity, launch the built executable directly.

```sh
profile=$(mktemp -d)
.build/Build/Products/Debug/Nearo.app/Contents/MacOS/Nearo --local-only --profile-dir "$profile"
```

For browser and CLI testing, see the [service guide](docs/headless-architecture.md).
