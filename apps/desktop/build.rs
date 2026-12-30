use std::env;
use std::fs;
use std::path::PathBuf;

fn main() {
    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_env = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    if target_os != "windows" || target_env != "msvc" {
        return;
    }

    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let icon_path = manifest_dir.join("../../packaging/windows/flick.ico");
    println!("cargo::rerun-if-changed={}", icon_path.display());

    let ico = fs::read(&icon_path)
        .unwrap_or_else(|err| panic!("Failed to read Windows icon {}: {err}", icon_path.display()));
    let res = build_icon_res(&ico);

    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let res_path = out_dir.join("flick.res");
    fs::write(&res_path, res).unwrap_or_else(|err| {
        panic!("Failed to write {}: {err}", res_path.display());
    });
    println!("cargo::rustc-link-arg-bin=flick={}", res_path.display());
}

include!("src/win_icon_res.rs");
