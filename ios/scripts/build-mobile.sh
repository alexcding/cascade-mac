#!/bin/bash
set -euo pipefail
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"
case "$PLATFORM_NAME" in
    iphoneos) target=aarch64-apple-ios ;;
    iphonesimulator) target=aarch64-apple-ios-sim ;;
    *) echo "error: Unsupported platform $PLATFORM_NAME" >&2; exit 1 ;;
esac
if ! command -v cargo >/dev/null; then
    echo "error: Install Rust using rustup to build Cascade's mobile transport." >&2
    exit 1
fi
if command -v rustup >/dev/null && ! rustup target list --installed | grep -qx "$target"; then
    rustup target add "$target"
fi
export CARGO_TARGET_DIR="$SRCROOT/.build/rust"
cargo build --manifest-path "$SRCROOT/Transport/Cargo.toml" --release --locked --target "$target"
cp "$CARGO_TARGET_DIR/$target/release/libcascade_mobile.a" "$BUILT_PRODUCTS_DIR/"
