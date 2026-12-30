use std::process::Command;

fn main() {
    #[cfg(target_os = "macos")]
    {
        let out_dir = std::env::var("OUT_DIR").expect("OUT_DIR missing");
        let menubar_obj = format!("{out_dir}/menubar.o");
        let updater_obj = format!("{out_dir}/updater.o");
        let lib = format!("{out_dir}/libmenubar.a");

        println!("cargo:rerun-if-changed=src/menubar.m");
        println!("cargo:rerun-if-changed=src/updater.m");

        for (src, obj) in [("src/menubar.m", &menubar_obj), ("src/updater.m", &updater_obj)] {
            let status = Command::new("clang")
                .args(["-c", "-fobjc-arc", "-Os", "-Wall", "-Wextra", src, "-o", obj])
                .status()
                .expect("failed to invoke clang");
            assert!(status.success(), "clang failed to compile {src}");
        }

        let status = Command::new("ar")
            .args(["rcs", &lib, &menubar_obj, &updater_obj])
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
