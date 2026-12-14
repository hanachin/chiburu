//! Restore compressed active data at instantiation, using initially zeroed memory.
use super::binary::{push_leb, push_vec, Module, Result, Rewrite};
use super::sequence::{indexed, Sequence};
use super::{entropy, range_lz};
use serde_json::{json, Value};
use std::collections::HashMap;

const IMAGE_LIMIT: usize = 8 * 1024 * 1024;
const PAGE_BYTES: usize = 65_536;

fn extension(bytes: &mut Vec<u8>, mut size: usize) {
    while size >= 255 {
        bytes.push(255);
        size -= 255;
    }
    bytes.push(size as u8);
}

fn longest_match(data: &[u8], position: usize, candidates: &[usize]) -> (usize, usize) {
    let mut length = 0;
    let mut previous = 0;
    for &candidate in candidates.iter().rev().take(32) {
        if position - candidate > 65535 {
            break;
        }
        let mut matched = 4;
        while position + matched < data.len() - 5 && data[candidate + matched] == data[position + matched] {
            matched += 1;
        }
        if matched > length {
            length = matched;
            previous = candidate;
        }
    }
    (length, previous)
}

/// LZ4-style commands with shorter encodings for nearby match distances.
fn compress(data: &[u8], look_ahead: bool) -> Vec<u8> {
    let mut positions: HashMap<[u8; 4], Vec<usize>> = HashMap::new();
    let mut output = Vec::new();
    let (mut anchor, mut position) = (0, 0);
    let key = |i| data[i..i + 4].try_into().unwrap();
    while position + 12 <= data.len() {
        let current = key(position);
        let (length, previous) = longest_match(data, position, positions.get(&current).map_or(&[], Vec::as_slice));
        let chain = positions.entry(current).or_default();
        chain.push(position);
        if chain.len() > 64 {
            chain.drain(..chain.len() - 32);
        }
        // Defer a short match if one more literal exposes a longer match.
        if length < 4
            || look_ahead
                && position + 13 <= data.len()
                && longest_match(
                    data,
                    position + 1,
                    positions.get(&key(position + 1)).map_or(&[], Vec::as_slice),
                )
                .0 > length + 1
        {
            position += 1;
            continue;
        }
        let literals = position - anchor;
        output.push(((literals.min(15) as u8) << 4) | (length - 4).min(15) as u8);
        if literals >= 15 {
            extension(&mut output, literals - 15);
        }
        output.extend_from_slice(&data[anchor..position]);
        let distance = position - previous;
        match distance {
            1..=127 => output.push(distance as u8),
            128..=32767 => {
                output.push((distance as u8 & 127) | 128);
                output.push((distance >> 7) as u8);
            }
            _ => {
                output.push(0);
                output.extend_from_slice(&(distance as u16).to_le_bytes());
            }
        }
        if length - 4 >= 15 {
            extension(&mut output, length - 19);
        }
        let end = position + length;
        for i in position + 1..end {
            let chain = positions.entry(key(i)).or_default();
            chain.push(i);
            if chain.len() > 64 {
                chain.drain(..chain.len() - 32);
            }
        }
        position = end;
        anchor = end;
    }
    let literals = data.len() - anchor;
    output.push((literals.min(15) as u8) << 4);
    if literals >= 15 {
        extension(&mut output, literals - 15);
    }
    output.extend_from_slice(&data[anchor..]);
    output
}

fn signed_positive(bytes: &mut Vec<u8>, mut value: usize) {
    while value >= 64 {
        bytes.push((value & 127) as u8 | 128);
        value >>= 7;
    }
    bytes.push(value as u8);
}

