#!/bin/zsh
# The live tests of chats over ACP: the real codex-acp and Codex, claude-agent-acp and Claude Code, on a fake model
# (`acp_mock.mjs`) and in a HOME of their own. No account is used and nothing of the person's is touched. Under a minute.
#   acp_live.sh [codex|claude]        both when neither is named
# codex-acp is the one the app was built with (macos/.build/codex-acp, made by any build of the app), or CODEX_ACP=<file>.
# claude-agent-acp is the one on the PATH, or CLAUDE_ACP=<file>; to have one without installing it:
#   npm install --prefix <new folder> @agentclientprotocol/claude-agent-acp@<version>, then CLAUDE_ACP=<folder>/node_modules/.bin/claude-agent-acp
set -u
here="${0:A:h}"; crate="${here:h:h}"; root="${crate:h:h}"; out="$(mktemp -d -t acp-live)"
echo "Logs: $out"
bin="$(cargo test --manifest-path "$crate/Cargo.toml" --test acp_adapter --no-run 2>&1 | tee "$out/build.log" | sed -n 's/.*(\(.*acp_adapter-[0-9a-f]*\)).*/\1/p')"
[[ "$bin" = /* ]] || bin="$PWD/$bin"
[[ -f "$bin" ]] || { cat "$out/build.log"; exit 1; }
typeset -A program; program=(codex "${CODEX_ACP:-$root/macos/.build/codex-acp/codex-acp}" claude "${CLAUDE_ACP:-$(whence -p claude-agent-acp)}")

live() { # codex|claude <test>
  local dir="$out/$1-$2" mock home base
  mkdir -p "$dir/bin"; ln -s "${program[$1]:A}" "$dir/bin/${${1/#codex/codex-acp}/#claude/claude-agent-acp}"
  node "$here/acp_mock.mjs" $1 "$dir/mock.json" > "$dir/mock.log" 2>&1 & mock=$!
  for i in {1..50}; do [[ -s "$dir/mock.json" ]] && break; sleep 0.1; done
  home="$(plutil -extract home raw "$dir/mock.json")"; base="$(plutil -extract base raw "$dir/mock.json")"
  if [[ ! -d "$home" || "$base" != http://127.0.0.1:* ]]; then
    kill $mock 2>/dev/null; echo "FAILED $1 $2: the fake model did not start"; cat "$dir/mock.log"; return 1
  fi
  env -i PATH="$dir/bin:$(dirname "$(whence -p $1)"):$(dirname "$(whence -p node)"):/usr/bin:/bin:/usr/sbin:/sbin" HOME="$home" TMPDIR="${TMPDIR:-/tmp}" LANG=en_US.UTF-8 NO_BROWSER=1 \
    CODEX_HOME="$home/.codex" CLAUDE_CONFIG_DIR="$home/.claude" ANTHROPIC_BASE_URL="$base" ANTHROPIC_API_KEY=sk-mock DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
    CASCADE_ACP_LIVE="$dir" CASCADE_ACP_LIVE_TOOLS="$base/mcp" CASCADE_ACP_LIVE_AGENT=$1 "$bin" --ignored --nocapture "$2" > "$dir/out.log" 2>&1
  local code=$?; kill $mock 2>/dev/null
  command grep -q "1 passed" "$dir/out.log" || code=1
  if (( code )); then echo "FAILED $1 $2"; tail -c 3000 "$dir/out.log"; else echo "ok     $1 $2"; fi
  return $code
}

failed=0
for agent in ${=1:-codex claude}; do
  for needed in node $agent; do whence -p $needed >/dev/null || { echo "No $needed on the PATH"; exit 1; }; done
  [[ -x "${program[$agent]}" ]] || { echo "No ACP adapter for $agent: see the head of this script"; failed=1; continue; }
  case $agent in
    codex) tests=(live_chat_through_both_drivers live_the_rest_of_codex_over_acp live_a_command_left_running_keeps_its_agent) ;;
    claude) tests=(live_claude_through_both_drivers live_a_command_left_running_keeps_its_agent) ;;
    *) echo "codex or claude"; exit 2 ;;
  esac
  # One after another: they look for the commands they left by name.
  for test in $tests; do live $agent $test || failed=1; done
done
exit $failed
