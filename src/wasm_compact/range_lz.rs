//! Adaptive coding for short immutable Wasm memory images. The LZ match
//! stream codes distances, lengths and literals with separate predictions.
use super::binary::{indexed, Result};
use std::collections::HashMap;

const WINDOW: usize = 65_536;
const PROB_TOTAL: u32 = 2048;
const TOKEN_ADAPT: u32 = 4;
const LITERAL_ADAPT: u32 = 3;
const NORMALIZE: u32 = 1 << 24;
const POSITIONS: usize = 4;
const REPEAT: usize = 8;
const REPEAT_INDEX: usize = 10;
const INTEGER: usize = 16;
const WIDTH: usize = 17 * 17;
const LITERAL: usize = INTEGER + WIDTH * (4 + 2 * POSITIONS);
const PROBABILITIES: usize = LITERAL + 8 * 3 * 256;
pub(super) const WORK_BYTES: usize = 32 + 2 * PROBABILITIES;

struct Encoder {
    probabilities: Vec<u16>,
    bytes: Vec<u8>,
    low: u64,
    range: u32,
    cache: u8,
    pending: usize,
}

impl Encoder {
    fn new() -> Self {
        Self {
            probabilities: vec![(PROB_TOTAL / 2) as u16; PROBABILITIES],
            bytes: Vec::new(), low: 0, range: u32::MAX, cache: 0, pending: 1,
        }
    }

    fn shift(&mut self) {
        let low = self.low as u32;
        let carry = (self.low >> 32) as u8;
        if low < 0xff00_0000 || carry != 0 {
            self.bytes.push(self.cache.wrapping_add(carry));
            self.bytes.resize(self.bytes.len() + self.pending - 1, u8::MAX.wrapping_add(carry));
            self.cache = (low >> 24) as u8;
            self.pending = 0;
        }
        self.pending += 1;
        self.low = u64::from(low << 8);
    }

    fn bit(&mut self, context: usize, bit: bool) {
        let probability = u32::from(self.probabilities[context]);
        let bound = (self.range >> 11) * probability;
        let adapt = if context >= LITERAL { LITERAL_ADAPT } else { TOKEN_ADAPT };
        let updated = if bit {
            self.low += u64::from(bound);
            self.range -= bound;
            probability - (probability >> adapt)
        } else {
            self.range = bound;
            probability + ((PROB_TOTAL - probability) >> adapt)
        };
        self.probabilities[context] = updated as u16;
        if self.range < NORMALIZE {
            self.range <<= 8;
            self.shift();
        }
    }

    fn integer(&mut self, group: usize, value: usize) {
        let base = INTEGER + WIDTH * group;
        let high = value.ilog2() as usize;
        for prefix in 0..high {
            self.bit(base + prefix, true);
        }
        self.bit(base + high, false);
        let mut tree = 1;
        for position in (0..high).rev() {
            let bit = value & (1 << position) != 0;
            let context = if tree < 16 { tree } else { 0 };
            self.bit(base + 17 + 16 * high + context, bit);
            tree = 2 * tree + usize::from(bit);
        }
    }

    fn literal(&mut self, value: u8, previous: u8, predicted: Option<u8>) {
        let base = LITERAL + (previous as usize >> 5) * 768;
        let mut tree = 1;
        let mut prediction = predicted;
        for position in (0..8).rev() {
            let bit = value & (1 << position) != 0;
            let predicted = prediction.map_or(2, |byte| usize::from(byte >> position & 1));
            self.bit(base + 256 * predicted + tree, bit);
            if usize::from(bit) != predicted {
                prediction = None;
            }
            tree = 2 * tree + usize::from(bit);
        }
    }

    fn finish(mut self) -> Vec<u8> {
        for _ in 0..5 {
            self.shift();
        }
        self.bytes
    }
}

#[derive(Default, Clone, Copy)]
struct Match {
    size: usize,
    distance: usize,
    repeat: Option<usize>,
}

fn length(input: &[u8], at: usize, previous: usize) -> usize {
    input[at..].iter().zip(&input[previous..]).take_while(|(a, b)| a == b).count()
}

fn key(input: &[u8], at: usize) -> Option<u16> {
    Some(u16::from_le_bytes(input.get(at..at + 2)?.try_into().unwrap()))
}