#[chiburu_wasm_templates::lower]
pub(super) fn pack<'a>(m: &Module<'a>) -> Result<(Option<Module<'a>>, Value)> {
    let skip = |reason| Ok((None, json!({ "skipped": reason })));
    if m.fixed_data_layout {
        return skip("existing data segment layout");
    }
    if m.section(8).is_some() {
        return skip("existing start function");
    }
    if m.data.is_empty() {
        return skip("no active data");
    }
    let Some(minimum) = m.memory_minimum else {
        return skip("requires one defined memory");
    };
    let end = m
        .data
        .iter()
        .map(|(address, bytes)| address.saturating_add(bytes.len()))
        .max()
        .unwrap();
    if end > IMAGE_LIMIT {
        return skip("initial image exceeds packing bound");
    }
    let mut image = vec![0; end];
    for (address, bytes) in &m.data {
        image[*address..*address + bytes.len()].copy_from_slice(bytes);
    }
    let packed = compress(&image, false);
    let scratch = end.next_multiple_of(16);
    if scratch + packed.len() > minimum * PAGE_BYTES {
        return skip("insufficient zeroed scratch space");
    }
    if packed.len() + 512 >= m.data.iter().map(|(_, bytes)| bytes.len()).sum() {
        return skip("packing does not recover decoder cost");
    }
    let decoder = render_decoder(
        "",
        "",
        &format!("(local.set $src (i32.const {scratch}))"),
        &format!("(i32.const {})", scratch + packed.len()),
        &format!(
            "(memory.fill (i32.const {scratch}) (i32.const 0) (i32.const {}))",
            packed.len()
        ),
    )?;
    let mut edit = Rewrite::new(m);
    edit.push_helper((vec![], vec![]), decoder);
    let mut module = edit.apply(m)?;
    let mut data = vec![1, 0, 0x41];
    signed_positive(&mut data, scratch);
    data.push(0x0b);
    push_vec(&mut data, &packed);
    let mut start = vec![];
    push_leb(&mut start, m.ids.len());
    module.start = Some(m.ids.len());
    module.set_section(8, start);
    module.set_section(11, data);
    module.data = vec![(scratch, packed.clone().into())];
    if m.section(12).is_some() {
        module.set_section(12, vec![1]);
    }
    Ok((
        Some(module),
        json!({ "image_bytes": end, "compressed_bytes": packed.len() }),
    ))
}

#[chiburu_wasm_templates::lower]
fn render_decoder(
    data: impl crate::wasm_commands::Argument,
    parameters: impl crate::wasm_commands::Argument,
    initialize: impl crate::wasm_commands::Argument,
    source_end: impl crate::wasm_commands::Argument,
    clear: impl crate::wasm_commands::Argument,
) -> Result<Sequence> {
    let wat = include_str!("decoder.wat")
        .replace("@data@", data)
        .replace("@parameters@", parameters)
        .replace("@initialize@", initialize)
        .replace("@source_end@", source_end)
        .replace("@clear@", clear);
    decoder_body(&wat)
}

fn decoder_body(commands: &crate::wasm_commands::Code) -> Result<Sequence> {
    super::generated::template(commands, 0)?
        .into_iter()
        .next()
        .ok_or_else(|| "missing decoder function".into())
}

fn active_segment(out: &mut Vec<u8>, offset: usize, bytes: &[u8]) {
    out.extend_from_slice(&[0, 0x41]);
    signed_positive(out, offset);
    out.push(0x0b);
    push_vec(out, bytes);
}

fn constant(out: &mut Sequence, value: usize) {
    super::sequence::signed_constant(out, 0x41, value as i32 as i64);
}

#[derive(Clone, Copy)]
enum Filter {
    Delta(usize),
    Transpose(usize),
}

impl Filter {
    fn index(self) -> usize {
        match self {
            Self::Delta(_) => 0,
            Self::Transpose(_) => 1,
        }
    }

    fn stride(self) -> usize {
        match self {
            Self::Delta(stride) | Self::Transpose(stride) => stride,
        }
    }
}

struct Chunk<'a> {
    address: usize,
    raw: &'a [u8],
    plain: Vec<u8>,
    filtered: Option<(Filter, Vec<u8>)>,
}

struct Restore {
    address: usize,
    offset: usize,
    stored_bytes: usize,
    stream_bytes: usize,
    raw_bytes: usize,
    filter: Option<Filter>,
}

impl Restore {
    fn entropy(&self) -> bool {
        self.stored_bytes != self.stream_bytes
    }

    fn scratch_bytes(&self) -> usize {
        let decode = if self.entropy() {
            self.stream_bytes + self.stored_bytes + entropy::TABLE_BYTES
        } else {
            self.stream_bytes
        };
        if matches!(self.filter, Some(Filter::Transpose(_))) {
            decode.max(self.raw_bytes)
        } else {
            decode
        }
    }
}

