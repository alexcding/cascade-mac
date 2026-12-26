#!/bin/zsh
# build.sh [target] [profile]: libgpui_chat.dylib for the simulator, or for a phone with aarch64-apple-ios. The profile
# is ship, the small one an app is given (minutes to link), or release while working on it.
set -e
cd ${0:a:h}; T=${1:-aarch64-apple-ios-sim} P=${2:-ship}; export IPHONEOS_DEPLOYMENT_TARGET=17.0
cargo build --profile $P --target $T
echo ${CARGO_TARGET_DIR:-$PWD/target}/$T/$P/libgpui_chat.dylib
