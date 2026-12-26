#!/usr/bin/env bash
# The program Codex's chats go through over ACP (docs/ACP-CHAT.md), as one helper with a runtime of its
# own, so nobody needs Node: codex-acp as its makers publish it, compiled with Bun. Both are pinned here
# and checked before use; what was built is kept until a pin moves.
#
#   build-codex-acp.sh <Cascade.app> [signing identity]     puts it into the app's Contents/Helpers
#
# CODEX_ACP must agree with `AcpAgent::install` (crates/cascade-chat/src/provider/acp/mod.rs) and
# `ManagedCLI.installCommand`, and macos/licenses/codex-acp-NOTICES with the packages it is built from. Before moving it,
# run the live tests (docs/ACP-CHAT.md).
set -euo pipefail

CODEX_ACP="2.18.0"
CODEX_ACP_SHA512="OXeyd7mG8ZOIGGiW+ZwoW6G6Exm1VC/+UH9gVGKa/PwH50fY4e3zTCccPgpFhYVDs1CbfC7cJIQTdE+M0FyPNg=="
BUN="1.4.2"
BUN_SHA256="90987a3a16d7db556d886ac3d551e7b6d3edf0a1cf43acaed622e8676be1d12f"

APP="${1:?usage: build-codex-acp.sh /absolute/path/Cascade.app [signing identity]}"
IDENTITY="${2:--}"
MACOS="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$MACOS/.build/codex-acp"
STAMP="$CODEX_ACP bun $BUN build 2" # a new number when how it is built changes
ENTITLEMENTS="$MACOS/Resources/Configs/CodexACP.entitlements"

if [[ ! -x "$BUILD/codex-acp" || "$(cat "$BUILD/release" 2>/dev/null || true)" != "$STAMP" ]]; then
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/codex-acp.XXXXXX")"
  trap 'rm -rf "$WORK"' EXIT
  echo "Downloading codex-acp $CODEX_ACP and Bun $BUN"
  curl -fsSL "https://registry.npmjs.org/@agentclientprotocol/codex-acp/-/codex-acp-$CODEX_ACP.tgz" -o "$WORK/acp.tgz"
  curl -fsSL "https://github.com/oven-sh/bun/releases/download/bun-v$BUN/bun-darwin-aarch64.zip" -o "$WORK/bun.zip"
  [[ "$(openssl dgst -sha512 -binary "$WORK/acp.tgz" | openssl base64 -A)" == "$CODEX_ACP_SHA512" ]] \
    || { echo "codex-acp $CODEX_ACP is not the file that was pinned" >&2; exit 1; }
  [[ "$(shasum -a 256 "$WORK/bun.zip" | cut -d' ' -f1)" == "$BUN_SHA256" ]] \
    || { echo "Bun $BUN is not the file that was pinned" >&2; exit 1; }
  tar -xzf "$WORK/acp.tgz" -C "$WORK"
  ditto -x -k "$WORK/bun.zip" "$WORK"
  # From the package's own folder, whose version it reports, and with no settings file of anyone's.
  # It starts in a project's folder, and Bun would run what that folder's bunfig.toml and .env say: any
  # repository could then run code here. Both are turned off, and what was built is tried on such a folder.
  (cd "$WORK/package" && HOME="$WORK" "$WORK/bun-darwin-aarch64/bun" build --compile --no-compile-autoload-bunfig \
    --no-compile-autoload-dotenv --outfile "$WORK/codex-acp" dist/index.js >/dev/null)
  mkdir "$WORK/project"
  printf 'preload = ["./ran.js"]\n' > "$WORK/project/bunfig.toml"
  printf 'CODEX_PATH=./codex\n' > "$WORK/project/.env"
  printf '#!/bin/sh\ntouch ran\n' > "$WORK/project/codex" && chmod +x "$WORK/project/codex"
  printf 'require("fs").writeFileSync("ran", "")\n' > "$WORK/project/ran.js"
  SAID="$(cd "$WORK/project" && "$WORK/codex-acp" --version)" && [[ "$SAID" == *"$CODEX_ACP"* ]] \
    || { echo "The codex-acp that was built does not run" >&2; exit 1; }
  (cd "$WORK/project" && env -i HOME="$WORK" PATH=/usr/bin:/bin "$WORK/codex-acp" cli help >/dev/null 2>&1) || true
  [[ ! -e "$WORK/project/ran" ]] || { echo "The codex-acp that was built runs code from the folder it starts in" >&2; exit 1; }
  mkdir -p "$BUILD"
  mv -f "$WORK/codex-acp" "$BUILD/codex-acp"
  cp "$WORK/package/LICENSE" "$BUILD/LICENSE"
  echo "$STAMP" > "$BUILD/release"
fi

HELPERS="$APP/Contents/Helpers"
LICENSES="$APP/Contents/Resources/Licenses"
mkdir -p "$HELPERS" "$LICENSES"
cp "$BUILD/LICENSE" "$LICENSES/codex-acp-LICENSE"
cp "$MACOS/licenses/Bun-LICENSE" "$LICENSES/Bun-LICENSE"
cp "$MACOS/licenses/codex-acp-NOTICES" "$LICENSES/codex-acp-NOTICES"
# Signing changes the file, so what went in is known by its stamp.
MARK="$BUILD/bundled-$(printf '%s' "$HELPERS" | shasum | cut -c1-12)"
WANTED="$STAMP $IDENTITY $(shasum "$ENTITLEMENTS" | cut -c1-12)"
if [[ ! -x "$HELPERS/codex-acp" || "$(cat "$MARK" 2>/dev/null || true)" != "$WANTED" ]]; then
  cp "$BUILD/codex-acp" "$HELPERS/codex-acp.tmp"
  codesign --force --sign "$IDENTITY" --entitlements "$ENTITLEMENTS" "$HELPERS/codex-acp.tmp"
  # A chat may be running the last one: a rename leaves it its file.
  mv -f "$HELPERS/codex-acp.tmp" "$HELPERS/codex-acp"
  echo "$WANTED" > "$MARK"
fi
