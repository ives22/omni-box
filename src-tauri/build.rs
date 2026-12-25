fn main() {
    #[cfg(target_os = "macos")]
    {
        use std::env;
        use std::path::PathBuf;
        use std::process::Command;

        println!("cargo:rerun-if-changed=src/macos_launcher.m");

        let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR not set"));
        let obj_path = out_dir.join("macos_launcher.o");
        let lib_path = out_dir.join("libomnibox_macos_launcher.a");

        let status = Command::new("/usr/bin/clang")
            .args([
                "-c",
                "src/macos_launcher.m",
                "-o",
                obj_path.to_str().unwrap(),
                "-fobjc-arc",
                "-O3",
                "-Wall",
                "-Wno-deprecated-declarations",
            ])
            .status()
            .expect("Failed to invoke /usr/bin/clang for macos_launcher.m");

        if !status.success() {
            panic!("Failed to compile src/macos_launcher.m");
        }

        let ar_status = Command::new("/usr/bin/ar")
            .args([
                "crs",
                lib_path.to_str().unwrap(),
                obj_path.to_str().unwrap(),
            ])
            .status()
            .expect("Failed to invoke /usr/bin/ar");

        if !ar_status.success() {
            panic!("Failed to archive libomnibox_macos_launcher.a");
        }

        println!("cargo:rustc-link-search=native={}", out_dir.display());
        println!("cargo:rustc-link-lib=static=omnibox_macos_launcher");
        println!("cargo:rustc-link-lib=framework=Cocoa");
        println!("cargo:rustc-link-lib=framework=Carbon");
        println!("cargo:rustc-link-lib=framework=QuartzCore");
    }

    tauri_build::build()
}
