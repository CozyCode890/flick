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

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    struct ResRecord<'a> {
        type_id: u16,
        name_id: u16,
        memory_flags: u16,
        language_id: u16,
        data: &'a [u8],
    }

    fn parse_res(res: &[u8]) -> Vec<ResRecord<'_>> {
        assert_eq!(res.len() % 4, 0, ".res total length must be 4-byte aligned");
        let mut records = Vec::new();
        let mut pos = 0;
        while pos < res.len() {
            assert_eq!(pos % 4, 0, ".res record at {pos} is not 4-byte aligned");
            assert!(
                pos + 32 <= res.len(),
                "truncated .res header at offset {pos}"
            );
            let data_size = u32::from_le_bytes(res[pos..pos + 4].try_into().unwrap()) as usize;
            let header_size = u32::from_le_bytes(res[pos + 4..pos + 8].try_into().unwrap());
            assert_eq!(header_size, 32, "expected 32-byte Win32 .res header");
            let type_marker = u16::from_le_bytes(res[pos + 8..pos + 10].try_into().unwrap());
            let type_id = u16::from_le_bytes(res[pos + 10..pos + 12].try_into().unwrap());
            let name_marker = u16::from_le_bytes(res[pos + 12..pos + 14].try_into().unwrap());
            let name_id = u16::from_le_bytes(res[pos + 14..pos + 16].try_into().unwrap());
            let data_version = u32::from_le_bytes(res[pos + 16..pos + 20].try_into().unwrap());
            let memory_flags = u16::from_le_bytes(res[pos + 20..pos + 22].try_into().unwrap());
            let language_id = u16::from_le_bytes(res[pos + 22..pos + 24].try_into().unwrap());
            let version = u32::from_le_bytes(res[pos + 24..pos + 28].try_into().unwrap());
            let characteristics = u32::from_le_bytes(res[pos + 28..pos + 32].try_into().unwrap());

            assert_eq!(type_marker, 0xFFFF, "expected numeric TYPE marker");
            assert_eq!(name_marker, 0xFFFF, "expected numeric NAME marker");
            assert_eq!(data_version, 0);
            assert_eq!(version, 0);
            assert_eq!(characteristics, 0);

            let data_start = pos + 32;
            let data_end = data_start + data_size;
            assert!(
                data_end <= res.len(),
                "truncated .res data at offset {pos} (need {data_size} bytes)"
            );
            let data = &res[data_start..data_end];

            let padded_end = (data_end + 3) & !3;
            assert!(
                padded_end <= res.len(),
                "missing 4-byte alignment padding at offset {data_end}"
            );
            assert!(
                res[data_end..padded_end].iter().all(|&b| b == 0),
                "non-zero padding bytes after .res record at {pos}"
            );

            records.push(ResRecord {
                type_id,
                name_id,
                memory_flags,
                language_id,
                data,
            });
            pos = padded_end;
        }
        records
    }

    #[test]
    fn builds_valid_res_from_flick_ico() {
        let icon_path =
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../../packaging/windows/flick.ico");
        let ico = std::fs::read(&icon_path).expect("read packaging/windows/flick.ico");
        let count = usize::from(u16::from_le_bytes([ico[4], ico[5]]));
        assert!(count > 0);

        let res = build_icon_res(&ico);
        let records = parse_res(&res);
        assert_eq!(records.len(), count + 2);

        // First record must be the 32-byte null header identifying a 32-bit .res file.
        assert_eq!(records[0].type_id, 0);
        assert_eq!(records[0].name_id, 0);
        assert_eq!(records[0].memory_flags, 0);
        assert_eq!(records[0].language_id, 0);
        assert!(records[0].data.is_empty());

        // Next `count` records must be RT_ICON (type 3) with IDs 1..=count.
        for i in 0..count {
            let entry = &ico[6 + i * 16..6 + (i + 1) * 16];
            let size = u32::from_le_bytes([entry[8], entry[9], entry[10], entry[11]]) as usize;
            let offset = u32::from_le_bytes([entry[12], entry[13], entry[14], entry[15]]) as usize;
            let rec = &records[i + 1];
            assert_eq!(rec.type_id, 3);
            assert_eq!(rec.name_id, (i + 1) as u16);
            assert_eq!(rec.memory_flags, 0x1030);
            assert_eq!(rec.language_id, 0x0409);
            assert_eq!(rec.data, &ico[offset..offset + size]);
        }

        // Final record must be RT_GROUP_ICON (type 14) with resource ID 1.
        let group = records.last().unwrap();
        assert_eq!(group.type_id, 14);
        assert_eq!(group.name_id, 1);
        assert_eq!(group.memory_flags, 0x1030);
        assert_eq!(group.language_id, 0x0409);
        assert_eq!(group.data.len(), 6 + count * 14);
        assert_eq!(&group.data[..6], &ico[..6]);
        for i in 0..count {
            let ico_entry = &ico[6 + i * 16..6 + (i + 1) * 16];
            let grp_entry = &group.data[6 + i * 14..6 + (i + 1) * 14];
            assert_eq!(&grp_entry[..12], &ico_entry[..12]);
            assert_eq!(
                u16::from_le_bytes([grp_entry[12], grp_entry[13]]),
                (i + 1) as u16
            );
        }
    }

    #[test]
    fn pads_odd_sized_icon_payloads_to_four_byte_boundary() {
        let mut ico = Vec::new();
        ico.extend_from_slice(&0u16.to_le_bytes()); // reserved
        ico.extend_from_slice(&1u16.to_le_bytes()); // type = ICO
        ico.extend_from_slice(&1u16.to_le_bytes()); // count = 1
        // ICONDIRENTRY (16 bytes): 5-byte image starting at offset 22
        ico.extend_from_slice(&[16, 16, 0, 0, 1, 0, 32, 0]);
        ico.extend_from_slice(&5u32.to_le_bytes());
        ico.extend_from_slice(&22u32.to_le_bytes());
        ico.extend_from_slice(&[0xDE, 0xAD, 0xBE, 0xEF, 0x42]);

        let res = build_icon_res(&ico);
        let records = parse_res(&res);
        assert_eq!(records.len(), 3);
        assert_eq!(records[1].type_id, 3);
        assert_eq!(records[1].name_id, 1);
        assert_eq!(records[1].data, &[0xDE, 0xAD, 0xBE, 0xEF, 0x42]);
        assert_eq!(records[2].type_id, 14);
        assert_eq!(records[2].name_id, 1);
    }

    #[test]
    #[should_panic(expected = "too short")]
    fn rejects_truncated_ico_header() {
        build_icon_res(&[0, 0, 1]);
    }

    #[test]
    #[should_panic(expected = "invalid ICO header")]
    fn rejects_non_ico_type() {
        // type = 2 (CUR), count = 1
        build_icon_res(&[0, 0, 2, 0, 1, 0]);
    }

    #[test]
    #[should_panic(expected = "out of bounds")]
    fn rejects_out_of_bounds_image_slice() {
        let mut ico = Vec::new();
        ico.extend_from_slice(&0u16.to_le_bytes());
        ico.extend_from_slice(&1u16.to_le_bytes());
        ico.extend_from_slice(&1u16.to_le_bytes());
        ico.extend_from_slice(&[16, 16, 0, 0, 1, 0, 32, 0]);
        ico.extend_from_slice(&100u32.to_le_bytes());
        ico.extend_from_slice(&22u32.to_le_bytes());
        build_icon_res(&ico);
    }
}
