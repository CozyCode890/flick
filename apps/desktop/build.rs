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

/// Builds a 32-bit Win32 `.res` file containing `RT_ICON` entries and
/// `RT_GROUP_ICON` ID 1 (the resource ID GPUI's `LoadImageW` and Windows Shell
/// expect) directly from an `.ico` file, without requiring external tools.
fn build_icon_res(ico: &[u8]) -> Vec<u8> {
    assert!(ico.len() >= 6, "flick.ico is too short");
    let reserved = u16::from_le_bytes([ico[0], ico[1]]);
    let ico_type = u16::from_le_bytes([ico[2], ico[3]]);
    let count = u16::from_le_bytes([ico[4], ico[5]]);
    assert!(
        reserved == 0 && ico_type == 1 && count > 0,
        "flick.ico has an invalid ICO header"
    );

    let dir_end = 6 + usize::from(count) * 16;
    assert!(ico.len() >= dir_end, "flick.ico directory is truncated");

    let mut res = Vec::new();
    // Standard 32-byte empty header that identifies a 32-bit .res file.
    write_res_entry(&mut res, 0, 0, 0, 0, &[]);

    let mut group_icon = Vec::with_capacity(6 + usize::from(count) * 14);
    group_icon.extend_from_slice(&ico[..6]);

    for i in 0..usize::from(count) {
        let entry = &ico[6 + i * 16..6 + (i + 1) * 16];
        let size = u32::from_le_bytes([entry[8], entry[9], entry[10], entry[11]]) as usize;
        let offset = u32::from_le_bytes([entry[12], entry[13], entry[14], entry[15]]) as usize;
        let end = offset.checked_add(size).expect("ICO image offset overflow");
        assert!(end <= ico.len(), "flick.ico image {i} is out of bounds");

        let icon_id = (i + 1) as u16;
        // RT_ICON = 3
        write_res_entry(&mut res, 3, icon_id, 0x1030, 0x0409, &ico[offset..end]);

        // GRPICONDIRENTRY matches ICONDIRENTRY[0..12] followed by nID: u16.
        group_icon.extend_from_slice(&entry[..12]);
        group_icon.extend_from_slice(&icon_id.to_le_bytes());
    }

    // RT_GROUP_ICON = 14, resource ID = 1
    write_res_entry(&mut res, 14, 1, 0x1030, 0x0409, &group_icon);
    res
}

fn write_res_entry(
    out: &mut Vec<u8>,
    type_id: u16,
    name_id: u16,
    memory_flags: u16,
    language_id: u16,
    data: &[u8],
) {
    let data_size = u32::try_from(data.len()).expect("resource exceeds 4 GiB");
    out.extend_from_slice(&data_size.to_le_bytes()); // DataSize
    out.extend_from_slice(&32u32.to_le_bytes()); // HeaderSize
    out.extend_from_slice(&0xFFFFu16.to_le_bytes()); // TYPE marker
    out.extend_from_slice(&type_id.to_le_bytes()); // TYPE id
    out.extend_from_slice(&0xFFFFu16.to_le_bytes()); // NAME marker
    out.extend_from_slice(&name_id.to_le_bytes()); // NAME id
    out.extend_from_slice(&0u32.to_le_bytes()); // DataVersion
    out.extend_from_slice(&memory_flags.to_le_bytes()); // MemoryFlags
    out.extend_from_slice(&language_id.to_le_bytes()); // LanguageId
    out.extend_from_slice(&0u32.to_le_bytes()); // Version
    out.extend_from_slice(&0u32.to_le_bytes()); // Characteristics
    out.extend_from_slice(data);
    while !out.len().is_multiple_of(4) {
        out.push(0);
    }
}
