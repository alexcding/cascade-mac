#!/usr/bin/env bash
# Run after the Xcode build. Produces an ad-hoc signed development bundle.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="${1:?usage: bash macos/scripts/bundle-backend.sh /absolute/path/Cascade.app}"
test -d "$APP/Contents/MacOS"
python3 "$ROOT/macos/scripts/check-runtime-frameworks.py" "$APP"

# Same normalized cargo environment as the Xcode build, so this reuses what
# bootstrap.sh already compiled instead of invalidating it (see cargo-env.sh).
. "$ROOT/macos/scripts/cargo-env.sh"
cargo_build build --locked --release --lib --manifest-path "$ROOT/crates/cascade-backend/Cargo.toml"
CONFIGURATION="$(/usr/libexec/PlistBuddy -c 'Print CascadeBuildConfiguration' "$APP/Contents/Info.plist" 2>/dev/null || echo Debug)"
"$ROOT/crates/opencode-terminal/build.sh" "$APP/Contents" "$CONFIGURATION"

mkdir -p "$APP/Contents/Helpers" "$APP/Contents/Resources/Licenses"
cp "$ROOT/macos/.build/opencode/cascade-ptyd" "$APP/Contents/Helpers/cascade-ptyd"
# The backend is linked into the app binary now; drop a helper left by an older bundle.
rm -f "$APP/Contents/Helpers/cascade-backend" "$APP/Contents/Helpers/cascade-node" "$APP/Contents/Resources/Licenses/Node-LICENSE"
# Chats and Project Automations run on the built-in ACP; drop the codex-acp an older bundle had.
rm -f "$APP/Contents/Helpers/codex-acp" "$APP/Contents/Resources/Licenses/codex-acp-LICENSE" "$APP/Contents/Resources/Licenses/codex-acp-NOTICES"

# The native toolbar's provider artwork. The app is native Swift over the Rust
# backend, with no JavaScript runtime beside the bundled pages' own scripts.
rm -rf "$APP/Contents/Resources/CascadeImages" "$APP/Contents/Resources/backend"
mkdir -p "$APP/Contents/Resources/CascadeImages"
cp -R "$ROOT/macos/Resources/ProviderImages/." "$APP/Contents/Resources/CascadeImages/"

cp "$ROOT/macos/licenses/Sparkle-LICENSE" "$APP/Contents/Resources/Licenses/Sparkle-LICENSE"
cp "$ROOT/macos/licenses/Lucide-LICENSE" "$APP/Contents/Resources/Licenses/Lucide-LICENSE"
# Voice's WebRTC, from where SwiftPM keeps it.
PACKAGES="${CASCADE_PACKAGES:-$ROOT/macos/.build/xcode/SourcePackages/checkouts}"
WEBRTC="$PACKAGES/../artifacts/webrtc/WebRTC/WebRTC.xcframework/LICENSE"
test -f "$WEBRTC" || { echo "No license for WebRTC at $WEBRTC" >&2; exit 1; }
cp "$WEBRTC" "$APP/Contents/Resources/Licenses/WebRTC-LICENSE"

codesign --force --sign - "$APP/Contents/Helpers/cascade-ptyd"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
echo "Bundled Rust backend and PTY daemon: $APP"
