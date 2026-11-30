#!/bin/bash
set -euo pipefail
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
root="$1"
work="$2"
cargo build --lib --release --locked --manifest-path "$root/Cargo.toml" --target-dir "$work/cargo"
cp "$work/cargo/release/libnearo_service.dylib" "$work/libnearo_service.dylib"
