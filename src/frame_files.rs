//! Lay out immutable byte slices together and materialize source frames on demand.
use crate::wasm_commands::{Code,Part};
use crate::value::Value;
use std::collections::HashMap;
use std::ops::Range;

const FRAME_BYTES: usize = 24;
const INDIRECT_STRING_OFFSET: usize = 4;
const STRING_VIEW_SLOT_BYTES: usize = 16;
const STRING_VIEW_BYTES: usize = 170 * STRING_VIEW_SLOT_BYTES;

pub(crate) fn enabled() -> bool {
    std::env::var_os("CHIBURU_STATIC_SHARE_FRAME_FILES").is_none_or(|value| value == "1")
}

#[derive(Clone, Copy)]
pub(crate) enum Address {
    Inline(u32),
    Frame(usize),
}

#[chiburu_wasm_templates::lower]
impl Address {
    pub(crate) fn wat(self) -> Code {
        match self {
            Self::Inline(address) => format!("(i32.const {address})"),
            Self::Frame(index) => Code::address(Part::Frame(index)),

        }
    }

    fn resolve(self, frames: &[usize]) -> u32 {
        match self {
            Self::Inline(address) => address,
            Self::Frame(index) => frames[index] as u32,
        }
    }
}

struct Frame {
    value: Value,
    file_len: usize,
}

impl Frame {
    fn bytes(&self) -> &[u8] {
        let Value::Bytes(bytes) = &self.value else { unreachable!() };
        bytes
    }
}

enum Table {
    Bytes(Vec<u8>),
    Cells(Vec<Address>),
}

#[derive(Default)]
pub(crate) struct Files {
    frames: Vec<Frame>,
    frame_ids: HashMap<Value, usize>,
    tables: Vec<Table>,
}

#[derive(serde::Serialize)]
pub(crate) struct Report {
    frames: usize,
    unique_files: usize,
    original_file_bytes: usize,
    shared_file_bytes: usize,
    descriptor_bytes: usize,
    active_data_bytes: usize,
    byte_pool_bytes: usize,
    byte_pool_reused_bytes: usize,
    frame_buffer_bytes: usize,
    split_view_scratch_bytes: usize,
}

pub(crate) struct Layout {
    frame_addresses: Vec<usize>,
    table_addresses: Vec<usize>,
    pub runtime: Option<Code>,
    pub passive_data: Code,
    pub memory_end: usize,
    pub string_view_range: Range<usize>,
    pub report: Report,
}

impl Layout {
    pub(crate) fn has_lazy_frames(&self) -> bool {
        self.report.frames != 0
    }

    pub(crate) fn address(&self, part: &Part) -> i32 {
        let address = match part {
            Part::Frame(i) => self.frame_addresses[*i],
            Part::Table(i) => self.table_addresses[*i],
            _ => unreachable!("invalid address relocation"),
        };
        address as i32
    }

}

#[chiburu_wasm_templates::lower]
impl Files {
    pub(crate) fn frame(&mut self, value: &Value) -> Option<Address> {
        let Value::Bytes(bytes) = value else { return None };
        if let Some(&index) = self.frame_ids.get(value) {
            return Some(Address::Frame(index));
        }
        let (location, _) = std::str::from_utf8(bytes).ok()?.split_once(":in '")?;
        let (file, line) = location.rsplit_once(':')?;
        if file.len() <= FRAME_BYTES - 8 || line.is_empty() || !line.bytes().all(|byte| byte.is_ascii_digit()) {
            return None;
        }
        let index = self.frames.len();
        self.frame_ids.insert(value.clone(), index);
        self.frames.push(Frame { value: value.clone(), file_len: file.len() });
        Some(Address::Frame(index))
    }

    pub(crate) fn push_bytes(&mut self, bytes: Vec<u8>) -> Code {
        self.table(Table::Bytes(bytes))
    }

    pub(crate) fn push_cells(&mut self, cells: Vec<Address>) -> Code {
        self.table(Table::Cells(cells))
    }