fn filter_chunk(chunk: &[u8], plain_size: usize) -> Option<(Filter, Vec<u8>)> {
    const STRIDES: [usize; 15] = [1, 2, 3, 4, 6, 8, 12, 16, 24, 32, 48, 64, 96, 128, 256];
    if chunk.len() < 4096 || plain_size < chunk.len() / 8 {
        return None;
    }
    let mut best = None;
    let mut limit = plain_size.min(chunk.len());
    let mut transformed = Vec::with_capacity(chunk.len());
    for stride in STRIDES {
        transformed.clear();
        transformed.extend_from_slice(&chunk[..stride]);
        transformed.extend(chunk[stride..].iter().zip(chunk).map(|(&a, &b)| a.wrapping_sub(b)));
        let delta = compress(&transformed, false);
        if delta.len() + 24 < limit {
            limit = delta.len();
            best = Some((Filter::Delta(stride), delta));
        }
        if stride == 1 {
            continue;
        }
        transformed.clear();
        for lane in 0..stride {
            transformed.extend(chunk[lane..].iter().step_by(stride).copied());
        }
        let transposed = compress(&transformed, false);
        if transposed.len() + 24 < limit {
            limit = transposed.len();
            best = Some((Filter::Transpose(stride), transposed));
        }
    }
    best
}

pub(super) fn pack_chunks<'a>(m: &Module<'a>) -> Result<(Option<Module<'a>>, Value)> {
    let skip = |reason| Ok((None, json!({ "skipped": reason })));
    if m.fixed_data_layout {
        return skip("existing data segment layout");
    }
    if m.section(8).is_some() {
        return skip("existing start function");
    }
    let Some(minimum) = m.memory_minimum else {
        return skip("requires one defined memory");
    };
    let Some(end) = m
        .data
        .iter()
        .map(|(offset, bytes)| offset.saturating_add(bytes.len()))
        .max()
    else {
        return skip("no active data");
    };
    let limit = minimum * PAGE_BYTES;
    if end > IMAGE_LIMIT || end > limit {
        return skip("active data outside the packing range");
    }

    // Apply initializers in their original order, then encode the disjoint
    // ranges of the resulting image. Even overlapping initializers retain
    // their last write, and untouched memory is available as zeroed scratch.
    let mut image = vec![0; end];
    let mut ranges = Vec::new();
    for (offset, bytes) in &m.data {
        let offset = *offset;
        image[offset..offset + bytes.len()].copy_from_slice(bytes);
        if !bytes.is_empty() {
            ranges.push(offset..offset + bytes.len());
        }
    }
    ranges.sort_unstable_by_key(|part| part.start);
    let mut active = Vec::<std::ops::Range<usize>>::new();
    for part in ranges {
        if let Some(previous) = active.last_mut().filter(|previous| previous.end >= part.start) {
            previous.end = previous.end.max(part.end);
        } else {
            active.push(part);
        }
    }
    let mut previous = 0;
    let mut scratch = (0, 0);
    for part in active.iter().cloned().chain({
        let bound = limit.min(end + PAGE_BYTES);
        [bound..bound]
    }) {
        let available = (part.start - previous).min(PAGE_BYTES);
        if available > scratch.1 {
            scratch = (previous, available);
        }
        previous = part.end;
    }
    let (scratch, chunk_bytes) = scratch;
    if chunk_bytes < 1024 {
        return skip("insufficient zeroed scratch space");
    }

    let mut chunks = Vec::new();
    for part in active {
        for (i, chunk) in image[part.clone()].chunks(chunk_bytes).enumerate() {
            let mut plain = compress(chunk, false);
            if chunk.len() >= 4096 {
                let lazy = compress(chunk, true);
                if lazy.len() < plain.len() {
                    plain = lazy;
                }
            }
            chunks.push(Chunk {
                address: part.start + i * chunk_bytes,
                raw: chunk,
                filtered: filter_chunk(chunk, plain.len()),
                plain,
            });
        }
    }
    let mut best = write_chunks(m, &chunks, scratch, chunk_bytes, minimum, false)?;
    if chunks.iter().any(|chunk| chunk.filtered.is_some()) {
        let candidate = write_chunks(m, &chunks, scratch, chunk_bytes, minimum, true)?;
        if candidate
            .0
            .as_ref()
            .is_some_and(|bytes| best.0.as_ref().is_none_or(|best| bytes.size() < best.size()))
        {
            best = candidate;
        }
    }
    let candidate = write_range_chunks(m, &chunks, scratch, chunk_bytes, minimum)?;
    if candidate
        .0
        .as_ref()
        .is_some_and(|bytes| best.0.as_ref().is_none_or(|best| bytes.size() < best.size()))
    {
        best = candidate;
    }
    Ok(best)
}

