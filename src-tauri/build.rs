use std::{env, path::PathBuf, process::Command};
fn main() {
    if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        println!("cargo:rerun-if-changed=mac");
        let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
        let arch = if env::var("CARGO_CFG_TARGET_ARCH").unwrap() == "aarch64" {
            "arm64"
        } else {
            "x86_64"
        };
        let dylib = out.join("libChatCapture.dylib");
        let result = Command::new("xcrun")
            .args([
                "swiftc",
                "-swift-version",
                "5",
                "-target",
                &format!("{arch}-apple-macosx14.0"),
                "-O",
                "-emit-library",
                "-module-name",
                "ChatCapture",
                "-Xlinker",
                "-install_name",
                "-Xlinker",
                "@rpath/libChatCapture.dylib",
                "mac/Bridge.swift",
                "mac/Recognition.swift",
                "mac/Sample.swift",
                "-o",
            ])
            .arg(&dylib)
            .status()
            .expect("swiftc required");
        assert!(result.success());
        let dest = out
            .ancestors()
            .find(|p| p.ends_with("build"))
            .unwrap()
            .parent()
            .unwrap();
        std::fs::copy(dylib, dest.join("libChatCapture.dylib")).unwrap();
        println!("cargo:rustc-link-search=native={}", out.display());
        println!("cargo:rustc-link-lib=dylib=ChatCapture");
        for rpath in [
            "@executable_path/../Frameworks",
            "@executable_path",
            "@executable_path/..",
        ] {
            println!("cargo:rustc-link-arg=-Wl,-rpath,{rpath}");
        }
    }
    tauri_build::build();
}
