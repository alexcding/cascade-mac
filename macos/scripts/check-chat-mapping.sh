#!/bin/bash
# Checks that what a chat does maps 1:1 onto each agent's CLI, and prints a table.
#
#   macos/scripts/check-chat-mapping.sh          the terminal bridge: the real `claude` and `codex` in a pty, offline,
#                                                 against a local mock API, in throwaway homes (no account, no cost)
#   macos/scripts/check-chat-mapping.sh --live   also the ACP bridge: the chat engine with the real CLIs headless, signed in
#                                                 as you are (a few cents of tokens, about two minutes)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
venv="$repo/macos/.build/chat-mapping-venv"
if [ ! -x "$venv/bin/python" ]; then
  python3 -m venv "$venv"
  "$venv/bin/pip" install -q pyte
fi
status=0
"$venv/bin/python" -u "$here/chat-mapping/check.py" claude codex || status=1
if [ "${1:-}" = "--live" ]; then
  export PATH="$HOME/.cargo/bin:$PATH"
  export CASCADE_LIVE_DIR="${CASCADE_LIVE_DIR:-$(mktemp -d)}"
  echo
  echo "ACP bridge, live:"
  (cd "$repo/crates/cascade-chat" && cargo test --test live_chat_commands -- --ignored --test-threads 2 2>&1 \
    | grep -E "^test |^test result|panicked") || status=1
fi
exit $status
