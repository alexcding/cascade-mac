#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
rtc="${CASCADE_WEBRTC_DIR:-../../macos/.build/xcode/SourcePackages/artifacts/webrtc/WebRTC/WebRTC.xcframework/macos-x86_64_arm64}"
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
contents="$root/Peer.app/Contents"
mkdir -p "$contents"/{MacOS,Frameworks}
ditto "$rtc/WebRTC.framework" "$contents/Frameworks/WebRTC.framework"
codesign --force -s - "$contents/Frameworks/WebRTC.framework"
xcrun clang -fobjc-arc -fblocks -framework Foundation -F"$rtc" media/tests/voice.m -o "$contents/MacOS/Peer"
plutil -create xml1 "$contents/Info.plist"
plutil -insert CFBundleExecutable -string Peer "$contents/Info.plist"
plutil -insert CFBundleIdentifier -string com.alexcding.cascade.rune.peer-test "$contents/Info.plist"
codesign -f -s - "$root/Peer.app"
"$contents/MacOS/Peer"
