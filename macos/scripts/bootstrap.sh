#!/usr/bin/env bash
# Build the embedded backend and OpenCode terminal components.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MACOS="$ROOT/macos"
BUILD="$MACOS/.build"
LOG="$BUILD/bootstrap.log"
mkdir -p "$BUILD"

# Xcode pre-actions run with a bare environment; tools may live in the usual places.
export PATH="$HOME/.cargo/bin:$HOME/.bun/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

# Two runs per build append here; start over once it passes 1 MB.
[[ -f "$LOG" && $(stat -f %z "$LOG") -gt 1048576 ]] && : > "$LOG"

log() { printf '[bootstrap] %s\n' "$*"; }
fail() { log "ERROR: $*"; log "Full log: $LOG"; exit 1; }

# Everything below also goes to the log so the pre-action (whose output Xcode
# hides) leaves a trail the build phase can point at.
exec > >(tee -a "$LOG") 2>&1
log "=== $(date '+%F %T') ==="

# 1. Rust (the backend and PTY helper are Rust crates; the scheme launches their binaries).
if ! command -v cargo >/dev/null 2>&1; then
  log "Rust toolchain missing; installing rustup into ~/.cargo (no shell profile changes)"
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path --profile minimal \
    || fail "rustup install failed. Install Rust from https://rustup.rs and rerun"
  hash -r
  command -v cargo >/dev/null 2>&1 || fail "cargo not found after installing rustup"
fi

log "Building OpenCode terminal and PTY service"
"$ROOT/crates/opencode-terminal/build.sh" "${TARGET_BUILD_DIR:+$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH}" || fail "OpenCode build failed"

# 3. The backend static library the app links (crates/cascade-backend/src/ffi.rs).
#
# Cargo goes through the shared normalized environment; see cargo-env.sh for why.
. "$MACOS/scripts/cargo-env.sh"

# The chat view (4b) shares nothing with the backend and each spends minutes on one core, so the two are built side by side.
# Together they take 13 GB at the most, so a Mac with little memory builds them in turn. Outside a build, only a release Mac is
# getting ready for one (CI).
CHAT_VIEW=""
if [[ -n "${CONFIGURATION:-}${CI:-}" && "$(sysctl -n hw.memsize)" -ge 24000000000 ]]; then
  profile=ship
  if [[ "${CONFIGURATION:-Release}" == Debug ]]; then profile=release; fi
  log "Building the shared chat view ($profile) beside the backend"
  # In a process group of its own (set -m), so that a build that fails beside it ends it whole, cargo included: left running it
  # would hold this script's output, and Xcode would wait for it before showing the error.
  set -m
  "$ROOT/crates/cascade-chat-view/library.sh" mac "$profile" >/dev/null &
  CHAT_VIEW=$!
  set +m
  trap '[[ -z "$CHAT_VIEW" ]] || kill -TERM -- "-$CHAT_VIEW" 2>/dev/null || true' EXIT
fi

# The library alone: the server of the same name (--backend-path) is a second link of all of it, which the app has no use for.
backend=release
if [[ "${CONFIGURATION:-Release}" == Debug ]]; then backend=quick; fi
log "Building the Rust backend library ($backend)"
cargo_build build --manifest-path "$ROOT/crates/cascade-backend/Cargo.toml" --profile "$backend" --lib --locked || fail "cascade-backend build failed"
if [[ -n "$CHAT_VIEW" ]]; then
  wait "$CHAT_VIEW" || { CHAT_VIEW=""; fail "could not build the shared chat view"; }
  CHAT_VIEW=""
fi

