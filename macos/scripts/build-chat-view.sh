#!/usr/bin/env bash
# The shared chat view (crates/cascade-chat-view) as a library in the app, which loads it only with Settings → General →
# New chat view on. It needs a newer Rust than the rest, named by its rust-toolchain.toml; rustup keeps that beside the others.
# Usage: build-chat-view.sh <Cascade.app> <Debug|Release>. A Release build takes the small one, which takes minutes to link.
set -euo pipefail
APP="${1:?usage: build-chat-view.sh /path/Cascade.app Debug|Release}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
. "$ROOT/macos/scripts/cargo-env.sh"
profile=ship
if [[ "${2:-Release}" == Debug ]]; then profile=release; fi
export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"
target="${CASCADE_CHAT_VIEW_TARGET:-$ROOT/macos/.build/chat-view}"
cd "$ROOT/crates/cascade-chat-view/mac"
PATH="$CASCADE_CARGO_PATH"
if command -v rustup >/dev/null && ! rustup which cargo >/dev/null 2>&1; then rustup toolchain install --no-self-update; fi
cargo_build build --lib --profile "$profile" --locked --target-dir "$target"
built="$target/$profile/libcascade_chat_view_mac.dylib"
library="$APP/Contents/Frameworks/libCascadeChatView.dylib"
licenses="$APP/Contents/Resources/Licenses/ChatView"
if [[ ! "$library" -nt "$built" || ! -d "$licenses" ]]; then
  mkdir -p "$(dirname "$library")" "$licenses"
  cp ../licenses/* "$licenses/"
  cp ../vendor/gpui-kit/LICENSE-APACHE "$licenses/GPUI-LICENSE-APACHE"
  cp "$built" "$library.tmp"
  /usr/bin/install_name_tool -id @rpath/libCascadeChatView.dylib "$library.tmp" 2>/dev/null
  /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$library.tmp"
  # A copy of the app may be running from here.
  mv -f "$library.tmp" "$library"
fi
