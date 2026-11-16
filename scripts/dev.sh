#!/bin/zsh
#
# Builds Nearo in Debug and relaunches it: the one command for running the
# app while developing.
#
#   scripts/dev.sh                       build + launch
#   scripts/dev.sh -NearoDemoData        build + launch with launch arguments,
#   scripts/dev.sh -NearoDemoData -NearoDemoCall   e.g. for demo data
#
# The build is incremental into .build/ (gitignored), so subsequent runs
# are fast. If a Nearo is already running (the installed release or a
# previous dev build), it is quit first: the two share a bundle id and
# would otherwise fight over the listening port and pairing.
#
# Dev builds are named "Nearo Dev" in the app menu and Dock, so they are
# easy to tell apart from the installed release.

set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
DERIVED="$ROOT/.build"

echo "==> Building Nearo (Debug)"
xcodebuild -project Nearo.xcodeproj -scheme Nearo -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath "$DERIVED" \
  CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  build -quiet

APP="$DERIVED/Build/Products/Debug/Nearo.app"
[[ -d "$APP" ]] || { echo "Build produced no app at $APP" >&2; exit 1; }

# Xcode's Info.plist generation forces CFBundleName to the product name
# ("Nearo"), overriding the value in Info.plist — but CFBundleDisplayName
# from Info.plist survives. The app menu reads CFBundleName, so copy the
# display name over it before signing.
DEV_NAME="$(plutil -extract CFBundleDisplayName raw "$APP/Contents/Info.plist")"
plutil -replace CFBundleName -string "$DEV_NAME" "$APP/Contents/Info.plist"

# Ad-hoc code sign, like the release build.
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

# Quit a running Nearo gracefully, then fall back to a hard kill if it
# hasn't left within five seconds.
if pgrep -f "Nearo.app/Contents/MacOS/Nearo" >/dev/null 2>&1; then
  echo "==> Quitting running Nearo"
  osascript -e 'tell application id "com.anwarulislam.Nearo" to quit' >/dev/null 2>&1 || true
  for i in {1..50}; do
    pgrep -f "Nearo.app/Contents/MacOS/Nearo" >/dev/null 2>&1 || break
    sleep 0.1
  done
  pkill -x Nearo 2>/dev/null || true
fi

echo "==> Launching Nearo Dev"
if [[ $# -gt 0 ]]; then
  open -n "$APP" --args "$@"
else
  open -n "$APP"
fi
