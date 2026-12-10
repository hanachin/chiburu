//! A bytewise rANS transform for immutable data at instantiation.

pub(super) const TABLE_BYTES: usize = 1024 * 4;
pub(super) const DECODER: &str = include_str!("entropy.wat");

pub(super) fn encode(input: &[u8]) -> Vec<u8> {
    const SCALE: u32 = 1024;
    const BASE: u32 = 1 << 23;
    let mut counts = [0u32; 256];
    for &byte in input {
        counts[usize::from(byte)] += 1;
    }
    let available = SCALE - counts.iter().filter(|&&count| count != 0).count() as u32;
    let length = input.len() as u32;
    let mut frequencies = [0u32; 256];
    let mut starts = [0u32; 256];
    let mut prefix = 0;
    let mut start = 0;
    for (symbol, count) in counts.into_iter().enumerate() {
        if count == 0 {
            continue;
        }
        let next = prefix + count;
        let frequency = 1 + next * available / length - prefix * available / length;
        frequencies[symbol] = frequency;
        starts[symbol] = start;
        prefix = next;
        start += frequency;
    }
    debug_assert_eq!(start, SCALE);

    let mut stream = Vec::with_capacity(input.len());
    let mut state = BASE;
    for &byte in input.iter().rev() {
        let symbol = usize::from(byte);
        let frequency = frequencies[symbol];
        while state >= (BASE / SCALE * 256) * frequency {
            stream.push(state as u8);
            state >>= 8;
        }
        state = state / frequency * SCALE + state % frequency + starts[symbol];
    }
    let mut output = Vec::with_capacity(256 + 4 + stream.len());
    for frequency in frequencies {
        if frequency < 128 {
            output.push(frequency as u8);
        } else {
            output.push((frequency as u8 & 127) | 128);
            output.push((frequency >> 7) as u8);
        }
    }
    output.extend(state.to_le_bytes());
    output.extend(stream.into_iter().rev());
    output
}
