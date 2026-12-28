#!/bin/zsh
# build.sh [target] [profile] [target-dir]. Xcode calls this through library.sh.
set -eu
cd ${0:a:h}
target=${1:-aarch64-apple-ios-sim}
profile=${2:-ship}
build=${3:-${CARGO_TARGET_DIR:-$PWD/target}}
export IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET:-17.0}
fonts="$(python3 ../rune-fonts.py "$target" "$build")"
cargo build --locked --lib --config "$fonts" --profile "$profile" --target "$target" --target-dir "$build"
echo "$build/$target/$profile/librune_chat.dylib"
