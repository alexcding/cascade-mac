#!/bin/bash
# Stage the pinned OpenCode monorepo outside the app's Cargo and SwiftPM graphs.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/../../macos/.build/opencode"
mkdir -p "$out"; cd "$out"
export PATH="$HOME/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
export RUSTUP_TOOLCHAIN=1.101.0 CARGO_NET_GIT_FETCH_WITH_CLI=true MACOSX_DEPLOYMENT_TARGET=13.0
if ! rustup run "$RUSTUP_TOOLCHAIN" rustc --version >/dev/null 2>&1; then
  rustup toolchain install "$RUSTUP_TOOLCHAIN" --profile minimal
fi
rev=51b58b1b9828d77213ecf8837f617f4088db282b
if [[ ! -d upstream/.git ]]; then
  git init -q upstream
  git -C upstream remote add origin https://github.com/anomalyco/opencode.git
  git -C upstream config remote.origin.promisor true
  git -C upstream config remote.origin.partialclonefilter blob:none
  git -C upstream sparse-checkout set packages/desktop packages/process-daemon
fi
if [[ "$(git -C upstream rev-parse --verify HEAD 2>/dev/null || true)" != "$rev" ]]; then
  git -C upstream fetch --depth=1 --filter=blob:none origin "$rev"
  git -C upstream checkout --detach "$rev"
fi
for patch in host appearance input lifecycle colors; do
  if ! git -C upstream apply --reverse --check "$here/$patch.patch" 2>/dev/null; then
    git -C upstream apply "$here/$patch.patch"
  fi
done
daemon=upstream/packages/process-daemon
mkdir -p "$daemon/src/bin" lib
# A running Debug session may still have the previous executable mapped.
# Replacing the inode keeps its code signature valid for the life of that process.
stage() {
  if ! cmp -s "$1" "$2"; then
    cp "$1" "$2.$$.tmp"
    mv -f "$2.$$.tmp" "$2"
  fi
}
stage "$here/bridge.rs" "$daemon/src/bin/cascade-ptyd.rs"
mkdir -p fonts
for face in "$here"/fonts/*.ttf; do stage "$face" "fonts/${face##*/}"; done
stage "$here/view.rs" view.rs
stage "$here/View.toml" Cargo.toml
stage "$here/View.lock" Cargo.lock
# The service and desktop pin different versions of headless Ghostty.
zig=zig-aarch64-macos-0.16.0
if [[ ! -x "$zig/zig" ]]; then
  curl -fsSL "https://ziglang.org/download/0.16.0/$zig.tar.xz" -o zig16.tar.xz
  echo "b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489  zig16.tar.xz" | shasum -a 256 -c -
  tar xf zig16.tar.xz
fi
# Keep Cargo's fingerprints independent of the scheme pre-action and Xcode target.
build_cargo() {
  env -i PATH="$PATH" HOME="$HOME" USER="${USER:-}" TMPDIR="${TMPDIR:-/tmp}" \
    RUSTUP_TOOLCHAIN="$RUSTUP_TOOLCHAIN" CARGO_NET_GIT_FETCH_WITH_CLI=true MACOSX_DEPLOYMENT_TARGET=13.0 \
    ${HTTPS_PROXY:+HTTPS_PROXY="$HTTPS_PROXY"} ${HTTP_PROXY:+HTTP_PROXY="$HTTP_PROXY"} cargo "$@"
}
PATH="$PWD/$zig:$PATH" build_cargo build --release --locked --manifest-path "$daemon/Cargo.toml" --bin cascade-ptyd
stage "$daemon/target/release/cascade-ptyd" cascade-ptyd
# The chat view's font patch: a system font outside /System/Library/Fonts is mapped, not copied into memory.
fonts="$(python3 "$here/../cascade-chat-view/rune-fonts.py" aarch64-apple-darwin "$PWD")"
build_cargo build --release --locked --lib --config "$fonts"
name=libcascade_terminal.dylib
if [[ ! -f lib/$name || target/release/$name -nt lib/$name ]]; then
  cp "target/release/$name" "lib/$name.tmp"
  install_name_tool -id "@rpath/$name" "lib/$name.tmp"
  codesign --force -s - "lib/$name.tmp"
  mv -f "lib/$name.tmp" "lib/$name"
fi
if [[ -n "${1:-}" ]]; then
  mkdir -p "$1/Frameworks" "$1/Resources/Licenses"
  cp "lib/$name" "$1/Frameworks/$name.new"
  codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$1/Frameworks/$name.new"
  mv -f "$1/Frameworks/$name.new" "$1/Frameworks/$name"
  cp upstream/packages/desktop/LICENSE "$1/Resources/Licenses/OpenCodeDesktop-LICENSE"
  cp upstream/packages/desktop/THIRD_PARTY_NOTICES.md "$1/Resources/Licenses/OpenCode-THIRD-PARTY.md"
  cp "$daemon/LICENSE" "$1/Resources/Licenses/OpenCodePty-LICENSE"
  cp "$daemon/src/ghostty/LICENSE" "$1/Resources/Licenses/Ghostty-LICENSE"
  cp -f "$here/fonts/OFL.txt" "$1/Resources/Licenses/JetBrainsMono-OFL.txt"
  cp -f "$here/themes-LICENSE" "$1/Resources/Licenses/TerminalThemes-LICENSE"
fi
