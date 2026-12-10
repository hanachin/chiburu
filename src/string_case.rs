//! Encode the pinned GuestStringCore Unicode case table for the Wasm search.
use std::sync::OnceLock;

#[derive(serde::Deserialize)]
struct Table {
    ranges: Vec<(u32, u32, u32, i32)>,
    multiple: Vec<(u32, String)>,
}

pub(crate) fn table(upper: bool) -> &'static [u8] {
    static LOWER: OnceLock<Vec<u8>> = OnceLock::new();
    static UPPER: OnceLock<Vec<u8>> = OnceLock::new();
    let cache = if upper { &UPPER } else { &LOWER };
    cache.get_or_init(|| {
        let mut modes = serde_json::from_str::<serde_json::Value>(include_str!("contracts/string_case_tables.json"))
            .expect("pinned String case tables");
        let mode = if upper { "1" } else { "0" };
        let table: Table = serde_json::from_value(modes["modes"][mode].take())
            .expect("pinned String case table mode");
        let mut rows: Vec<_> = table.ranges.into_iter()
            .map(|(low, high, step, delta)| (low, high, step, delta as u32, Vec::new()))
            .collect();
        rows.extend(table.multiple.into_iter().map(|(cp, hex)| {
            (cp, cp, 1, 0, crate::value::unhex(&hex).expect("pinned case mapping"))
        }));
        assert!(!rows.is_empty(), "zero rows mark an uninitialized case table");
        rows.sort_unstable_by_key(|row| row.0);
        let mut data = Vec::new();
        let mut expansions = Vec::new();
        let header_size = 4 + 20 * rows.len() as u32;
        data.extend((rows.len() as u32).to_le_bytes());
        for (low, high, step, delta, bytes) in rows {
            let offset = if bytes.is_empty() { delta } else { header_size + expansions.len() as u32 };
            for field in [low, high, step, offset, bytes.len() as u32] {
                data.extend(field.to_le_bytes());
            }
            expansions.extend(bytes);
        }
        data.extend(expansions);
        data
    })
}

pub(crate) fn emit(mode: usize, address: usize, bytes: &[u8], data: &mut String, functions: &mut String) {
    crate::frame_files::passive(data, &format!("unicode_case_data_{mode}"), bytes);
    functions.push_str(&include_str!("string_case_lazy.wat")
        .replace("@MODE@", &mode.to_string())
        .replace("@TABLE@", &address.to_string())
        .replace("@BYTES@", &bytes.len().to_string()));
}