fn write_range_chunks<'a>(
    m: &Module<'a>,
    chunks: &[Chunk<'_>],
    scratch: usize,
    capacity: usize,
    minimum: usize,
) -> Result<(Option<Module<'a>>, Value)> {
    if capacity < range_lz::WORK_BYTES + 4096 {
        return Ok((None, json!({ "skipped": "adaptive decoder needs more staging space" })));
    }
    let work = scratch + capacity - range_lz::WORK_BYTES;
    let mut raw = Vec::new();
    let mut packed = Vec::new();
    let mut initialize = Sequence::declarations(&[]); // no locals
    let decoder_id = m.ids.len();
    let restore_id = decoder_id + 2;
    let mut compressed_chunks = 0;
    let mut largest_payload = 0;
    for chunk in chunks {
        if chunk.raw.len() < 48 {
            raw.push((chunk.address, chunk.raw));
            continue;
        }
        let encoded = range_lz::compress(chunk.raw);
        if encoded.len() + 24 >= chunk.raw.len() || encoded.len() > work - scratch {
            raw.push((chunk.address, chunk.raw));
            continue;
        }
        constant(&mut initialize, scratch);
        constant(&mut initialize, packed.len());
        constant(&mut initialize, encoded.len());
        initialize.bulk(8); // memory.init 0 0
        constant(&mut initialize, scratch);
        constant(&mut initialize, work);
        constant(&mut initialize, chunk.address);
        constant(&mut initialize, chunk.raw.len());
        indexed(&mut initialize, 0x10, restore_id);
        constant(&mut initialize, work);
        constant(&mut initialize, 0);
        constant(&mut initialize, range_lz::WORK_BYTES);
        initialize.bulk(11); // memory.fill 0
        largest_payload = largest_payload.max(encoded.len());
        packed.extend(&encoded);
        compressed_chunks += 1;
    }
    if compressed_chunks == 0 {
        return Ok((None, json!({ "skipped": "adaptive packing yielded no payload" })));
    }
    constant(&mut initialize, scratch);
    constant(&mut initialize, 0);
    constant(&mut initialize, largest_payload);
    initialize.bulk(11); // memory.fill 0
    initialize.bulk(9);
    initialize.push(11); // data.drop 0, end
    let mut edit = Rewrite::new(m);
    for (body, (params, results)) in range_lz::decoder(decoder_id)?.into_iter().zip([(2, 1), (2, 1), (4, 0)]) {
        edit.push_helper((vec![0x7f; params], vec![0x7f; results]), body);
    }
    let mut start = Vec::new();
    push_leb(&mut start, decoder_id + edit.helpers.len());
    edit.push_helper((vec![], vec![]), initialize);
    let mut count = Vec::new();
    push_leb(&mut count, raw.len() + 1);
    let mut data = count.clone();
    data.push(1); // passive payload
    push_vec(&mut data, &packed);
    for &(address, bytes) in &raw {
        active_segment(&mut data, address, bytes);
    }
    let mut output = edit.apply(m)?;
    output.start = Some(output.ids.len() - 1);
    output.fixed_data_layout = true;
    output.data.clear();
    output.set_section(8, start);
    output.set_section(11, data);
    output.set_section(12, count);
    let report = json!({
        "initial_data_bytes": chunks.iter().map(|chunk| chunk.raw.len()).sum::<usize>(),
        "compressed_bytes": packed.len(),
        "raw_bytes": raw.iter().map(|(_, bytes)| bytes.len()).sum::<usize>(),
        "compressed_chunks": compressed_chunks,
        "scratch_offset": scratch,
        "scratch_bytes": largest_payload + range_lz::WORK_BYTES,
        "memory_pages": minimum,
        "codec": "adaptive_range_lz",
    });
    Ok((Some(output), report))
}

