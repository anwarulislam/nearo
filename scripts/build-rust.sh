#!/bin/bash
# Called by Xcode. Each architecture gets its own Cargo build; debug builds
# also use the small release library, with debug info supplied by the Mac host.
set -euo pipefail
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET
cd "$SRCROOT"
products="$TARGET_TEMP_DIR/nearo-rust"
mkdir -p "$products" "$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
libs=()
bins=()
for arch in $ARCHS; do
    case "$arch" in
        arm64) target=aarch64-apple-darwin ;;
        x86_64) target=x86_64-apple-darwin ;;
        *) echo "Unsupported Nearo architecture: $arch" >&2; exit 1 ;;
    esac
    cargo build -p nearo --release --locked --target "$target" --target-dir "$products"
    libs+=("$products/$target/release/libnearo_service.a")
    bins+=("$products/$target/release/nearo")
done
xcrun lipo -create "${libs[@]}" -output "$BUILT_PRODUCTS_DIR/libnearo_service.a"
cli="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/nearo"
xcrun lipo -create "${bins[@]}" -output "$cli"
chmod +x "$cli"
strip -x "$cli"
if [[ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
    codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" "$cli"
fi
