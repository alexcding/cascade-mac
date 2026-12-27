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
cargo_build build --locked --release --manifest-path "$ROOT/crates/cascade-backend/Cargo.toml"
"$ROOT/crates/opencode-terminal/build.sh" "$APP/Contents"

mkdir -p "$APP/Contents/Helpers" "$APP/Contents/Resources/Licenses"
cp "$ROOT/macos/.build/opencode/cascade-ptyd" "$APP/Contents/Helpers/cascade-ptyd"
# The backend is linked into the app binary now; drop a helper left by an older bundle.
rm -f "$APP/Contents/Helpers/cascade-backend" "$APP/Contents/Helpers/cascade-node" "$APP/Contents/Resources/Licenses/Node-LICENSE"

"$ROOT/macos/scripts/build-codex-acp.sh" "$APP"

# The native toolbar's provider artwork. The app is native Swift over the Rust
# backend: the one JavaScript runtime with it is inside codex-acp, beside the bundled pages' own scripts.
rm -rf "$APP/Contents/Resources/CascadeImages" "$APP/Contents/Resources/backend"
mkdir -p "$APP/Contents/Resources/CascadeImages"
cp -R "$ROOT/macos/Resources/ProviderImages/." "$APP/Contents/Resources/CascadeImages/"

cp "$ROOT/macos/licenses/Sparkle-LICENSE" "$APP/Contents/Resources/Licenses/Sparkle-LICENSE"
cp "$ROOT/macos/licenses/Lucide-LICENSE" "$APP/Contents/Resources/Licenses/Lucide-LICENSE"
# The file editor: CodeEditSourceEditor and what it links. Each is copied from the checkout SwiftPM
# made. CodeEditLanguages and CodeEditSymbols publish no license file at
# their pinned versions (0.1.20, 0.2.3); they are CodeEditApp's, whose other packages are MIT, but
# that is unconfirmed — settle it with upstream before a public release. The project icon picker's
# two packages, SFSafeSymbols and SFSymbolsPickerForSwiftUI, come from the same checkouts.
PACKAGES="${CASCADE_PACKAGES:-$ROOT/macos/.build/xcode/SourcePackages/checkouts}"
for entry in CodeEditSourceEditor:LICENSE.md CodeEditTextView:LICENSE.md TextFormation:LICENSE TextStory:LICENSE \
             Rearrange:LICENSE SwiftTreeSitter:LICENSE tree-sitter:LICENSE swift-collections:LICENSE.txt \
             SFSafeSymbols:LICENSE SFSymbolsPickerForSwiftUI:LICENSE; do
  name="${entry%%:*}"
  test -f "$PACKAGES/$name/${entry#*:}" || { echo "No license for $name at $PACKAGES/$name" >&2; exit 1; }
  cp "$PACKAGES/$name/${entry#*:}" "$APP/Contents/Resources/Licenses/$name-LICENSE"
done

codesign --force --sign - "$APP/Contents/Helpers/cascade-ptyd"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
echo "Bundled Rust backend and PTY daemon: $APP"
