fn main() {
    println!("cargo:rerun-if-changed=src/gesture.m");
    println!("cargo:rerun-if-changed=src/capture.m");
    println!("cargo:rerun-if-changed=src/sleep.m");
    println!("cargo:rerun-if-changed=src/extensions.m");
    println!("cargo:rustc-link-lib=framework=Security");
    cc::Build::new()
        .file("src/extensions.m")
        .file("src/sleep.m")
        .file("src/capture.m")
        .file("src/gesture.m")
        .flag("-fobjc-arc")
        .flag("-fblocks")
        .compile("capture");
    for framework in ["CoreMedia", "CoreVideo", "VideoToolbox", "CoreGraphics"] {
        println!("cargo:rustc-link-lib=framework={framework}");
    }
}
