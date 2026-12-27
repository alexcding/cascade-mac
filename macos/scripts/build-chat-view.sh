#!/usr/bin/env bash
# The shared chat view (crates/cascade-chat-view) as a library in the app, which draws every chat with it.
# library.sh there builds it, or finds the one this Mac built before from the same source.
# Usage: build-chat-view.sh <Cascade.app> <Debug|Release>. A Release build takes the small one, which takes minutes to link.
set -euo pipefail
APP="${1:?usage: build-chat-view.sh /path/Cascade.app Debug|Release}"
crate="$(cd "$(dirname "$0")/../../crates/cascade-chat-view" && pwd)"
profile=ship
if [[ "${2:-Release}" == Debug ]]; then profile=release; fi
fingerprint="$("$crate/library.sh" mac "$profile" --fingerprint)"
library="$APP/Contents/Frameworks/libCascadeChatView.dylib"
licenses="$APP/Contents/Resources/Licenses/ChatView"
# What the library in the app was made from. Dates say nothing here: the one kept may be older than the one it replaces.
stamp="$APP/Contents/Resources/ChatView.fingerprint"
if [[ ! -f "$library" || ! -d "$licenses" || "$(cat "$stamp" 2>/dev/null || true)" != "$fingerprint" ]]; then
  built="$("$crate/library.sh" mac "$profile")"
  rm -f "$stamp"
  mkdir -p "$(dirname "$library")" "$licenses"
  # Incremental builds reuse the bundle, including notices for removed dependencies.
  /usr/bin/rsync -a --delete "$crate/licenses/" "$licenses/"
  cp "$built" "$library.tmp"
  /usr/bin/install_name_tool -id @rpath/libCascadeChatView.dylib "$library.tmp" 2>/dev/null
  /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$library.tmp"
  # A copy of the app may be running from here.
  mv -f "$library.tmp" "$library"
  # Last, and only for the source it was built from: edited meanwhile, the next build looks again.
  if [[ "$("$crate/library.sh" mac "$profile" --fingerprint)" == "$fingerprint" ]]; then echo "$fingerprint" > "$stamp"; fi
fi