fn find(input: &[u8], at: usize, recent: &[usize; 4], history: &HashMap<u16, Vec<usize>>) -> Match {
    let Some(key) = key(input, at) else { return Match::default() };
    let mut best = Match::default();
    for (rank, &distance) in recent.iter().enumerate() {
        if distance <= at {
            let size = length(input, at, at - distance);
            if size >= 2 && size > best.size {
                best = Match { size, distance, repeat: Some(rank) };
            }
        }
    }
    if let Some(previous) = history.get(&key) {
        for &candidate in previous.iter().rev().take(128) {
            let distance = at - candidate;
            if distance > WINDOW || at + best.size == input.len() {
                break;
            }
            if input[at + best.size] == input[candidate + best.size] {
                let size = length(input, at, candidate);
                if size > best.size && (size >= 3 || distance <= 8) {
                    best = Match { size, distance, repeat: None };
                }
            }
        }
    }
    best
}

pub(super) fn compress(input: &[u8]) -> Vec<u8> {
    assert!(input.len() <= WINDOW);
    let mut output = Encoder::new();
    let mut history: HashMap<u16, Vec<usize>> = HashMap::new();
    let mut recent = [1; 4];
    let mut at = 0;
    let mut matched = false;
    while at < input.len() {
        let mut next = find(input, at, &recent, &history);
        if (2..64).contains(&next.size) && at + 1 < input.len() {
            let following = find(input, at + 1, &recent, &history);
            let cost = usize::from(next.repeat.is_some() && following.repeat.is_none());
            if following.size > next.size + 1 + cost {
                next.size = 0;
            }
        }
        let position = at % POSITIONS;
        output.bit(usize::from(matched) * POSITIONS + position, next.size != 0);
        let consumed = if next.size == 0 {
            let previous = at.checked_sub(1).map_or(0, |index| input[index]);
            let predicted = matched.then(|| input[at - recent[0]]);
            output.literal(input[at], previous, predicted);
            1
        } else {
            let repeated = next.repeat.is_some();
            output.bit(REPEAT + usize::from(matched), repeated);
            let rank = next.repeat.unwrap_or(3);
            if repeated {
                for index in 0..3 {
                    output.bit(REPEAT_INDEX + index, rank != index);
                    if rank == index {
                        break;
                    }
                }
            }
            output.integer(4 + usize::from(repeated) * POSITIONS + position, next.size - 1);
            if !repeated {
                output.integer(next.size.min(5) - 2, next.distance);
            }
            recent.copy_within(..rank, 1);
            recent[0] = next.distance;
            next.size
        };
        matched = next.size != 0;
        for position in at..at + consumed {
            if let Some(key) = key(input, position) {
                let chain = history.entry(key).or_default();
                if chain.len() == 256 {
                    chain.drain(..128);
                }
                chain.push(position);
            }
        }
        at += consumed;
    }
    output.finish()
}

pub(super) fn decoder(first: usize) -> Result<Vec<Vec<u8>>> {
    let source = include_str!("range_lz.wat")
        .replace("@integer@", &INTEGER.to_string())
        .replace("@literal@", &LITERAL.to_string())
        .replace("@token_adapt@", &TOKEN_ADAPT.to_string())
        .replace("@literal_adapt@", &LITERAL_ADAPT.to_string());
    let wasm = wat::parse_str(&source).map_err(|error| error.to_string())?;
    let mut bodies = Vec::new();
    for payload in wasmparser::Parser::new(0).parse_all(&wasm) {
        let wasmparser::Payload::CodeSectionEntry(body) = payload.map_err(|error| error.to_string())?
        else { continue };
        let original = body.as_bytes();
        let offset = body.range().start;
        let mut ops = body.get_operators_reader().map_err(|error| error.to_string())?;
        let mut rewritten = Vec::new();
        let mut start = 0;
        while !ops.eof() {
            let at = (ops.original_position() - offset) as usize;
            let op = ops.read().map_err(|error| error.to_string())?;
            if let wasmparser::Operator::Call { function_index } = op {
                rewritten.extend_from_slice(&original[start..at]);
                indexed(&mut rewritten, 0x10, first + function_index as usize);
                start = (ops.original_position() - offset) as usize;
            }
        }
        rewritten.extend_from_slice(&original[start..]);
        bodies.push(rewritten);
    }
    Ok(bodies)
}
