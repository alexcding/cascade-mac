#!/usr/bin/env bash
# library.sh <mac|ios|ios-sim> <ship|release>: prints the path of the chat view built for that platform.
# library.sh <mac|ios|ios-sim> <ship|release> --fingerprint: prints what that build is made from, and builds nothing.
#
# The library takes minutes to build and seldom changes, so each one built is kept on this Mac under a fingerprint of all that
# goes into it: the source as it is on disk, the profile, Rust, Xcode and the oldest system it runs on. The same fingerprint is
# the same library, whichever checkout asks; anything else is built. Nothing is kept by a version or a date, so none is stale.
# ship is what an app is given and takes minutes to link; release is the quick one, for Debug builds.
set -euo pipefail
usage="usage: library.sh <mac|ios|ios-sim> <ship|release> [--fingerprint]"
platform="${1:?$usage}" profile="${2:?$usage}"
crate="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$crate/../.." && pwd)"
. "$root/macos/scripts/cargo-env.sh"

case "$profile" in ship|release) ;; *) echo "$usage" >&2; exit 2 ;; esac
case "$platform" in
  mac) folder=mac other=ios target="" sdk=macosx name=libcascade_chat_view_mac.dylib oldest="" build="${CASCADE_CHAT_VIEW_TARGET:-$root/macos/.build/chat-view}" ;;
  ios|ios-sim)
    folder=ios other=mac name=librune_chat.dylib oldest="${IPHONEOS_DEPLOYMENT_TARGET:?set IPHONEOS_DEPLOYMENT_TARGET}"
    build="${CASCADE_CHAT_VIEW_TARGET:-$root/ios/.build/chat-view}"
    if [[ "$platform" == ios ]]; then target=aarch64-apple-ios sdk=iphoneos; else target=aarch64-apple-ios-sim sdk=iphonesimulator; fi ;;
  *) echo "$usage" >&2; exit 2 ;;
esac
export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"
store="${CASCADE_CHAT_VIEW_STORE:-$HOME/Library/Caches/com.alexcding.cascade.build/chat-view}"

# One environment for every caller, Xcode's build phase and a shell alike (cargo-env.sh), and the Xcode that was chosen.
clean() {
  env -i PATH="$CASCADE_CARGO_PATH" HOME="$HOME" CARGO_HOME="$CARGO_HOME" ${RUSTUP_HOME:+RUSTUP_HOME="$RUSTUP_HOME"} \
    ${TMPDIR:+TMPDIR="$TMPDIR"} ${DEVELOPER_DIR:+DEVELOPER_DIR="$DEVELOPER_DIR"} ${oldest:+IPHONEOS_DEPLOYMENT_TARGET="$oldest"} \
    ${HTTPS_PROXY:+HTTPS_PROXY="$HTTPS_PROXY"} ${HTTP_PROXY:+HTTP_PROXY="$HTTP_PROXY"} ${ALL_PROXY:+ALL_PROXY="$ALL_PROXY"} ${NO_PROXY:+NO_PROXY="$NO_PROXY"} \
    ${RUSTC_WRAPPER:+RUSTC_WRAPPER="$RUSTC_WRAPPER"} \
    ${RUSTUP_DIST_SERVER:+RUSTUP_DIST_SERVER="$RUSTUP_DIST_SERVER"} ${RUSTUP_UPDATE_ROOT:+RUSTUP_UPDATE_ROOT="$RUSTUP_UPDATE_ROOT"} \
    "$@"
}

# Its folder names the Rust it needs (rust-toolchain.toml); rustup keeps that one beside the others.
cd "$crate/$folder"
if clean which rustup >/dev/null 2>&1 && ! clean rustup which cargo >/dev/null 2>&1; then
  clean rustup toolchain install --no-self-update >&2
fi

