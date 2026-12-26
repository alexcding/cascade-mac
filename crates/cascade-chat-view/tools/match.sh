#!/bin/zsh
# match.sh <message.md> [phone]: draws one message in Synara's own page and in the chat view, light and dark, in windows
# on the second display that never take the focus, and prints how far each row of ink is apart (points).
# The pictures, and one of the two side by side with what differs, are left in tools/out. KEEP=1 keeps Synara's pictures.
set -e
T=${0:a:h}; W=$T/../../../macos/web/chat; P=$T/../../../macos/Resources/ChatPage; MD=${1:a}; N=${MD:t:r}; O=$T/out; mkdir -p $O; cd $T
for s in shoot cmp; do [ $O/$s -nt $s.swift ] || swiftc -O $s.swift -o $O/$s; done
B=${CARGO_TARGET_DIR:-$T/../mac/target}/release; (cd ../mac && cargo build --release -q 2> $O/build.txt) || { grep -A12 "^error" $O/build.txt; exit 1; }
export W_=620 H=1240 JS=mac.js; [ "$2" = phone ] && { export PHONE=1 W_=402 JS=phone.js; N=$N-phone; }
for m in light dark; do
  F=$O/$N-$m; [ $m = dark ] && export DARK=1 || unset DARK
  [ -n "$KEEP" ] || W=$W_ $O/shoot $P $W/test/fixtures/claude-turn-with-approval.json bench.js $MD $F-synara.png $JS > $F.txt
  echo "== $N $m"; FOLDER=$T W=$W_ MD=$MD OUT=$F-ours.png $B/chat-page > /dev/null
  $O/cmp $F-synara.png $F-ours.png $F-both.png
done
