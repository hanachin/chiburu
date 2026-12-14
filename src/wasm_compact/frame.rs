//! Encode shared-body operands in rows, omitting columns proved by arithmetic.
use super::{i32_const, integer, load};
use crate::wasm_compact::sequence::{indexed, Sequence};
use std::collections::HashMap;
use std::ops::Range;

/// Place immutable operand tables in a common byte pool. The dispatcher
/// records in the prefix are written separately and cannot be shared here.
pub(super) fn pack_tables(data: &mut Vec<u8>, prefix: usize, ranges: &[Range<usize>]) -> Vec<usize> {
    let mut order: Vec<_> = (0..ranges.len()).collect();
    order.sort_unstable_by(|&a, &b| {
        ranges[b]
            .len()
            .cmp(&ranges[a].len())
            .then_with(|| data[ranges[a].clone()].cmp(&data[ranges[b].clone()]))
    });
    let mut addresses = vec![prefix; ranges.len()];
    let mut pool = Vec::with_capacity(data.len());
    pool.extend_from_slice(&data[..prefix]);
    for index in order {
        let bytes = &data[ranges[index].clone()];
        if bytes.is_empty() {
            continue;
        }
        let stored = &pool[prefix..];
        addresses[index] = if let Some(offset) = stored.windows(bytes.len()).position(|part| part == bytes) {
            prefix + offset
        } else {
            let overlap = suffix_overlap(stored, bytes);
            let address = pool.len() - overlap;
            pool.extend_from_slice(&bytes[overlap..]);
            address
        };
    }
    *data = pool;
    addresses
}

fn suffix_overlap(stored: &[u8], bytes: &[u8]) -> usize {
    let mut failure = vec![0; bytes.len()];
    let mut matched = 0;
    for i in 1..bytes.len() {
        while matched != 0 && bytes[i] != bytes[matched] {
            matched = failure[matched - 1];
        }
        if bytes[i] == bytes[matched] {
            matched += 1;
        }
        failure[i] = matched;
    }
    matched = 0;
    // A complete occurrence has already been checked by the caller.
    for &byte in &stored[stored.len().saturating_sub(bytes.len() - 1)..] {
        while matched != 0 && byte != bytes[matched] {
            matched = failure[matched - 1];
        }
        if byte == bytes[matched] {
            matched += 1;
        }
    }
    matched
}

#[cfg(test)]
#[test]
fn packs_operand_tables_without_sharing_dispatch_records() {
    let mut data = b"1234abcdefghdefghihijkbcd12".to_vec();
    let ranges = [4..12, 12..18, 18..22, 22..25, 25..27, 27..27];
    let original = data.clone();
    let addresses = pack_tables(&mut data, 4, &ranges);
    assert_eq!(data, b"1234abcdefghijk12");
    for (range, address) in ranges.into_iter().zip(addresses) {
        assert!(address >= 4);
        assert_eq!(data[address..address + range.len()], original[range]);
    }
}

pub(super) enum Column {
    Table {
        bias: u64,
        width: usize,
        offset: usize,
        wide: bool,
    },
    Affine {
        base: u32,
        step: u32,
    },
}

impl Column {
    fn table(values: &[u64], offset: usize, wide: bool) -> Self {
        let min = *values.iter().min().unwrap();
        let max = *values.iter().max().unwrap();
        let sign = if wide { 1 << 63 } else { 1 << 31 };
        let (mut base, mut span) = (min, max - min);
        if min < sign && max >= sign {
            let ordered = values.iter().map(|value| value ^ sign);
            let low = ordered.clone().min().unwrap();
            let high = ordered.max().unwrap();
            if high - low < span {
                (base, span) = (low ^ sign, high - low);
            }
        }
        let widths: &[usize] = if wide { &[1, 2, 4, 8] } else { &[1, 2, 4] };
        let (bias, width) = widths
            .iter()
            .find_map(|&width| {
                let limit = u64::MAX >> (64 - width * 8);
                if max <= limit {
                    Some((0, width))
                } else if span <= limit {
                    Some((base, width))
                } else {
                    None
                }
            })
            .unwrap();
        Self::Table {
            bias,
            width,
            offset,
            wide,
        }
    }

