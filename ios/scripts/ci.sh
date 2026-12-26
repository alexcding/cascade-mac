#!/bin/bash
# Exercise the same project that Xcode opens. This path never signs for distribution.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"
export LC_ALL=en_US.UTF-8
work="$PWD/.build/ci"
mkdir -p "$work"

fail() { echo "error: $*" >&2; exit 1; }
[[ $(uname -m) == arm64 ]] || fail "Use an Apple Silicon runner."
xcodebuild -version
[[ $(xcodebuild -version) == "Xcode 27."* ]] || fail "Select Xcode 27 with DEVELOPER_DIR."
command -v rustup >/dev/null || fail "Install Rust with rustup on the build Mac."
rustc --version
cargo test --locked --manifest-path Transport/Cargo.toml --target-dir "$PWD/.build/rust"

# The chat view for the tests and the one for the archive, side by side: each spends minutes on one core. Xcode's build finds them
# kept (library.sh).
oldest=$(sed -nE 's/.*"IPHONEOS_DEPLOYMENT_TARGET": "([0-9.]+)".*/\1/p' Cascade.xcodeproj/project.xcproj | head -1)
[[ -n "$oldest" ]] || fail "No IPHONEOS_DEPLOYMENT_TARGET in the project."
chat_view() { IPHONEOS_DEPLOYMENT_TARGET="$oldest" ../crates/cascade-chat-view/library.sh "$@"; }
chat_view ios ship --fingerprint >/dev/null # installs the Rust it names when missing, once, before two ask for it
chat_view ios ship >/dev/null & shipped=$!
chat_view ios-sim release >/dev/null || { wait "$shipped" || true; fail "The simulator's chat view did not build."; }
wait "$shipped" || fail "The iPhone's chat view did not build."

project=(-project Cascade.xcodeproj -scheme Cascade -derivedDataPath "$work/DerivedData")
# Prefer a supplied test device. A headless build Mac may have only the iOS SDK.
simulator=${IOS_SIMULATOR_ID:-}
if [[ -z "$simulator" ]]; then
    simulator=$(xcodebuild "${project[@]}" -showdestinations |
        sed -nE 's/.*platform:iOS Simulator, arch:arm64, id:([[:xdigit:]-]+),.*name:iPhone.*/\1/p' |
        sed -n '1p')
fi
if [[ -n "$simulator" ]]; then
    xcodebuild "${project[@]}" -configuration Debug -destination "platform=iOS Simulator,id=$simulator" \
        -parallel-testing-enabled NO test | tee "$work/tests.log"
    grep -Eq 'Test run with [1-9][0-9]* tests? .*passed' "$work/tests.log" ||
        fail "No passing Swift Testing run found in the test log."
else
    echo "::warning::No iPhone simulator installed. Compiling the tests without running them."
    xcodebuild "${project[@]}" -configuration Debug -destination 'generic/platform=iOS Simulator' \
        ARCHS=arm64 build-for-testing
fi

archive="$work/Cascade.xcarchive"
xcodebuild "${project[@]}" -configuration Release -destination 'generic/platform=iOS' \
    -archivePath "$archive" CODE_SIGNING_ALLOWED=NO archive
app="$archive/Products/Applications/Cascade.app"
[[ -x "$app/Cascade" ]] || fail "Missing device executable."
[[ -f "$app/Frameworks/CascadeChatView.framework/CascadeChatView" ]] || fail "Missing chat view."
[[ $(cat "$app/Frameworks/CascadeChatView.framework/fingerprint" 2>/dev/null) == "$(chat_view ios ship --fingerprint)" ]] ||
    fail "The chat view in the archive was not built from this source."
bundle=$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")
[[ "$bundle" == com.alexcding.cascades ]] || fail "Unexpected iOS bundle ID: $bundle"
[[ $(plutil -extract DTPlatformName raw "$app/Info.plist") == iphoneos ]] || fail "Expected an iPhoneOS archive."
[[ $(plutil -extract ITSAppUsesNonExemptEncryption raw -expect bool "$app/Info.plist") == false ]] ||
    fail "The iOS archive is missing the expected export compliance declaration."
echo "Verified $bundle at $archive"
