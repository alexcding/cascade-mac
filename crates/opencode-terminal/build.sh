#!/bin/bash
# Stage the pinned OpenCode monorepo outside the app's Cargo and SwiftPM graphs.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/../../macos/.build/opencode"
mkdir -p "$out/lib" "$out/licenses"; cd "$out"
export PATH="$HOME/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
export RUSTUP_TOOLCHAIN=1.101.0 CARGO_NET_GIT_FETCH_WITH_CLI=true MACOSX_DEPLOYMENT_TARGET=13.0
if ! rustup run "$RUSTUP_TOOLCHAIN" rustc --version >/dev/null 2>&1; then
  rustup toolchain install "$RUSTUP_TOOLCHAIN" --profile minimal
fi
rev=51b58b1b9828d77213ecf8837f617f4088db282b
name=libcascade_terminal.dylib
# What was built from the same source is kept on this Mac, under a fingerprint of all that goes into it, so a new checkout takes
# it from there in place of cloning OpenCode and building it for minutes. A checkout that has the clone builds from it as before.
store="${CASCADE_TERMINAL_STORE:-$HOME/Library/Caches/com.alexcding.cascade.build/terminal}"
fingerprint() {
  local files clang
  files="$(cd "$here" && find . -type f ! -name '*.md' ! -name '*.py' ! -name .DS_Store -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256; \
    cd "$here/../cascade-chat-view" && shasum -a 256 rune-fonts.py rune-fonts.patch)" || return 1
  clang="$(xcrun --sdk macosx clang --version)" || return 1
  printf '%s\n' "$files" "${clang%%$'\n'*}" "$(xcrun --sdk macosx --show-sdk-build-version)" | shasum -a 256 | cut -c1-64
}
print="$(fingerprint)"
kept="$store/$print"
whole() { [[ -f "$kept/sha256" ]] && (cd "$kept" && shasum -a 256 -c sha256 >/dev/null 2>&1); }
# A running Debug session may still have the previous executable mapped.
# Replacing the inode keeps its code signature valid for the life of that process.
stage() {
  if ! cmp -s "$1" "$2"; then
    cp "$1" "$2.$$.tmp"
    mv -f "$2.$$.tmp" "$2"
  fi
}
# A clone that was cut short has no commit, and is none.
have_clone() { [[ -d upstream/.git ]] && git -C upstream rev-parse --verify -q HEAD >/dev/null; }
if ! have_clone && whole; then
  echo "Terminal: the one kept for ${print:0:12}"
  touch "$kept"
  stage "$kept/cascade-ptyd" cascade-ptyd
  stage "$kept/lib/$name" "lib/$name"
  for file in "$kept"/licenses/*; do stage "$file" "licenses/${file##*/}"; done
else
cloned=""
if ! have_clone; then cloned=1; fi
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
if [[ ! -f lib/$name || target/release/$name -nt lib/$name ]]; then
  cp "target/release/$name" "lib/$name.tmp"
  install_name_tool -id "@rpath/$name" "lib/$name.tmp"
  codesign --force -s - "lib/$name.tmp"
  mv -f "lib/$name.tmp" "lib/$name"
fi
stage upstream/packages/desktop/LICENSE licenses/OpenCodeDesktop-LICENSE
stage upstream/packages/desktop/THIRD_PARTY_NOTICES.md licenses/OpenCode-THIRD-PARTY.md
stage "$daemon/LICENSE" licenses/OpenCodePty-LICENSE
stage "$daemon/src/ghostty/LICENSE" licenses/Ghostty-LICENSE
# Kept only from a clone made just now, which nobody can have edited, and not when the source here changed during the build.
if [[ -n "$cloned" ]] && ! whole && [[ "$(fingerprint)" == "$print" ]]; then
  mkdir -p "$store"
  new="$(mktemp -d "$store/.new.XXXXXX")"
  trap 'rm -rf "$new"' EXIT
  cp -R cascade-ptyd lib licenses "$new/"
  (cd "$new" && find cascade-ptyd lib/$name licenses -type f -print0 | xargs -0 shasum -a 256 > sha256)
  rm -rf "$kept"; mv "$new" "$kept" 2>/dev/null || true
  # The last four used stay.
  ls -1td "$store"/*/ 2>/dev/null | tail -n +5 | while IFS= read -r old; do rm -rf "$old"; done
fi
fi
if [[ -n "${1:-}" ]]; then
  mkdir -p "$1/Frameworks" "$1/Resources/Licenses"
  cp "lib/$name" "$1/Frameworks/$name.new"
  codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$1/Frameworks/$name.new"
  mv -f "$1/Frameworks/$name.new" "$1/Frameworks/$name"
  cp -f licenses/* "$1/Resources/Licenses/"
  cp -f "$here/fonts/OFL.txt" "$1/Resources/Licenses/JetBrainsMono-OFL.txt"
  cp -f "$here/themes-LICENSE" "$1/Resources/Licenses/TerminalThemes-LICENSE"
fi
