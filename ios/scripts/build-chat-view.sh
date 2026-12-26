#!/bin/bash
# The chat view the Mac shares (crates/cascade-chat-view), as a framework the app loads when a chat is first shown.
# Release builds take the small one, which takes minutes to link; Debug the quick one.
set -euo pipefail
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"
case "$PLATFORM_NAME" in
    iphoneos) target=aarch64-apple-ios platform=iPhoneOS ;;
    iphonesimulator) target=aarch64-apple-ios-sim platform=iPhoneSimulator ;;
    *) echo "error: Unsupported platform $PLATFORM_NAME" >&2; exit 1 ;;
esac
# The folder names the Rust it needs (rust-toolchain.toml); rustup keeps that one beside the others.
cd "$SRCROOT/../crates/cascade-chat-view/ios"
if command -v rustup >/dev/null && ! rustup which cargo >/dev/null 2>&1; then
    rustup toolchain install --no-self-update
fi
profile=ship
if [ "$CONFIGURATION" = Debug ]; then profile=release; fi
export CARGO_TARGET_DIR="${CASCADE_CHAT_VIEW_TARGET:-$SRCROOT/.build/chat-view}"
export IPHONEOS_DEPLOYMENT_TARGET
# The Mac's own tools are built with the Mac's SDK.
unset SDKROOT
cargo build --profile "$profile" --locked --target "$target"
built="$CARGO_TARGET_DIR/$target/$profile/libgpui_chat.dylib"
framework="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/CascadeChatView.framework"
if [ ! "$framework/CascadeChatView" -nt "$built" ] || [ ! -d "$framework/Licenses" ]; then
    rm -rf "$framework"
    mkdir -p "$framework"
    cp "$built" "$framework/CascadeChatView"
    mkdir "$framework/Licenses"
    cp ../licenses/* "$framework/Licenses/"
    cp ../vendor/gpui-kit/LICENSE-APACHE "$framework/Licenses/GPUI-LICENSE-APACHE"
    /usr/bin/install_name_tool -id @rpath/CascadeChatView.framework/CascadeChatView "$framework/CascadeChatView"
    /usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string CascadeChatView" -c "Add :CFBundleIdentifier string com.alexcding.cascades.chatview" \
        -c "Add :CFBundleName string CascadeChatView" -c "Add :CFBundlePackageType string FMWK" -c "Add :CFBundleInfoDictionaryVersion string 6.0" \
        -c "Add :CFBundleShortVersionString string 1.0" -c "Add :CFBundleVersion string 1" -c "Add :MinimumOSVersion string $IPHONEOS_DEPLOYMENT_TARGET" \
        -c "Add :CFBundleSupportedPlatforms array" -c "Add :CFBundleSupportedPlatforms:0 string $platform" "$framework/Info.plist" >/dev/null
    /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$framework"
fi
