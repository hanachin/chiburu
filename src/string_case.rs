//! Encode the pinned GuestStringCore Unicode case table for the Wasm search.
use crate::wasm_commands::Code;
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

#[chiburu_wasm_templates::lower]
pub(crate) fn emit(mode: usize, address: usize, bytes: &[u8], data: &mut Code, functions: &mut Code) {
    crate::frame_files::passive(data, &format!("unicode_case_data_{mode}"), bytes);
    functions.push_str(&include_str!("string_case_lazy.wat")
        .replace("$unicode_case_mode_@MODE@", format!("$unicode_case_mode_{mode}"))
        .replace("$unicode_case_data_@MODE@", format!("$unicode_case_data_{mode}"))
        .replace("@TABLE@", address)
        .replace("@BYTES@", bytes.len()));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unicode_helpers_bind_function_and_data_symbols() {
        #[chiburu_wasm_templates::lower]
        fn module() -> Code {
            let mut data = Code::new();
            let mut functions = Code::new();
            for mode in 0..2 {
                emit(mode, 32 + mode * 8, &[1, 2], &mut data, &mut functions);
            }
            format!("(module (memory 1) {data}
                (func $unicode_case (param i32 i32) (result i32) (local.get 0))
                {functions}
                (func (result i32) (call $unicode_case_mode_0 (i32.const 0))
                    (call $unicode_case_mode_1)))")
        }
        let code = module();
        let wasm = crate::wasm_commands::encode(&code).unwrap();
        wasmparser::Validator::new().validate_all(&wasm).unwrap();
    }
}
