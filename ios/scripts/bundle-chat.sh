#!/bin/bash
set -euo pipefail
# Use the exact, already-built desktop entry point and its lazy-loaded modules.
source_dir="$SRCROOT/../macos/Resources/ChatPage"
destination="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/ChatPage"
mkdir -p "$destination"
/usr/bin/rsync -a --delete --delete-excluded \
    --include='ChatPage.*' --include='TranscriptRows.js' --include='chunk-*' --include='*.worker.js' --exclude='*' \
    "$source_dir/" "$destination/"
for ext in html css js; do test -s "$destination/ChatPage.$ext"; done
test -s "$destination/TranscriptRows.js"