    fn affine(values: &[u64]) -> Option<Self> {
        let base = values[0] as u32;
        let step = (values[1] as u32).wrapping_sub(base);
        values
            .iter()
            .enumerate()
            .all(|(row, &value)| u64::from(base.wrapping_add(step.wrapping_mul(row as u32))) == value)
            .then_some(Self::Affine { base, step })
    }

    pub(super) fn read(&self, out: &mut Sequence, row: usize, address: usize) {
        match *self {
            Self::Affine { base, step } => {
                if step == 0 {
                    i32_const(out, base as usize);
                    return;
                }
                indexed(out, 0x20, row);
                if step != 1 {
                    i32_const(out, step as usize);
                    out.push(0x6c); // i32.mul
                }
                if base != 0 {
                    i32_const(out, base as usize);
                    out.push(0x6a); // i32.add
                }
            }
            Self::Table {
                bias,
                width,
                offset,
                wide,
            } => {
                indexed(out, 0x20, address);
                if wide {
                    let opcode = match width {
                        1 => 0x31,
                        2 => 0x33,
                        4 => 0x35,
                        8 => 0x29,
                        _ => unreachable!(),
                    };
                    out.memory(opcode, 0, offset);
                    if bias != 0 {
                        integer(out, 0x42, bias as i64);
                        out.push(0x7c); // i64.add
                    }
                } else {
                    load(out, width, offset);
                    if bias != 0 {
                        i32_const(out, bias as usize);
                        out.push(0x6a); // i32.add
                    }
                }
            }
        }
    }
}

#[derive(Default)]
pub(super) struct Encoding {
    pub(super) stride: usize,
    pub(super) columns: Vec<Column>,
    pub(super) affine: usize,
    pub(super) reused: usize,
}

impl Encoding {
    pub(super) fn append(
        values: Vec<Vec<u64>>,
        wide: impl Iterator<Item = bool>,
        uses: &[usize],
        indexed_rows: bool,
        data: &mut Vec<u8>,
    ) -> Self {
        let mut encoding = Self::default();
        let rows = values[0].len();
        let mut offsets = HashMap::new();
        let mut stored = Vec::new();
        for (index, (mut values, wide)) in values.into_iter().zip(wide).enumerate() {
            let table = Column::table(&values, encoding.stride, wide);
            let Column::Table { bias, width, .. } = table else {
                unreachable!()
            };
            if indexed_rows && !wide {
                if let Some(affine) = Column::affine(&values) {
                    let mut direct = Sequence::default();
                    let mut indirect = Sequence::default();
                    affine.read(&mut direct, 0, 0);
                    table.read(&mut indirect, 0, 0);
                    // Discount savings in data because the later packer will
                    // compress repeated bytes in this same row table.
                    if direct.len().saturating_sub(indirect.len()) * uses[index] < rows * width / 2 {
                        encoding.affine += 1;
                        encoding.columns.push(affine);
                        continue;
                    }
                }
            }
            for value in &mut values {
                *value = value.wrapping_sub(bias);
                // A negative bias can wrap at the Wasm value's width.
                if width != 8 {
                    *value &= (1 << (width * 8)) - 1;
                }
            }
            let key = (width, values);
            if indexed_rows {
                if let Some(&offset) = offsets.get(&key) {
                    encoding.reused += 1;
                    encoding.columns.push(Column::Table {
                        bias,
                        width,
                        offset,
                        wide,
                    });
                    continue;
                }
                offsets.insert(key.clone(), encoding.stride);
            }
            encoding.stride += width;
            stored.push(key);
            encoding.columns.push(table);
        }
        for row in 0..rows {
            for (width, values) in &stored {
                data.extend_from_slice(&values[row].to_le_bytes()[..*width]);
            }
        }
        encoding
    }
}
