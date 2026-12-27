#!/bin/bash
# Archive the same project that Xcode opens, and check what comes out. No tests: those are run in Xcode or by hand (README.md).
# This path never signs for distribution.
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

# The chat view first, so that a failure of it is told as one. Xcode's build finds it kept (library.sh).
oldest=$(sed -nE 's/.*"IPHONEOS_DEPLOYMENT_TARGET": "([0-9.]+)".*/\1/p' Cascade.xcodeproj/project.xcproj | head -1)
[[ -n "$oldest" ]] || fail "No IPHONEOS_DEPLOYMENT_TARGET in the project."
chat_view() { IPHONEOS_DEPLOYMENT_TARGET="$oldest" ../crates/cascade-chat-view/library.sh "$@"; }
chat_view ios ship >/dev/null || fail "The iPhone's chat view did not build."

project=(-project Cascade.xcodeproj -scheme Cascade -derivedDataPath "$work/DerivedData")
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
