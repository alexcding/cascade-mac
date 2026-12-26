#!/bin/bash
# The chat view the Mac shares (crates/cascade-chat-view), as a framework the app loads when a chat is first shown.
# Release builds take the small one, which takes minutes to link; Debug the quick one.
set -euo pipefail
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"
case "$PLATFORM_NAME" in
    iphoneos) target=ios platform=iPhoneOS ;;
    iphonesimulator) target=ios-sim platform=iPhoneSimulator ;;
    *) echo "error: Unsupported platform $PLATFORM_NAME" >&2; exit 1 ;;
esac
crate="$(cd "$SRCROOT/../crates/cascade-chat-view" && pwd)"
profile=ship
if [ "$CONFIGURATION" = Debug ]; then profile=release; fi
export IPHONEOS_DEPLOYMENT_TARGET
fingerprint="$("$crate/library.sh" "$target" "$profile" --fingerprint)"
framework="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/CascadeChatView.framework"
# What the framework in the app was made from. Dates say nothing here: the one kept may be older than the one it replaces.
if [ ! -f "$framework/CascadeChatView" ] || [ "$(cat "$framework/fingerprint" 2>/dev/null || true)" != "$fingerprint" ]; then
    # Builds it, or finds the one this Mac built before from the same source.
    built="$("$crate/library.sh" "$target" "$profile")"
    rm -rf "$framework"
    mkdir -p "$framework"
    cp "$built" "$framework/CascadeChatView"
    mkdir "$framework/Licenses"
    cp "$crate"/licenses/* "$framework/Licenses/"
    cp "$crate/vendor/gpui-kit/LICENSE-APACHE" "$framework/Licenses/GPUI-LICENSE-APACHE"
    /usr/bin/install_name_tool -id @rpath/CascadeChatView.framework/CascadeChatView "$framework/CascadeChatView"
    /usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string CascadeChatView" -c "Add :CFBundleIdentifier string com.alexcding.cascades.chatview" \
        -c "Add :CFBundleName string CascadeChatView" -c "Add :CFBundlePackageType string FMWK" -c "Add :CFBundleInfoDictionaryVersion string 6.0" \
        -c "Add :CFBundleShortVersionString string 1.0" -c "Add :CFBundleVersion string 1" -c "Add :MinimumOSVersion string $IPHONEOS_DEPLOYMENT_TARGET" \
        -c "Add :CFBundleSupportedPlatforms array" -c "Add :CFBundleSupportedPlatforms:0 string $platform" "$framework/Info.plist" >/dev/null
    # Only for the source it was built from: edited meanwhile, the next build looks again. Before the signature, which covers it.
    if [ "$("$crate/library.sh" "$target" "$profile" --fingerprint)" = "$fingerprint" ]; then echo "$fingerprint" > "$framework/fingerprint"; fi
    /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$framework" ||
        { rm -f "$framework/fingerprint"; echo "error: Could not sign the chat view" >&2; exit 1; } # or the next build would take it as done
fi
