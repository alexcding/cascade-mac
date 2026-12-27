#!/usr/bin/env bash
# Checks library.sh in a checkout of its own with a stand-in for cargo, in a few seconds: a library kept is used only for the
# source it was built from.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
crate="$work/repo/crates/cascade-chat-view"
mkdir -p "$crate"/{src,mac,ios,vendor/kit} "$work/repo/macos/scripts" "$work/home/.cargo/bin"
cp "$here/library.sh" "$crate/"; cp "$here/../../macos/scripts/cargo-env.sh" "$work/repo/macos/scripts/"
cp "$here/ios/build.sh" "$crate/ios/"
echo 'print("paths = []")' > "$crate/ios/rune-fonts.py"
for file in src/lib.rs mac/lib.rs ios/lib.rs vendor/kit/lib.rs Cargo.lock SOURCES.md; do echo "// $file" > "$crate/$file"; done
echo target/ > "$crate/.gitignore"
git -C "$work/repo" init -q; git -C "$work/repo" add -A

# cargo goes by dates as the real one does: only a source newer than the "library" has it written again, from the source it was
# given. It counts itself; rustc names a version.
cat > "$work/home/.cargo/bin/cargo" <<'C'
#!/bin/bash
echo x >> "$HOME/builds"
while [[ $# -gt 0 ]]; do case "$1" in --profile) p="$2" ;; --target-dir) d="$2" ;; --target) t="$2/" ;; esac; shift; done
[[ ! -f "$HOME/fails" ]] || exit 1
mkdir -p "$d/${t:-}$p"; lib="$d/${t:-}$p/librune_chat.dylib"
[[ ! -f "$lib" || -n "$(find ../src lib.rs ../vendor ../Cargo.lock -type f -newer "$lib")" ]] || exit 0
cat ../src/lib.rs lib.rs ../vendor/kit/lib.rs > /tmp/$$.lib
for n in libcascade_chat_view_mac.dylib librune_chat.dylib; do cp /tmp/$$.lib "$d/${t:-}$p/$n"; done; rm /tmp/$$.lib
[[ ! -f "$HOME/edits" ]] || echo "// typed meanwhile" >> ../src/lib.rs
C
printf '#!/bin/bash\nv="$(cat "$HOME/rust")" || exit 1; echo "rustc $v"\n' > "$work/home/.cargo/bin/rustc"; echo 1.101.0 > "$work/home/rust"
chmod +x "$work"/home/.cargo/bin/*; touch "$work/home/builds"

unset CARGO_HOME RUSTUP_HOME CASCADE_CHAT_VIEW_TARGET CASCADE_CHAT_VIEW_STORE
export IPHONEOS_DEPLOYMENT_TARGET=26.0
library() { HOME="$work/home" "$crate/library.sh" "$@" 2>/dev/null; }
builds() { wc -l < "$work/home/builds" | tr -d ' '; }
# expect <builds it takes> <what it is> <library.sh's arguments>: and what it gives is of the source on disk.
expect() {
  local takes="$1" what="$2" before after path; shift 2
  before="$(builds)"; path="$(library "$@")"; after="$(builds)"
  local folder=mac; [[ "$1" == mac ]] || folder=ios
  [[ $((after - before)) == "$takes" ]] || { echo "FAIL $what: $((after - before)) builds, not $takes"; exit 1; }
  [[ "$(cat "$path")" == "$(cat "$crate/src/lib.rs" "$crate/$folder/lib.rs" "$crate/vendor/kit/lib.rs")" ]] || { echo "FAIL $what: a stale library"; exit 1; }
  echo "ok   $what"
}

expect 1 "the first is built" mac ship
expect 0 "the same source again is not" mac ship
expect 1 "another profile is another library" mac release
expect 1 "the iPhone's is its own" ios ship
expect 1 "and the simulator's" ios-sim release
cp "$crate/src/lib.rs" "$work/before"
echo "// edit" >> "$crate/src/lib.rs"
expect 1 "an edit not committed is built" mac ship
expect 1 "for the iPhone too" ios ship
cp "$work/before" "$crate/src/lib.rs"
expect 0 "the source as it was finds the one kept" mac ship
echo "// edit" >> "$crate/vendor/kit/lib.rs"; expect 1 "vendored code counts" mac ship
echo "// new" > "$crate/src/new.rs"; expect 1 "a file git does not know yet counts" mac ship
rm "$crate/src/new.rs"; expect 0 "and its removal" mac ship
echo 2 >> "$crate/Cargo.lock"; expect 1 "a dependency's version counts" mac ship
echo 1.102.0 > "$work/home/rust"; expect 1 "Rust's version counts" mac ship
expect 1 "the iPhone's before the next" ios ship
IPHONEOS_DEPLOYMENT_TARGET=27.0; expect 1 "the oldest iOS counts" ios ship
echo "// edit" >> "$crate/ios/lib.rs"; expect 0 "the iPhone's own folder is not the Mac's" mac ship
echo "more" >> "$crate/SOURCES.md"; expect 0 "nor are the notes" mac ship
kept="$(library mac ship)"; echo damaged > "$kept"; expect 1 "a damaged one is built again" mac ship
expect 0 "and kept again" mac ship
echo "// edit" >> "$crate/src/lib.rs"; touch "$work/home/edits"; library mac ship >/dev/null; rm "$work/home/edits"
expect 1 "one whose source changed during its build is not kept" mac ship
echo "// edit" >> "$crate/src/lib.rs"; touch "$work/home/fails"
if library mac ship >/dev/null; then echo "FAIL a build that fails must fail"; exit 1; fi; rm "$work/home/fails"
expect 1 "a build that failed kept nothing" mac ship
cp -p "$crate/src/lib.rs" "$work/before"; echo "// edit" >> "$crate/src/lib.rs"; expect 1 "an edit" mac ship
echo "// older" >> "$work/before"; touch -t 202001010000 "$work/before"; cp -p "$work/before" "$crate/src/lib.rs"
expect 1 "a source put back with an old date counts" mac ship
rm "$work"/repo/macos/.build/chat-view/given-*; echo "// oldest" >> "$crate/src/lib.rs"; touch -t 202001010000 "$crate/src/lib.rs"
expect 1 "and in a folder that does not say what it was given" mac ship
print="$(library mac ship --fingerprint)"; echo 1.103.0 > "$work/home/rust"; other="$(library mac ship --fingerprint)"
[[ "$print" != "$other" && "${print%-*}" == "${other%-*}" ]] || { echo "FAIL another Rust must change only the tools' part"; exit 1; }
rm "$work/home/rust"
if library mac ship --fingerprint >/dev/null; then echo "FAIL a tool that fails must leave no fingerprint"; exit 1; fi
echo 1.102.0 > "$work/home/rust"; echo "ok   the tools are told apart from the source, and one that fails is an error"
mv "$work/repo/.git" "$work/git"
expect 0 "without git the same source is the same library" mac ship
echo "// edit" >> "$crate/src/lib.rs"; expect 1 "and an edit counts" mac ship
mv "$work/git" "$work/repo/.git"
for n in $(seq 20); do echo "// $n" >> "$crate/src/lib.rs"; library mac ship >/dev/null; done
kept="$(ls "$work/home/Library/Caches/com.alexcding.cascade.build/chat-view" | wc -l | tr -d ' ')"
[[ "$kept" == 16 ]] || { echo "FAIL $kept kept, not 16"; exit 1; }
expect 0 "sixteen are kept, the latest among them" mac ship
echo "all passed"
