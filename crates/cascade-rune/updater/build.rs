fn main() {
    println!("cargo:rerun-if-changed=src/updater.m");
    println!("cargo:rerun-if-env-changed=CASCADE_SPARKLE_DIR");
    let dir = std::env::var_os("CASCADE_SPARKLE_DIR").map(std::path::PathBuf::from)
        .unwrap_or_else(|| "../../../macos/.build/xcode/SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64".into());
    let dir = dir
        .canonicalize()
        .expect("Resolve the Mac project's Sparkle dependency or set CASCADE_SPARKLE_DIR");
    println!(
        "cargo:rerun-if-changed={}/Sparkle.framework/Headers",
        dir.display()
    );
    cc::Build::new()
        .file("src/updater.m")
        .flag("-fobjc-arc")
        .flag("-fblocks")
        .flag(format!("-F{}", dir.display()))
        .compile("updater");
    println!("cargo:rustc-link-search=framework={}", dir.display());
    println!("cargo:rustc-link-lib=framework=Sparkle");
}
