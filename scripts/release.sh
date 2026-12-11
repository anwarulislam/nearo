#!/bin/zsh
#
# Builds the release disk images: one for Apple Silicon, one for Intel.
#
#   scripts/release.sh            build both DMGs into dist/
#   scripts/release.sh --beta N   build DMGs and ZIPs for beta build N
#   scripts/release.sh --beta N arm64   package only the Apple Silicon beta
#   scripts/release.sh --publish  also create the GitHub release for this version
#
# The version comes from the desktop Cargo package. Release notes
# for --publish are read from dist/notes-<version>.md: the changelog only; the
# download and install instructions are appended here.
#

set -euo pipefail
TRAPZERR() { print -u2 -- "Release packaging failed at ${funcfiletrace[1]} (status $?)."; }

cd "$(dirname "$0")/.."
ROOT="$PWD"
DIST="${NEARO_DIST_DIR:-$ROOT/dist}"
BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT

VERSION=$(awk -F'"' '/^version =/ {print $2;exit}' rust/desktop/Cargo.toml)
MIN_MACOS=$(plutil -extract LSMinimumSystemVersion raw Nearo/Info.plist)
dmg_prefix=Nearo
builds=("arm64 AppleSilicon" "x86_64 Intel")
if [[ ${1:-} == --beta ]]; then
  if [[ $# == 3 && ${3:-} == arm64 ]]; then
    builds=("arm64 AppleSilicon")
  elif [[ $# != 2 ]]; then
    echo "Usage: scripts/release.sh --beta BUILD_NUMBER [arm64]" >&2; exit 2
  fi
  [[ $2 == <1-> ]] || { echo "Expected a positive beta build number" >&2; exit 2; }
  export NEARO_BETA_NUMBER="$2"
  export NEARO_BUILD_NUMBER="${GITHUB_RUN_NUMBER:-$2}"
  VERSION="$VERSION-beta.$2"
  dmg_prefix="Nearo-$VERSION"
fi

# Only local previews and beta packages may use an ad-hoc signature.
identity=${NEARO_SIGNING_IDENTITY:--}
if [[ ${1:-} == --publish || ${NEARO_REQUIRE_SIGNING:-0} == 1 ]]; then
  [[ "$identity" != - ]] || { print -u2 "Set NEARO_SIGNING_IDENTITY to the release signing identity."; exit 1; }
fi
mkdir -p "$DIST"
echo "Nearo $VERSION (macOS $MIN_MACOS+)"

# A freshly created image can stay busy briefly on hosted macOS runners.
run_hdiutil() {
  local attempt
  for attempt in 1 2 3 4; do
    if hdiutil "$@"; then return 0; fi
    (( attempt < 4 )) || return 1
    sleep $((attempt * 5))
  done
}

# arch   label (used in the file name)
assets=()
for pair in "${builds[@]}"; do
  arch=${pair%% *}
  label=${pair##* }
  derived="$BUILD/$arch"
  echo "\n==> Building $label ($arch)"

  app="$derived/Build/Products/Release/Nearo.app"
  scripts/build-mac.sh Release "$arch" "$app"
  codesign --verify --deep --strict "$app"

  # The updater downloads the zip; people download the disk image.
  zip="$DIST/Nearo-$VERSION-$label.zip"
  rm -f "$zip"
  ditto -c -k --keepParent "$app" "$zip"

  staging="$BUILD/dmg-$arch"
  mkdir -p "$staging"
  ditto "$app" "$staging/Nearo.app"
  ln -s /Applications "$staging/Applications"

  dmg="$DIST/$dmg_prefix-$label.dmg"
  rm -f "$dmg"
  echo "Creating $(basename "$dmg")"
  run_hdiutil create -ov -volname "Nearo $VERSION" -srcfolder "$staging" \
    -format ULMO "$dmg"
  run_hdiutil verify "$dmg"
  dmg_bytes=$(stat -f %z "$dmg")
  if (( dmg_bytes > 5000000 )); then
    print -u2 "Installer exceeds the 5 MB limit for $label: $dmg_bytes bytes."
    exit 1
  fi
  echo "    $(basename "$dmg")  $(du -h "$dmg" | cut -f1 | xargs)"
  echo "    $(basename "$zip")  $(du -h "$zip" | cut -f1 | xargs)"
  assets+=("${dmg:t}" "${zip:t}")
done

echo "\n==> SHA-256"
(cd "$DIST" && shasum -a 256 $assets | tee "SHA256SUMS-$VERSION.txt")

if [[ "${1:-}" == "--publish" ]]; then
  notes="$DIST/notes-$VERSION.md"
  [[ -f "$notes" ]] || { echo "Missing $notes" >&2; exit 1; }
  body="$BUILD/body.md"
  {
    cat "$notes"
    print -- "\n<!-- nearo:install -->\n\n---\n"
    print -- "### ⬇️ Install\n"
    print -- "**Download the disk image for your Mac:**"
    print -- "- Apple Silicon (M1/M2/M3/M4): \`Nearo-AppleSilicon.dmg\`"
    print -- "- Intel: \`Nearo-Intel.dmg\`\n"
    print -- "Not sure which you have? Apple menu → **About This Mac** → **Chip** (Apple Silicon) or **Processor** (Intel). Nearo requires macOS 15 Sequoia or later.\n"
    print -- "Drag Nearo into Applications. For later updates, choose Check for Updates in Nearo."
    print -- "Checksums are in \`SHA256SUMS-$VERSION.txt\`."
  } > "$body"

  scripts/update-manifest.sh "v$VERSION" "$notes" "$DIST"
  echo "\n==> Publishing v$VERSION"
  gh release create "v$VERSION" --repo anwarulislam/nearo --verify-tag \
    "${assets[@]/#/$DIST/}" "$DIST/latest.json" "$DIST/SHA256SUMS-$VERSION.txt" \
    --title "Nearo $VERSION" --notes-file "$body"
fi