    fn table(&mut self, table: Table) -> Code {
        let index = self.tables.len();
        self.tables.push(table);
        Code::address(Part::Table(index))
    }

    pub(crate) fn layout(
        &self, data: &mut Vec<u8>, ordinary: &HashMap<Value, u32>, string_view_tail: Option<usize>,
    ) -> Layout {
        let mut totals = HashMap::new();
        for frame in self.frames.iter().filter(|frame| !ordinary.contains_key(&frame.value)) {
            *totals.entry(&frame.bytes()[..frame.file_len]).or_insert(0usize) += 1;
        }
        let selected = |frame: &Frame| {
            let len = frame.file_len;
            // Favor cases that pay for the descriptor and leave room for the accessor.
            !ordinary.contains_key(&frame.value) && totals[&frame.bytes()[..len]] * (len - (FRAME_BYTES - 8)) > len
        };
        let original_file_bytes = self.frames.iter().filter(|frame| selected(frame)).map(|frame| frame.file_len).sum();
        let shared_file_bytes = totals.iter().filter(|(file, count)| **count * (file.len() - (FRAME_BYTES - 8)) > file.len())
            .map(|(file, _)| file.len()).sum();
        let frames = self.frames.iter().filter(|frame| selected(frame)).count();
        let share = original_file_bytes > shared_file_bytes + frames * (FRAME_BYTES - 8) + 128;

        let mut addresses = Vec::with_capacity(self.frames.len());
        for frame in &self.frames {
            addresses.push(if let Some(&address) = ordinary.get(&frame.value) {
                address as usize
            } else if share && selected(frame) {
                0
            } else {
                let address = data.len();
                data.extend(3u32.to_le_bytes());
                data.extend((frame.bytes().len() as u32).to_le_bytes());
                data.extend(frame.bytes());
                data.resize(data.len().next_multiple_of(8), 0);
                address
            });
        }
        let low = data.len();
        let mut packed = Vec::new();
        let mut literals = Vec::new();
        for (frame, address) in self.frames.iter().zip(&mut addresses) {
            if *address != 0 {
                continue;
            }
            let index = literals.len();
            literals.extend([frame.bytes()[..frame.file_len].to_vec(), frame.bytes()[frame.file_len..].to_vec()]);
            *address = low + INDIRECT_STRING_OFFSET + packed.len() * FRAME_BYTES;
            packed.push((frame, index));
        }
        let frame_padding = if packed.is_empty() { 0 } else { 2 * INDIRECT_STRING_OFFSET };
        let frame_end = low + packed.len() * FRAME_BYTES + frame_padding;
        let table_literals: Vec<_> = self.tables.iter().map(|table| match table {
                Table::Bytes(bytes) => bytes.clone(),
                Table::Cells(cells) => cells.iter().flat_map(|cell| cell.resolve(&addresses).to_le_bytes()).collect(),
        }).collect();
        let (fragments, fragment_positions) = pool(&literals);
        let (tables, table_positions) = pool(&table_literals);
        let view_bytes = string_view_tail.map_or(0, |tail| {
            let heap = (frame_end + tables.len()).next_multiple_of(8) + tail;
            let available = heap.next_multiple_of(65536) - heap;
            available.min(STRING_VIEW_BYTES) / STRING_VIEW_SLOT_BYTES * STRING_VIEW_SLOT_BYTES
        });
        let pool_base = frame_end + view_bytes;
        let memory_end = (pool_base + tables.len()).next_multiple_of(8);
        if !packed.is_empty() {
            data.resize(low + INDIRECT_STRING_OFFSET, 0);
        }
        for (frame, index) in &packed {
            for word in [3, frame.bytes().len() as u32, u32::MAX, fragment_positions[*index] as u32,
                         frame.file_len as u32, fragment_positions[*index + 1] as u32] {
                data.extend(word.to_le_bytes());
            }
        }
        data.resize(pool_base, 0);
        data.extend(&tables);
        let runtime = (pool_base != low).then(|| accessor(frame_end..pool_base, !packed.is_empty()));
        let table_addresses = table_positions.into_iter().map(|position| pool_base + position).collect();
        let mut passive_data = Code::new();
        if !packed.is_empty() {
            passive(&mut passive_data, "source_frame_bytes", &fragments);
        }
        let byte_pool_bytes = fragments.len() + tables.len();
        Layout {
            frame_addresses: addresses, table_addresses, runtime, passive_data,
            memory_end,
            string_view_range: frame_end..pool_base,
            report: Report {
                frames: packed.len(),
                unique_files: if share { totals.iter().filter(|(file, count)| **count * (file.len() - (FRAME_BYTES - 8)) > file.len()).count() } else { 0 },
                original_file_bytes: if share { original_file_bytes } else { 0 },
                shared_file_bytes: if share { shared_file_bytes } else { 0 },
                descriptor_bytes: packed.len() * (FRAME_BYTES - 8) + frame_padding,
                active_data_bytes: data.len() - view_bytes,
                byte_pool_bytes,
                byte_pool_reused_bytes: literals.iter().chain(&table_literals).map(Vec::len).sum::<usize>() - byte_pool_bytes,
                frame_buffer_bytes: 0,
                split_view_scratch_bytes: view_bytes,
            },
        }
    }
}

