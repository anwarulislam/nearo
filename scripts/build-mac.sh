#!/bin/bash
# Assemble a single-architecture, self-contained Mac application from Cargo products.
set -euo pipefail
cd "$(dirname "$0")/.."
config=${1:?Debug or Release}
arch=${2:?arm64 or x86_64}
app=${3:?output app path}
case "$arch" in arm64) triple=aarch64-apple-darwin;; x86_64) triple=x86_64-apple-darwin;; *) exit 2;; esac
case "$config" in Debug) profile=debug; flags=(--profile dev); display="Nearo Dev";; Release) profile=release; flags=(--release); display=Nearo;; *) exit 2;; esac
export MACOSX_DEPLOYMENT_TARGET=15.0
cargo build --locked --target "$triple" "${flags[@]}" -p nearo-desktop --bin nearo-desktop -p nearo --bin nearo
products="$(cargo metadata --no-deps --format-version=1 | /usr/bin/python3 -c 'import json,sys;print(json.load(sys.stdin)["target_directory"])')/$triple/$profile"
mkdir -p "$(dirname "$app")"
scratch=$(mktemp -d "$(dirname "$app")/.nearo-build.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
contents="$scratch/Nearo.app/Contents"
mkdir -p "$contents"/{MacOS,Helpers,Resources}
cp "$products/nearo-desktop" "$contents/MacOS/Nearo"
cp "$products/nearo" "$contents/Helpers/nearo"
cp Nearo/Info.plist "$contents/Info.plist"
plutil -replace CFBundleDisplayName -string "$display" "$contents/Info.plist"
plutil -replace CFBundleName -string "$display" "$contents/Info.plist"
version=$(awk -F'"' '/^version =/ {print $2;exit}' rust/desktop/Cargo.toml)
plutil -replace CFBundleShortVersionString -string "$version" "$contents/Info.plist"
plutil -replace CFBundleVersion -string "${NEARO_BUILD_NUMBER:-3}" "$contents/Info.plist"
icons=Nearo/Assets.xcassets/AppIcon.appiconset
# ICNS accepts JPEG 2000 with alpha. Keep the full 1024px Finder artwork, with
# smaller PNG representations for pixel-accurate menu and list rendering.
sips -s format jp2 -s formatOptions 94 "$icons/icon_512x512@2x.png" --out "$scratch/retina.jp2" >/dev/null
/usr/bin/python3 - "$icons" "$scratch/retina.jp2" "$contents/Resources/Nearo.icns" <<'ICON'
from pathlib import Path
import struct, sys
icons, retina, output = map(Path, sys.argv[1:])
chunks = []
for kind, filename in (("icp4","16x16"), ("icp5","32x32"), ("icp6","32x32@2x"),
                       ("ic07","128x128"), ("ic08","256x256"), ("ic09","512x512"),
                       ("ic11","16x16@2x"), ("ic12","32x32@2x"), ("ic13","128x128@2x"),
                       ("ic14","256x256@2x"), ("ic10",None)):
    data = (icons / f"icon_{filename}.png" if filename else retina).read_bytes()
    chunks.append(struct.pack(">4sI", kind.encode("ascii"), 8 + len(data)) + data)
body = b"".join(chunks)
output.write_bytes(struct.pack(">4sI", b"icns", 8 + len(body)) + body)
ICON
if otool -L "$contents/MacOS/Nearo" | tail -n +2 | awk '{print $1}' | grep -Ev '^(/System/Library/|/usr/lib/)' ; then
  echo 'App depends on a non-system library' >&2; exit 1
fi
sign=(--force --sign "${NEARO_SIGNING_IDENTITY:--}")
if [[ -n ${NEARO_SIGNING_KEYCHAIN:-} ]]; then sign+=(--keychain "$NEARO_SIGNING_KEYCHAIN"); fi
if [[ ${NEARO_SIGNING_IDENTITY:--} != - ]]; then sign+=(--options runtime); fi
mkdir -p "$contents/Frameworks"
ditto Vendor/MediaRemoteAdapter/MediaRemoteAdapter.framework "$contents/Frameworks/MediaRemoteAdapter.framework"
framework="$contents/Frameworks/MediaRemoteAdapter.framework"
lipo "$framework/Versions/A/MediaRemoteAdapter" -thin "$arch" -output "$scratch/adapter"
mv "$scratch/adapter" "$framework/Versions/A/MediaRemoteAdapter"
chmod +x "$framework/Versions/A/MediaRemoteAdapter"
codesign "${sign[@]}" "$framework"
cp Nearo/Resources/mediaremote-adapter.pl "$contents/Resources/"
if [[ -f rust/desktop/macos/share.m ]]; then
  ext="$contents/PlugIns/NearoShare.appex/Contents"
  mkdir -p "$ext/MacOS" "$ext/Resources"
  cp NearoShare/Info.plist "$ext/Info.plist"
  cp NearoShare/icon.icns "$ext/Resources/"
  plutil -replace CFBundleVersion -string "${NEARO_BUILD_NUMBER:-3}" "$ext/Info.plist"
  plutil -replace CFBundleShortVersionString -string "$version" "$ext/Info.plist"
  xcrun clang -arch "$arch" -mmacosx-version-min=15.0 -fobjc-arc -Os -fapplication-extension -framework Cocoa -framework UniformTypeIdentifiers \
    -e _NSExtensionMain rust/desktop/macos/share.m -o "$ext/MacOS/NearoShare"
  codesign "${sign[@]}" --entitlements NearoShare/share.entitlements "$contents/PlugIns/NearoShare.appex"
fi
ext="$contents/PlugIns/NearoFinder.appex"
mkdir -p "$ext/Contents/MacOS"
cp NearoFinder/Info.plist "$ext/Contents/Info.plist"
plutil -replace CFBundleVersion -string "${NEARO_BUILD_NUMBER:-3}" "$ext/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$version" "$ext/Contents/Info.plist"
xcrun clang -arch "$arch" -mmacosx-version-min=15.0 -fobjc-arc -Os -fapplication-extension -framework Cocoa -framework FinderSync \
  -e _NSExtensionMain rust/desktop/macos/finder.m -o "$ext/Contents/MacOS/NearoFinder"
codesign "${sign[@]}" --entitlements NearoFinder/finder.entitlements "$ext"
codesign "${sign[@]}" "$contents/Helpers/nearo"
codesign "${sign[@]}" "$scratch/Nearo.app"
codesign --verify --deep --strict "$scratch/Nearo.app"
if [[ -e "$app" ]]; then mv "$app" "$scratch/old.app"; fi
mv "$scratch/Nearo.app" "$app" || { [[ ! -e "$scratch/old.app" ]] || mv "$scratch/old.app" "$app"; exit 1; }

# Finder launches the same Rust executable with a separate bundle identity in demo mode.
if [[ "$config" == Debug ]]; then
  demo="$scratch/Nearo Demo.app"
  dest="$(dirname "$app")/Nearo Demo.app"
  mkdir -p "$demo/Contents/MacOS" "$demo/Contents/Resources"
  cp "$app/Contents/MacOS/Nearo" "$demo/Contents/MacOS/"
  cp "$app/Contents/Resources/Nearo.icns" "$demo/Contents/Resources/"
  info="$demo/Contents/Info.plist"
  cp "$app/Contents/Info.plist" "$info"
  plutil -replace CFBundleIdentifier -string com.anwar.Nearo.demo "$info"
  plutil -replace CFBundleName -string 'Nearo Demo' "$info"
  plutil -replace CFBundleDisplayName -string 'Nearo Demo' "$info"
  plutil -insert NearoDemoData -bool YES "$info"
  codesign "${sign[@]}" "$demo"
  codesign --verify --deep --strict "$demo"
  if [[ -e "$dest" ]]; then mv "$dest" "$scratch/old-demo.app"; fi
  mv "$demo" "$dest" || { [[ ! -e "$scratch/old-demo.app" ]] || mv "$scratch/old-demo.app" "$dest"; exit 1; }
fi
