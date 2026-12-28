fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    #[cfg(all(target_os = "macos", feature = "sparkle"))]
    println!("cargo:rustc-link-arg=-Wl,-rpath,@executable_path/../Frameworks");
}