// Order longer slices first, then reuse a contained slice or the existing
// suffix that matches its prefix. The prefix table also bounds the scan for
// near matches.
pub(crate) fn pool(values: &[Vec<u8>]) -> (Vec<u8>, Vec<usize>) {
    let mut order: Vec<_> = (0..values.len()).collect();
    order.sort_by(|&left, &right| values[right].len().cmp(&values[left].len())
                  .then(values[left].cmp(&values[right])));
    let mut bytes = Vec::new();
    let mut positions = vec![0; values.len()];
    for index in order {
        let value = &values[index];
        if value.is_empty() {
            continue;
        }
        let mut prefix = vec![0; value.len()];
        for i in 1..value.len() {
            prefix[i] = advance(value, &prefix, prefix[i - 1], value[i]);
        }
        let mut matched = 0;
        let contained = bytes.iter().position(|&byte| {
            matched = advance(value, &prefix, matched, byte);
            matched == value.len()
        });
        if let Some(end) = contained {
            positions[index] = end + 1 - value.len();
        } else {
            positions[index] = bytes.len() - matched;
            bytes.extend(&value[matched..]);
        }
    }
    (bytes, positions)
}

fn advance(value: &[u8], prefix: &[usize], mut matched: usize, byte: u8) -> usize {
    while matched != 0 && byte != value[matched] {
        matched = prefix[matched - 1];
    }
    matched + usize::from(byte == value[matched])
}

#[chiburu_wasm_templates::lower]
fn accessor(views: Range<usize>, lazy_frames: bool) -> Code {
    let mut runtime = if lazy_frames {
        include_str!("frame_string_data.wat").to_owned()
    } else {
        include_str!("span_string_data.wat").to_owned()
    };
    if !views.is_empty() {
        runtime.push_str(&include_str!("split_views.wat")
            .replace("@START@", views.start + INDIRECT_STRING_OFFSET)
            .replace("@END@", views.end + INDIRECT_STRING_OFFSET));
    }
    runtime
}

pub(crate) fn active(wat: &mut Code, address: usize, data: &[u8]) {
    crate::wasm_commands::data(wat, None, address, data);
}

