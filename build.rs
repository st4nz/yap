use std::process::Command;

fn main() {
    #[cfg(target_os = "macos")]
    {
        let out_dir = std::env::var("OUT_DIR").expect("OUT_DIR missing");
        let obj = format!("{out_dir}/menubar.o");
        let lib = format!("{out_dir}/libmenubar.a");

        println!("cargo:rerun-if-changed=src/menubar.m");

        let status = Command::new("clang")
            .args([
                "-c",
                "-fobjc-arc",
                "-Os",
                "-Wall",
                "-Wextra",
                "src/menubar.m",
                "-o",
                &obj,
            ])
            .status()
            .expect("failed to invoke clang");
        assert!(status.success(), "clang failed to compile src/menubar.m");

        let status = Command::new("ar")
            .args(["rcs", &lib, &obj])
            .status()
            .expect("failed to invoke ar");
        assert!(status.success(), "ar failed to archive libmenubar.a");

        println!("cargo:rustc-link-search=native={out_dir}");
        println!("cargo:rustc-link-lib=static=menubar");
        println!("cargo:rustc-link-lib=framework=AppKit");
        println!("cargo:rustc-link-lib=framework=Foundation");
        println!("cargo:rustc-link-lib=framework=ApplicationServices");
        println!("cargo:rustc-link-lib=framework=AVFoundation");
        println!("cargo:rustc-link-lib=framework=CoreGraphics");
        println!("cargo:rustc-link-lib=framework=ServiceManagement");
    }
}