# Every file git knows or would add, by its contents now: an edit not committed counts. The other platform's folder, the notes and
# the check of this script are in no library. Without git (a downloaded archive) it is every file but what a build leaves.
listed() {
  clean git ls-files -z --cached --others --exclude-standard -- . 2>/dev/null \
    || find . \( -name target -o -name out -o -name .git \) -prune -o -type f ! -name .DS_Store -print0
}
sources() {
  cd "$crate"
  listed | while IFS= read -r -d '' file; do
      file="${file#./}"
      case "$file" in "$other"/*|*.md|library-test.sh) continue ;; esac
      [[ ! -f "$file" ]] || printf '%s\0' "$file"
    done | LC_ALL=C sort -zu | xargs -0 shasum -a 256
}
# <the source and profile>-<the tools>: package-direct.py asks only for the first, since it may be run with another Xcode chosen.
# Each step is checked here: set -e does not reach into $(…).
fingerprint() {
  local files rust sdk_build clang config="" source tools
  files="$(sources)" || { echo "library.sh: could not read the source in $crate" >&2; return 1; }
  [[ -n "$files" ]] || { echo "library.sh: found no source in $crate" >&2; return 1; }
  rust="$(clean rustc -vV)" || return 1
  sdk_build="$(clean xcrun --sdk "$sdk" --show-sdk-build-version)" || return 1
  clang="$(clean xcrun --sdk "$sdk" clang --version)" || return 1
  if [[ -f "$CARGO_HOME/config.toml" ]]; then config="$(cat "$CARGO_HOME/config.toml")" || return 1; fi
  source="$(printf '%s\n' "$platform $profile" "$files" | shasum -a 256)" || return 1
  tools="$(printf '%s\n' "$oldest" "$rust" "$sdk_build" "${clang%%$'\n'*}" "$config" | shasum -a 256)" || return 1
  echo "${source:0:64}-${tools:0:16}"
}

print="$(fingerprint)"
if [[ "${3:-}" == --fingerprint ]]; then echo "$print"; exit 0; fi

kept="$store/$platform-$profile-$print"
whole() { [[ -f "$kept/$name" && -f "$kept/sha256" && "$(shasum -a 256 < "$kept/$name")" == "$(cat "$kept/sha256")" ]]; }
if whole; then
  touch "$kept"
  echo "Chat view: the $platform $profile library kept for ${print:0:12}" >&2
  echo "$kept/$name"
  exit 0
fi

echo "Chat view: building the $platform $profile library for ${print:0:12}" >&2
built="$build/${target:+$target/}$profile/$name"
# cargo goes by dates, and a source put back with an old one (cp -p, an archive) would pass for built. So what differs from the
# source this folder was last given is dated now; with no word of what that was, all of it is.
given="$build/given-$platform-$profile-$(printf %s "$crate" | shasum -a 256 | cut -c1-12)"
now="$(sources)"
mkdir -p "$build"
if [[ -e "$built" || -e "$given" ]]; then
  [[ -e "$given" ]] || : > "$given"
  LC_ALL=C comm -13 <(LC_ALL=C sort "$given") <(printf '%s\n' "$now" | LC_ALL=C sort) | cut -c67- \
    | while IFS= read -r file; do touch -c "$crate/$file"; done
fi
printf '%s\n' "$now" > "$given"
if [[ "$folder" == ios ]]; then
  clean ./build.sh "$target" "$profile" "$build" >&2
else
  fonts="$(clean python3 ../rune-fonts.py aarch64-apple-darwin "$build")"
  clean cargo build --lib --profile "$profile" --locked --target-dir "$build" --config "$fonts" >&2
fi

# A source edited while it was being built is in neither fingerprint for certain: that library is used once and not kept.
if [[ "$(fingerprint)" != "$print" ]]; then
  echo "Chat view: the source changed during the build, so it is not kept" >&2
  echo "$built"
  exit 0
fi
mkdir -p "$store"
new="$(mktemp -d "$store/.new.XXXXXX")"
trap 'rm -rf "$new"' EXIT
cp -c "$built" "$new/$name" 2>/dev/null || cp "$built" "$new/$name"
shasum -a 256 < "$new/$name" > "$new/sha256"
# Another build may have kept the same one meanwhile; one that is damaged makes way.
if ! whole; then rm -rf "$kept"; mv "$new" "$kept" 2>/dev/null || true; fi
# The last sixteen used stay, about a gigabyte: a Mac someone edits the view on makes one a build.
ls -1td "$store"/*-*-* 2>/dev/null | tail -n +17 | while IFS= read -r old; do rm -rf "$old"; done
if whole; then echo "$kept/$name"; else echo "$built"; fi