pub(crate) fn passive(wat: &mut Code, name: &str, data: &[u8]) {
    crate::wasm_commands::data(wat, Some(name), 0, data);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[chiburu_wasm_templates::lower]
    fn shares_a_file_only_for_marked_string_reads() {
        let mut files = Files::default();
        let path = "/source/日本語/".repeat(24) + "handler.rb";
        let texts: Vec<_> = [12, 24, 36].into_iter().map(|line| format!("{path}:{line}:in 'call'")).collect();
        let values: Vec<_> = texts.iter().map(|text| Value::text(text)).collect();
        let mut data = vec![0; 80];
        let ordinary_address = data.len() as u32;
        data.extend(3u32.to_le_bytes());
        data.extend((texts[2].len() as u32).to_le_bytes());
        data.extend(texts[2].as_bytes());
        data.resize(data.len().next_multiple_of(8), 0);
        let addresses: Vec<_> = values.iter().map(|value| files.frame(value).unwrap()).collect();
        let table = files.push_cells(addresses);
        let ordinary = HashMap::from([(values[2].clone(), ordinary_address)]);
        let layout = files.layout(&mut data, &ordinary, None);
        assert_eq!(layout.report.frames, 2);
        assert_eq!(layout.report.unique_files, 1);
        assert_eq!(layout.report.shared_file_bytes, path.len());
        let mut segments = Code::new();
        active(&mut segments, 0, &data);
        assert_eq!(layout.report.frame_buffer_bytes, 0);
        let heap = layout.memory_end;
        let alloc = include_str!("scalar_runtime.wat").split_once("(func $truth ").unwrap().0;
        let wat = format!(r#"(module
            (memory (export "memory") 1)
            (global $heap (mut i32) (i32.const {heap}))
            {alloc}
            {segments} {} {}
            (func (export "address") (param $index i32) (result i32)
                (i32.load (i32.add {table} (i32.shl (local.get $index) (i32.const 2)))))
            (func (export "read") (param $p i32) (result i32)
                (call $frame_string_data (local.get $p))))"#,
            layout.passive_data, layout.runtime.as_ref().unwrap(),
        );
        let arena = bumpalo::Bump::new();
        let mut builder = crate::wasm_commands::Builder::default();
        builder.append(&arena, &wat, &mut 0).unwrap();
        let (mut module, _) = builder.module(Default::default(), Default::default(), Some(&layout)).unwrap();
        let output = module.encode().unwrap();
        wasmparser::Validator::new().validate_all(&output).unwrap();
        if let Some(dir) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let dir = std::path::PathBuf::from(dir);
            std::fs::write(dir.join("frame-files.wasm"), output).unwrap();
            std::fs::write(dir.join("frame-files-original.json"),
                serde_json::to_vec(&(texts, ordinary_address)).unwrap()).unwrap();
        }
    }

    #[test]
    fn string_view_scratch_fits_in_the_existing_initial_pages() {
        let files = Files::default();
        let mut data = vec![0; 80];
        let tail = 65536 - data.len() - 48;
        let layout = files.layout(&mut data, &HashMap::new(), Some(tail));
        assert_eq!(layout.string_view_range, 80..128);
        assert_eq!(layout.memory_end + tail, 65536);
        assert!(!layout.has_lazy_frames());
        assert!(layout.passive_data.is_empty());
        let runtime = layout.runtime.unwrap();
        use crate::wasm_commands::Op;
        assert!(runtime.parts.windows(2).any(|parts|
            matches!(parts, [Part::Open(Op::Func), Part::Word(name)] if name == "$span_string_data")));
        assert!(!runtime.parts.contains(&Part::Open(Op::MemoryInit)));
        for available in [0, 8] {
            let mut data = vec![0; 80];
            let tail = 65536 - data.len() - available;
            let layout = files.layout(&mut data, &HashMap::new(), Some(tail));
            assert!(layout.string_view_range.is_empty());
        }
    }

    #[test]
    fn pools_contained_and_overlapping_byte_slices() {
        let values = [b"abcd".to_vec(), b"cdef".to_vec(), b"bc".to_vec(), b"abcd".to_vec()];
        let (bytes, positions) = pool(&values);
        assert_eq!(bytes, b"abcdef");
        assert_eq!(positions, [0, 2, 1, 0]);
    }
}
