#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
frameworks="${CASCADE_SPARKLE_DIR:-../../macos/.build/xcode/SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64}"
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
contents="$root/Test.app/Contents"
mkdir -p "$contents"/{MacOS,Helpers,Frameworks}
ditto "$frameworks/Sparkle.framework" "$contents/Frameworks/Sparkle.framework"
echo "int main(void) {return 0;}" | xcrun clang -x c - -o "$contents/Helpers/cascade-ptyd"
xcrun clang -fobjc-arc -fblocks -framework Cocoa -F"$frameworks" -framework Sparkle \
  -Wl,-rpath,@executable_path/../Frameworks updater/tests/availability.m -o "$contents/MacOS/Test"
plutil -create xml1 "$contents/Info.plist"
put() { plutil -insert "$1" -string "$2" "$contents/Info.plist"; }
put CFBundleIdentifier com.alexcding.cascade.rune.updater-test
put CFBundleName Test
put CFBundleExecutable Test
put CFBundlePackageType APPL
put CFBundleVersion 1
put SUFeedURL https://updates.invalid/rune.xml
put SUPublicEDKey KioqKioqKioqKioqKioqKioqKioqKioqKioqKioqKio=
plutil -insert SUEnableAutomaticChecks -bool NO "$contents/Info.plist"
codesign -s - -f "$root/Test.app"
"$contents/MacOS/Test"
