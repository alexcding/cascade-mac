fn main() {
    println!("cargo:rerun-if-changed=src/nearby.m");
    println!("cargo:rerun-if-changed=src/outside.m");
    println!("cargo:rerun-if-changed=src/display.m");
    println!("cargo:rerun-if-changed=src/control.m");
    println!("cargo:rerun-if-changed=src/listen.m");
    println!("cargo:rerun-if-changed=src/media.m");
    println!("cargo:rerun-if-changed=src/pictures.m");
    println!("cargo:rerun-if-changed=src/voice.m");
    println!("cargo:rerun-if-changed=src/aac.m");
    println!("cargo:rerun-if-env-changed=CASCADE_WEBRTC_DIR");
    let rtc = std::env::var("CASCADE_WEBRTC_DIR").unwrap_or_else(|_| "../../../macos/.build/xcode/SourcePackages/artifacts/webrtc/WebRTC/WebRTC.xcframework/macos-x86_64_arm64".into());
    let mut build = cc::Build::new();
    if let Ok(path) = std::path::Path::new(&rtc).canonicalize() {
        println!(
            "cargo:rerun-if-changed={}/WebRTC.framework/Headers",
            path.display()
        );
        build.flag(format!("-F{}", path.display()));
    }
    build
        .file("src/voice.m")
        .file("src/aac.m")
        .file("src/pictures.m")
        .file("src/media.m")
        .file("src/nearby.m")
        .file("src/outside.m")
        .file("src/display.m")
        .file("src/control.m")
        .file("src/listen.m")
        // Keep the 27.3 per-app Accessibility symbols weak on macOS 26.
        .flag("-mmacosx-version-min=26.0")
        .flag("-fobjc-arc")
        .flag("-fblocks")
        .compile("media");
    for framework in [
        "Foundation",
        "Network",
        "SystemConfiguration",
        "AppKit",
        "Carbon",
        "ApplicationServices",
        "AVFoundation",
        "AudioToolbox",
        "SoundAnalysis",
        "UserNotifications",
        "CoreMedia",
        "CoreVideo",
        "VideoToolbox",
        "CoreGraphics",
        "ImageIO",
        "ScreenCaptureKit",
    ] {
        println!("cargo:rustc-link-lib=framework={framework}");
    }
}