#[chiburu_wasm_templates::lower]
fn write_chunks<'a>(
    m: &Module<'a>,
    chunks: &[Chunk<'_>],
    scratch: usize,
    scratch_capacity: usize,
    minimum: usize,
    filters: bool,
) -> Result<(Option<Module<'a>>, Value)> {
    let mut packed = Vec::new();
    let mut unpack = Vec::new();
    let mut raw = Vec::new();
    let mut filter_counts = [0; 2];
    let mut entropy_chunks = 0;
    for chunk in chunks {
        let (bytes, filter) = match &chunk.filtered {
            Some((filter, bytes)) if filters => (bytes, Some(*filter)),
            _ => (&chunk.plain, None),
        };
        let encoded = (bytes.len() >= 4096 && bytes.len() + entropy::TABLE_BYTES < scratch_capacity)
            .then(|| entropy::encode(bytes));
        let compact = encoded.as_deref().filter(|encoded| {
            // Pay for the optional decoder once and keep both staging
            // ranges inside the originally untouched region.
            encoded.len() + 384 < bytes.len()
                && bytes.len() + encoded.len() + entropy::TABLE_BYTES <= scratch_capacity
        });
        let data = compact.unwrap_or(bytes);
        if data.len() + 24 < chunk.raw.len() {
            if let Some(filter) = filter {
                filter_counts[filter.index()] += 1;
            }
            entropy_chunks += usize::from(compact.is_some());
            unpack.push(Restore {
                address: chunk.address,
                offset: packed.len(),
                stored_bytes: data.len(),
                stream_bytes: bytes.len(),
                raw_bytes: chunk.raw.len(),
                filter,
            });
            packed.extend_from_slice(data);
        } else {
            raw.push((chunk.address, chunk.raw));
        }
    }
    if unpack.is_empty() {
        return Ok((None, json!({ "skipped": "packing does not recover decoder cost" })));
    }

    // The start function loads the passive payload and restores one chunk at
    // a time, returning the staging region to its initial zeroed state.
    let decoder = render_decoder(
        "",
        "(param $destination i32) (param $length i32)",
        &format!(
            "(local.set $src (i32.const {scratch}))
                  (local.set $out (local.get $destination))"
        ),
        &format!("(i32.add (i32.const {scratch}) (local.get $length))"),
        &format!("(memory.fill (i32.const {scratch}) (i32.const 0) (local.get $length))"),
    )?;
    let decoder_id = m.ids.len();
    let mut edit = Rewrite::new(m);
    edit.push_helper((vec![0x7f; 2], vec![]), decoder);
    let entropy_id = if entropy_chunks > 0 {
        let id = decoder_id + edit.helpers.len();
        edit.push_helper((vec![0x7f; 4], vec![]), decoder_body(&include_str!("entropy.wat"))?);
        Some(id)
    } else {
        None
    };
    let mut filter_ids = [usize::MAX; 2];
    if filter_counts != [0; 2] {
        let wat = include_str!("restore_data.wat").replace("@scratch@", scratch);
        for (filter, body) in super::generated::template(&wat, 0)?.into_iter().enumerate() {
            if filter_counts[filter] != 0 {
                filter_ids[filter] = decoder_id + edit.helpers.len();
                edit.push_helper((vec![0x7f; 3], vec![]), body);
            }
        }
    }
    let mut initialize = Sequence::declarations(&[]); // no locals
    for chunk in &unpack {
        let input = scratch + if chunk.entropy() { chunk.stream_bytes } else { 0 };
        constant(&mut initialize, input);
        constant(&mut initialize, chunk.offset);
        constant(&mut initialize, chunk.stored_bytes);
        initialize.bulk(8); // memory.init 0 0
        if chunk.entropy() {
            constant(&mut initialize, input);
            constant(&mut initialize, input + chunk.stored_bytes);
            constant(&mut initialize, scratch);
            constant(&mut initialize, chunk.stream_bytes);
            indexed(&mut initialize, 0x10, entropy_id.expect("entropy decoder installed"));
            constant(&mut initialize, input);
            constant(&mut initialize, 0);
            constant(&mut initialize, chunk.stored_bytes + entropy::TABLE_BYTES);
            initialize.bulk(11); // memory.fill 0
        }
        constant(&mut initialize, chunk.address);
        constant(&mut initialize, chunk.stream_bytes);
        indexed(&mut initialize, 0x10, decoder_id);
        if let Some(filter) = chunk.filter {
            constant(&mut initialize, chunk.address);
            constant(&mut initialize, chunk.raw_bytes);
            constant(&mut initialize, filter.stride());
            indexed(&mut initialize, 0x10, filter_ids[filter.index()]);
        }
    }
    initialize.bulk(9);
    initialize.push(11); // data.drop 0, end
    let mut start = Vec::new();
    push_leb(&mut start, decoder_id + edit.helpers.len());
    edit.push_helper((vec![], vec![]), initialize);
    let mut count = Vec::new();
    push_leb(&mut count, raw.len() + 1);
    let mut data = count.clone();
    data.push(1); // passive payload
    push_vec(&mut data, &packed);
    for &(address, bytes) in &raw {
        active_segment(&mut data, address, bytes);
    }
    let mut output = edit.apply(m)?;
    output.start = Some(output.ids.len() - 1);
    output.fixed_data_layout = true;
    output.data.clear();
    output.set_section(8, start);
    output.set_section(11, data);
    output.set_section(12, count);
    let mut report = json!({
        "initial_data_bytes": chunks.iter().map(|chunk| chunk.raw.len()).sum::<usize>(),
        "compressed_bytes": packed.len(),
        "raw_bytes": raw.iter().map(|(_, bytes)| bytes.len()).sum::<usize>(),
        "compressed_chunks": unpack.len(),
        "entropy_chunks": entropy_chunks,
        "scratch_offset": scratch,
        "scratch_bytes": unpack.iter().map(Restore::scratch_bytes).max().unwrap(),
        "memory_pages": minimum,
    });
    if filter_counts != [0; 2] {
        report["delta_chunks"] = json!(filter_counts[0]);
        report["transposed_chunks"] = json!(filter_counts[1]);
    }
    Ok((Some(output), report))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fmt::Write as _;

    #[test]
    fn packs_skewed_immutable_data_with_entropy_decoding() {
        let mut seed = 7337u32;
        let image: Vec<_> = (0..32_000)
            .map(|_| {
                seed ^= seed << 13;
                seed ^= seed >> 17;
                seed ^= seed << 5;
                (32 + seed % 30) as u8
            })
            .collect();
        let mut data = String::new();
        for byte in &image {
            write!(&mut data, "\\{byte:02x}").unwrap();
        }
        let original = wat::parse_str(format!(
            r#"(module
            (memory (export "memory") 2)
            (data (i32.const 0) "{data}")
            (func (export "read") (result i32) (i32.load8_u (i32.const 100))))"#
        ))
        .unwrap();
        let parsed = Module::parse(&original).unwrap();
        let chunk = Chunk {
            address: 0,
            raw: &image,
            plain: compress(&image, true),
            filtered: None,
        };
        // Exercise the entropy decoder even when the adaptive codec wins
        // size selection for this fixture.
        let (output, report) = write_chunks(&parsed, &[chunk], image.len(), 65_536, 2, false).unwrap();
        let packed = output.unwrap().encode();
        assert_eq!(report["entropy_chunks"], 1);
        assert!(packed.len() < original.len() * 4 / 5);
        wasmparser::Validator::new().validate_all(&packed).unwrap();
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("entropy-input.wasm"), original).unwrap();
            std::fs::write(directory.join("entropy-output.wasm"), packed).unwrap();
        }
    }

    #[test]
    fn restores_adaptively_packed_chunks_and_clears_the_workspace() {
        let mut random = 123u32;
        let block: Vec<_> = (0..32_768)
            .map(|index| {
                random ^= random << 13;
                random ^= random >> 17;
                random ^= random << 5;
                if index % 23 < 11 {
                    random as u8
                } else {
                    (index % 13) as u8
                }
            })
            .collect();
        let mut large = block.clone();
        large.extend(block);
        let repeated = b"abcdefghijkl".repeat(215);
        let raw = b"\xff\x01\x00";
        let entries = [
            (4, large.as_slice()),
            (68000, repeated.as_slice()),
            (74000, raw.as_slice()),
        ];
        let mut wat = "(module (memory (export \"memory\") 2 2) (func (export \"noop\"))".to_owned();
        for (address, bytes) in entries {
            write!(&mut wat, " (data (i32.const {address}) \"").unwrap();
            for byte in bytes {
                write!(&mut wat, "\\{byte:02x}").unwrap();
            }
            wat.push_str("\")");
        }
        wat.push(')');
        let original = wat::parse_str(wat).unwrap();
        let parsed = Module::parse(&original).unwrap();
        let chunks: Vec<_> = entries
            .iter()
            .map(|&(address, raw)| Chunk {
                address,
                raw,
                plain: Vec::new(),
                filtered: None,
            })
            .collect();
        let (output, report) = write_range_chunks(&parsed, &chunks, 75200, 55_872, 2).unwrap();
        let packed = output.unwrap().encode();
        assert_eq!(report["compressed_chunks"], 2);
        assert_eq!(report["raw_bytes"], raw.len());
        assert_eq!(report["codec"], "adaptive_range_lz");
        assert!(packed.len() < original.len() / 2);
        wasmparser::Validator::new().validate_all(&packed).unwrap();
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("adaptive-packing-input.wasm"), original).unwrap();
            std::fs::write(directory.join("adaptive-packing-output.wasm"), packed).unwrap();
        }
    }
}
