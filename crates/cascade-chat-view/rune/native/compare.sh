#!/bin/bash
# Compare the actual embedded conversation on each side of the migration.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
base="${1:-309c49d45e74be565f847ffa397dff35e9d0131e}"
view=crates/cascade-chat-view
mkdir "$work/before"
git -C "$root" archive "$base" "$view" macos/scripts/cargo-env.sh \
  macos/Services/Chat/ChatRows.swift macos/Scenes/Chat/SharedView.swift | tar -x -C "$work/before"
export CASCADE_CHAT_VIEW_TARGET="${CASCADE_CHAT_VIEW_TARGET:-$root/macos/.build/chat-view}"
gpui="$("$work/before/$view/library.sh" mac release)"
rune="$("$root/$view/library.sh" mac release)"
"$here/build.sh" "$work/before" gpui "$work"
"$here/build.sh" "$root" rune "$work"
for round in 1 2 3; do
    order=(gpui rune)
    if [[ "$round" = 2 ]]; then order=(rune gpui); fi
    for name in "${order[@]}"; do
        echo "$name $round/3"
        "$work/$name" "${!name}" "$work/reply.md" | tee "$work/$name.$round"
    done
done
python3 "$here/report.py" "$work"
