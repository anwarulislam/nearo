#!/usr/bin/env bash
#
# Regenerates updates/latest.json for a published release.
#
#   scripts/update-manifest.sh <tag> <notes-file> <zips-dir> [--force] [--commit]
#
# <tag>          the release tag, e.g. v1.9.2
# <notes-file>   the release notes (markdown); everything from the install
#                marker (<!-- nearo:install --> or <!-- tether:install -->)
#                on is dropped, since the app shows the notes verbatim
# <zips-dir>     directory holding Nearo-<version>-AppleSilicon.zip and
#                Nearo-<version>-Intel.zip (Tether- prefix also accepted)
#
# --force   write even when the tag's version is not newer than the manifest
# --commit  also bump MARKETING_VERSION in the Xcode project to match, commit
#           both, and push to the current branch. Without it the manifest is
#           written locally and nothing is committed.
#
# Called by the release workflow (.github/workflows/release.yml) and by
# scripts/release.sh --publish.

set -euo pipefail

usage() {
  echo "usage: $0 <tag> <notes-file> <zips-dir> [--force] [--commit]" >&2
  exit 2
}

[[ $# -ge 3 ]] || usage
TAG="$1"
NOTES_FILE="$2"
ZIPS_DIR="$3"
shift 3

FORCE=0
COMMIT=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=1 ;;
    --commit) COMMIT=1 ;;
    *) usage ;;
  esac
  shift
done

cd "$(dirname "$0")/.."

MANIFEST="updates/latest.json"
PBXPROJ="Nearo.xcodeproj/project.pbxproj"
VERSION="${TAG#v}"

[[ -f "$NOTES_FILE" ]] || { echo "notes file not found: $NOTES_FILE" >&2; exit 1; }
[[ -d "$ZIPS_DIR" ]] || { echo "zips directory not found: $ZIPS_DIR" >&2; exit 1; }

old_version=""
if [[ -f "$MANIFEST" ]]; then
  old_version="$(jq -r '.version // empty' "$MANIFEST" 2>/dev/null || true)"
fi

# Never let a re-run or an old test tag roll the live feed backwards.
if [[ -n "$old_version" && "$(printf '%s\n%s\n' "$old_version" "$VERSION" | sort -V | head -n1)" == "$VERSION" ]]; then
  if [[ "$FORCE" == 1 ]]; then
    echo "$VERSION is not newer than $old_version; overwriting (--force)"
  else
    echo "$VERSION is not newer than $old_version; skipping manifest update"
    exit 0
  fi
fi

file_size() {
  local size
  if size="$(stat -c%s "$1" 2>/dev/null)"; then
    printf '%s' "$size"
  else
    stat -f%z "$1"
  fi
}

archive() {
  local label="$1" candidate prefix
  for prefix in Nearo Tether; do
    candidate="$ZIPS_DIR/$prefix-$VERSION-$label.zip"
    if [[ -f "$candidate" ]]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

archive_json() {
  jq -n \
    --arg name "$(basename "$1")" \
    --argjson size "$(file_size "$1")" \
    --arg sha256 "$(shasum -a 256 "$1" | awk '{print $1}')" \
    '{name: $name, size: $size, sha256: $sha256}'
}

SILICON="$(archive AppleSilicon)"
INTEL="$(archive Intel)"
[[ -n "$SILICON" ]] || { echo "missing Nearo-$VERSION-AppleSilicon.zip (or Tether-…) in $ZIPS_DIR" >&2; exit 1; }
[[ -n "$INTEL" ]] || { echo "missing Nearo-$VERSION-Intel.zip (or Tether-…) in $ZIPS_DIR" >&2; exit 1; }

notes="$(awk '/<!-- (nearo|tether):install -->/{exit} {print}' "$NOTES_FILE")"

archives="$(jq -n \
  --argjson silicon "$(archive_json "$SILICON")" \
  --argjson intel "$(archive_json "$INTEL")" \
  '{AppleSilicon: $silicon, Intel: $intel}')"

jq -n \
  --arg version "$VERSION" \
  --arg tag "$TAG" \
  --arg notes "$notes" \
  --argjson archives "$archives" \
  '{version: $version, tag: $tag, notes: $notes, archives: $archives}' \
  > "$MANIFEST"

echo "Wrote $MANIFEST ($VERSION)"

if [[ "$COMMIT" != 1 ]]; then
  exit 0
fi

# Sync the project version so the next build reports the released version.
if [[ -n "$old_version" && -f "$PBXPROJ" ]]; then
  old_escaped="${old_version//./\\.}"
  sed -i.bak "s/MARKETING_VERSION = $old_escaped;/MARKETING_VERSION = $VERSION;/" "$PBXPROJ"
  rm -f "$PBXPROJ.bak"
  echo "MARKETING_VERSION: $old_version -> $VERSION"
fi

git add "$MANIFEST" "$PBXPROJ"
git commit -m "Update manifest for $VERSION"
git pull --rebase
git push
