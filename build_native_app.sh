#!/bin/zsh
set -euo pipefail

cd "$(dirname "$0")"
ROOT="$PWD"

echo "Building KDE Connect Native for macOS..."

xcodebuild -project Tether.xcodeproj -scheme Tether -configuration Release \
  -derivedDataPath "$ROOT/build" -destination "platform=macOS" \
  CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO build -quiet

mkdir -p "$ROOT/dist"
rm -rf "$ROOT/dist/KDE Connect Native.app"
cp -r "$ROOT/build/Build/Products/Release/Tether.app" "$ROOT/dist/KDE Connect Native.app"

# Fix framework symlinks
FRAMEWORK="$ROOT/dist/KDE Connect Native.app/Contents/Frameworks/MediaRemoteAdapter.framework"
if [[ -d "$FRAMEWORK" ]]; then
  cd "$FRAMEWORK"
  rm -rf MediaRemoteAdapter Resources Current Versions/Current
  ln -s A Versions/Current
  ln -s Versions/Current/MediaRemoteAdapter MediaRemoteAdapter
  ln -s Versions/Current/Resources Resources
  cd "$ROOT"
fi

# Ad-hoc code sign the bundle
codesign --force --deep --sign - "$ROOT/dist/KDE Connect Native.app"
codesign --verify --deep --strict "$ROOT/dist/KDE Connect Native.app"

echo "Build successful: $ROOT/dist/KDE Connect Native.app"