# 4. The PTY helper inside the app bundle, where PtydHost looks when no --ptyd-path is
#    given. The scheme passes one, but a Dock or Finder relaunch of the same build does
#    not, and closing the window quits the app, so that relaunch is routine. Release
#    packaging (bundle-backend.sh) copies the same file. Only when Xcode runs us as a
#    build phase: as a scheme pre-action there is no bundle yet.
if [[ -n "${TARGET_BUILD_DIR:-}" && -n "${CONTENTS_FOLDER_PATH:-}" ]]; then
  HELPERS="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
  HELPER="$BUILD/opencode/cascade-ptyd"
  if ! cmp -s "$HELPER" "$HELPERS/cascade-ptyd"; then
    log "Bundling the PTY helper into $CONTENTS_FOLDER_PATH/Helpers"
    mkdir -p "$HELPERS"
    # A daemon from the previous build may still be running from this path; a rename
    # gives it a fresh inode instead of overwriting the one it is executing.
    cp "$HELPER" "$HELPERS/cascade-ptyd.tmp" && codesign --force --sign - "$HELPERS/cascade-ptyd.tmp" \
      && mv -f "$HELPERS/cascade-ptyd.tmp" "$HELPERS/cascade-ptyd" || fail "could not bundle cascade-ptyd"
  fi
fi

# 4a. The program Codex's chats go through, beside the PTY helper. Without the network a build goes on:
#     those chats then take the driver they had before (crates/cascade-backend/src/chat.rs `over_acp_unasked`).
if [[ -n "${TARGET_BUILD_DIR:-}" && -n "${CONTENTS_FOLDER_PATH:-}" ]]; then
  # One left by an earlier build may be another version than the app was written for.
  "$MACOS/scripts/build-codex-acp.sh" "$TARGET_BUILD_DIR/$WRAPPER_NAME" \
    || { rm -f "$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/codex-acp"; log "warning: codex-acp was not bundled"; }
fi

# 4b. The shared chat view, which draws every chat: a build without it would show each one blank.
if [[ -n "${TARGET_BUILD_DIR:-}" && -n "${CONTENTS_FOLDER_PATH:-}" ]]; then
  log "Putting the shared chat view in the app"
  "$MACOS/scripts/build-chat-view.sh" "$TARGET_BUILD_DIR/$WRAPPER_NAME" "${CONFIGURATION:-Release}" \
    || fail "could not build the shared chat view"
fi

# 5. The output directory the vendored SwiftLint plugin declares but never creates.
#    CodeEditTextView and CodeEditSourceEditor each carry a SwiftLint build-tool plugin
#    (SourcePackages/checkouts/SwiftLintPlugin) whose prebuild command names
#    <workdir>/Output as its output; swiftlint writes a cache there and nothing else, so
#    every build ends with two "The folder Output doesn't exist" failures for lint runs
#    that found nothing and that this project cannot act on. Xcode checks the directory
#    after the command, so creating it first is all it takes. The plugin also honours
#    DISABLE_SWIFTLINT, but plugin evaluation does not see the target's build settings.
if [[ -n "${OBJROOT:-}" ]]; then
  PLUGINS="$OBJROOT/BuildToolPluginIntermediates"
  mkdir -p "$PLUGINS/codeedittextview.output/CodeEditTextView/SwiftLint/Output" \
           "$PLUGINS/codeeditsourceeditor.output/CodeEditSourceEditor/SwiftLint/Output"
fi

# 6. Who signs a Debug build (Debug.xcconfig includes this file when it is there). With an Apple
#    Development certificate macOS keeps the permissions it was given across builds; without one the
#    build stays ad-hoc signed. Xcode reads settings before this runs, so a fresh checkout's first
#    build may still be ad-hoc.
SIGNING="$BUILD/signing.xcconfig"
SIGNER="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: .*\)"$/\1/p' | head -1 || true)"
TEAM=""
if [[ -n "$SIGNER" ]]; then
  TEAM="$(security find-certificate -c "$SIGNER" -p 2>/dev/null | openssl x509 -noout -subject -nameopt multiline 2>/dev/null \
    | sed -n 's/^ *organizationalUnitName *= *//p' | head -1 || true)"
fi
if [[ -n "$TEAM" ]]; then
  WANTED="$(printf 'CODE_SIGN_IDENTITY = Apple Development\nDEVELOPMENT_TEAM = %s' "$TEAM")"
  [[ "$(cat "$SIGNING" 2>/dev/null || true)" == "$WANTED" ]] || { printf '%s\n' "$WANTED" > "$SIGNING"; log "Debug builds are signed with your Apple Development certificate"; }
else
  rm -f "$SIGNING"
fi

log "ready"
