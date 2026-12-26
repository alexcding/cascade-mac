#!/bin/zsh
# build.sh [target]: libgpui_chat.dylib for the simulator, or for a phone with aarch64-apple-ios
set -e
cd ${0:a:h}; T=${1:-aarch64-apple-ios-sim}; export IPHONEOS_DEPLOYMENT_TARGET=17.0
cargo build --release --target $T
echo ${CARGO_TARGET_DIR:-$PWD/target}/$T/release/libgpui_chat.dylib
