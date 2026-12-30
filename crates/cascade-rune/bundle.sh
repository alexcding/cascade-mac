#!/bin/bash
# Run from any directory. Use the same Icon Composer source as the Xcode app.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$PATH"
build=(cargo build --locked --release --no-default-features --target-dir target)
# Match the Mac terminal and chat builds. Map external system fonts from
# their files so Rune doesn't keep a private copy of a large font collection.
fonts="$(python3 ../cascade-chat-view/rune-fonts.py aarch64-apple-darwin "$PWD/target")"
build+=(--config "$fonts")
output="$PWD/target"
export CASCADE_WEBRTC_DIR="${CASCADE_WEBRTC_DIR:-$PWD/../../macos/.build/xcode/SourcePackages/artifacts/webrtc/WebRTC/WebRTC.xcframework/macos-x86_64_arm64}"
# The Mac app's Sparkle feed distributes a different product.
if [[ -n "${CASCADE_RUNE_UPDATE_FEED_URL:-}${CASCADE_RUNE_UPDATE_PUBLIC_KEY:-}" ]]; then
  : "${CASCADE_RUNE_UPDATE_FEED_URL:?Missing Rune feed URL}"
  : "${CASCADE_RUNE_UPDATE_PUBLIC_KEY:?Missing Rune public key}"
  : "${CASCADE_RUNE_BUILD_NUMBER:?Missing Rune build number}"
  export CASCADE_SPARKLE_DIR="${CASCADE_SPARKLE_DIR:-$PWD/../../macos/.build/xcode/SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64}"
  codesign --verify --deep --strict "$CASCADE_SPARKLE_DIR/Sparkle.framework"
  output="$output/sparkle"
  build+=(--features sparkle)
fi
"${build[@]}"
app="${CASCADE_RUNE_BUNDLE:-$output/Cascade Rune.app}"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources/Licenses" "$contents/Helpers"
if [[ -d "$CASCADE_WEBRTC_DIR/WebRTC.framework" ]]; then
  mkdir -p "$contents/Frameworks"
  ditto "$CASCADE_WEBRTC_DIR/WebRTC.framework" "$contents/Frameworks/WebRTC.framework"
  codesign --force --sign - "$contents/Frameworks/WebRTC.framework"
  install -m 644 "${CASCADE_WEBRTC_LICENSE:-../../macos/.build/xcode/SourcePackages/checkouts/WebRTC/LICENSE.md}" "$contents/Resources/Licenses/WebRTC-LICENSE.md"
else
  echo "No Mac WebRTC package found. Live calls will be unavailable." >&2
fi
../opencode-terminal/build.sh --daemon-only
pty=../../macos/.build/opencode
install -m 755 "$pty/cascade-ptyd" "$contents/Helpers/cascade-ptyd"
codesign --force --sign - "$contents/Helpers/cascade-ptyd"
install -m 644 "$pty/licenses/OpenCodePty-LICENSE" "$contents/Resources/Licenses/OpenCodePty-LICENSE"
install -m 644 "$pty/licenses/Ghostty-LICENSE" "$contents/Resources/Licenses/Ghostty-LICENSE"
for script in AgentGateway/cascade-mcp-proxy.sh AgentStatusLine/cascade-statusline.sh; do
  mkdir -p "$contents/Resources/${script%/*}"
  install -m 644 "../../macos/Resources/$script" "$contents/Resources/$script"
done
install -m 755 ../../macos/Resources/AppControl/cascade-control "$contents/Resources/cascade-control"
rm -rf "$contents/Resources/Localizations"
python3 localize.py "$contents/Resources/Localizations"
mkdir -p "$contents/Resources/Guide"
cp -R ../../macos/Resources/Cascade.help/Contents/Resources/en.lproj/. "$contents/Resources/Guide/"
install -m 644 ../opencode-terminal/themes-LICENSE "$contents/Resources/Licenses/TerminalThemes-LICENSE.txt"
install -m 644 vendor/vt100/LICENSE "$contents/Resources/vt100-LICENSE.txt"
install -m 644 ../../macos/Resources/DefaultIconTheme.vsix "$contents/Resources/DefaultIconTheme.vsix"
install -m 644 ../../macos/Resources/VSCodeLanguages.bundle/LICENSE.txt "$contents/Resources/Licenses/VSCodeLanguages-LICENSE.txt"
install -m 644 icons/LICENSE "$contents/Resources/Lucide-LICENSE.txt"
install -m 644 fonts/OFL.txt "$contents/Resources/Licenses/Inter-OFL.txt"
install -m 755 target/release/cascade-rune "$contents/MacOS/cascade-rune"
# Strip only the distribution copy. Keep local profiling symbols.
/usr/bin/strip "$contents/MacOS/cascade-rune"
# Xcode may reuse an asset catalog worker whose working directory belongs to a different build.
xcrun actool "$PWD/../../macos/Resources/AppIcon.icon" \
  --compile "$contents/Resources" --platform macosx --minimum-deployment-target 26.0 \
  --target-device mac --app-icon AppIcon --output-partial-info-plist "$PWD/target/icon.plist"
cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Cascade Rune</string>
  <key>CFBundleIdentifier</key><string>com.alexcding.cascade.rune</string>
  <key>CFBundleExecutable</key><string>cascade-rune</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <!-- cascade:// stays with the installed Mac app. -->
  <key>CFBundleURLTypes</key><array><dict><key>CFBundleURLName</key><string>Cascade Rune</string><key>CFBundleURLSchemes</key><array><string>cascade-rune</string></array></dict></array>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string></array>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSBonjourServices</key><array><string>_cascade._tcp</string></array>
  <key>NSLocalNetworkUsageDescription</key><string>Find nearby Macs when Remote settings is open and let paired devices connect when sharing is enabled.</string>
  <key>NSMicrophoneUsageDescription</key><string>Record a draft, listen for spoken commands, or stream a live call to Codex when you choose a voice mode.</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
/usr/libexec/PlistBuddy -c "Merge target/icon.plist" "$contents/Info.plist"
for file in "$contents/Resources/Localizations/"*.json; do
  plutil -insert CFBundleLocalizations.0 -string "$(basename "$file" .json)" "$contents/Info.plist"
done
if [[ -n "${CASCADE_RUNE_UPDATE_FEED_URL:-}" ]]; then
  mkdir -p "$contents/Frameworks"
  ditto "$CASCADE_SPARKLE_DIR/Sparkle.framework" "$contents/Frameworks/Sparkle.framework"
  install -m 644 ../../macos/licenses/Sparkle-LICENSE "$contents/Resources/Licenses/Sparkle-LICENSE"
  plutil -insert SUFeedURL -string "$CASCADE_RUNE_UPDATE_FEED_URL" "$contents/Info.plist"
  plutil -insert SUPublicEDKey -string "$CASCADE_RUNE_UPDATE_PUBLIC_KEY" "$contents/Info.plist"
  plutil -replace CFBundleVersion -string "$CASCADE_RUNE_BUILD_NUMBER" "$contents/Info.plist"
fi
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "$app"
