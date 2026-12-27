#!/bin/bash
# build.sh <checkout> <gpui|rune> <output-directory>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
mac="$1/macos"
out="$3"
mkdir -p "$out"
args=()
case "$2" in
  gpui) args+=(-DGPUI) ;;
  rune) args+=("$mac/Scenes/Chat/RuneCanvas.swift") ;;
  *) exit 2 ;;
esac
clang -mmacosx-version-min=26.0 -fobjc-arc -O2 -c "$here/Measure.m" -o "$out/Measure.o"
swiftc -O -swift-version 6 -target arm64-apple-macosx26.0 -import-objc-header "$here/Measure.h" \
  "$here/Scroll.swift" "$mac/Services/Chat/ChatRows.swift" "$mac/Scenes/Chat/SharedView.swift" \
  "${args[@]}" "$out/Measure.o" -o "$out/$2"
python3 - "$here/../../mac/workload.rs" > "$out/reply.md" <<'PY'
import json, pathlib, re, sys
source = pathlib.Path(sys.argv[1]).read_text()
print(json.loads(re.search(r'^const REPLY: &str = (.+);$', source, re.M)[1]), end="")
PY
