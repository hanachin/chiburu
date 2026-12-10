//! The byte-oriented codecs used when the format and its input are known.
use crate::builtins::Failure;

pub(crate) fn error(class: &str, message: &str) -> Failure {
    Failure::Ruby(crate::value::Value::error_with_message(class, crate::value::Value::text(message)))
}

pub(crate) fn encode_text(kind: u8, count: Option<u32>, bytes: &[u8]) -> Result<Vec<u8>, Failure> {
    let count = count.map(|n| n as usize);
    let result = match kind {
        b'a' | b'A' | b'Z' => {
            let n = count.unwrap_or(bytes.len() + usize::from(kind == b'Z'));
            let mut result = bytes[..n.min(bytes.len())].to_vec();
            result.resize(n, if kind == b'A' { b' ' } else { 0 });
            result
        }
        b'b' | b'B' | b'h' | b'H' => {
            let bits = if matches!(kind, b'b' | b'B') { 1 } else { 4 };
            let per = 8 / bits;
            let n = count.unwrap_or(bytes.len()).min(bytes.len());
            let mut result = vec![0; n.div_ceil(per)];
            for (i, &byte) in bytes.iter().take(n).enumerate() {
                let digit = if bits == 1 { byte & 1 } else {
                    hex(byte).ok_or("literal hex pack requires hexadecimal digits")?
                };
                let shift = (if matches!(kind, b'B' | b'H') { per - 1 - i % per } else { i % per }) * bits;
                result[i / per] |= digit << shift;
            }
            result
        }
        b'M' => quoted_printable(bytes, count.filter(|n| *n > 1).unwrap_or(72)),
        b'u' => uuencode(bytes, count.filter(|n| *n > 1).unwrap_or(45)),
        _ => return Err("unsupported String pack directive".into()),
    };
    Ok(result)
}

pub(crate) fn decode_text(kind: u8, count: Option<u32>, bytes: &[u8]) -> Result<(Vec<u8>, usize), Failure> {
    let count = count.map(|n| n as usize);
    Ok(match kind {
        b'a' | b'A' | b'Z' => {
            let take = count.unwrap_or(bytes.len()).min(bytes.len());
            let field = &bytes[..take];
            let end = match kind {
                b'Z' => field.iter().position(|b| *b == 0).unwrap_or(take),
                b'A' => field.iter().rposition(|b| !matches!(*b, 0 | b' ' | b'\t'..=b'\r'))
                    .map_or(0, |i| i + 1),
                _ => take,
            };
            (field[..end].to_vec(), if kind == b'Z' && count.is_none() && end < take { end + 1 } else { take })
        }
        b'b' | b'B' | b'h' | b'H' => {
            let bits = if matches!(kind, b'b' | b'B') { 1 } else { 4 };
            let per = 8 / bits;
            let available = bytes.len() * per;
            let take = count.unwrap_or(available).min(available);
            let digits = b"0123456789abcdef";
            let result = (0..take).map(|i| {
                let shift = (if matches!(kind, b'B' | b'H') { per - 1 - i % per } else { i % per }) * bits;
                digits[((bytes[i / per] >> shift) & ((1 << bits) - 1)) as usize]
            }).collect();
            (result, take.div_ceil(per))
        }
        b'M' => (unquoted_printable(bytes), bytes.len()),
        b'u' => (uudecode(bytes), bytes.len()),
        _ => return Err("unsupported String unpack directive".into()),
    })
}

fn hex(byte: u8) -> Option<u8> {
    (byte as char).to_digit(16).map(|digit| digit as u8)
}

fn quoted_printable(bytes: &[u8], width: usize) -> Vec<u8> {
    let digits = b"0123456789ABCDEF";
    let mut out = Vec::new();
    let mut column = 0;
    for (i, &byte) in bytes.iter().enumerate() {
        match byte {
            b'\n' => { out.push(byte); column = 0; }
            b'\t' | b' '..=b'~' if byte != b'=' && !(
                matches!(byte, b' ' | b'\t') && bytes.get(i + 1) == Some(&b'\n')
            ) => { out.push(byte); column += 1; }
            _ => {
                out.extend([b'=', digits[(byte >> 4) as usize], digits[(byte & 15) as usize]]);
                column += 3;
            }
        }
        if column > width {
            out.extend_from_slice(b"=\n");
            column = 0;
        }
    }
    if column > 0 {
        out.extend_from_slice(b"=\n");
    }
    out
}

fn unquoted_printable(mut bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    while let Some((&first, rest)) = bytes.split_first() {
        bytes = rest;
        if first != b'=' {
            out.push(first);
            continue;
        }
        if let Some(rest) = bytes.strip_prefix(b"\r\n").or_else(|| bytes.strip_prefix(b"\n")) {
            bytes = rest;
        } else if let [first, second, rest @ ..] = bytes {
            let Some(a) = hex(*first) else { break };
            let Some(b) = hex(*second) else { break };
            out.push(a << 4 | b);
            bytes = rest;
        } else {
            break;
        }
    }
    out
}

fn uuencode(bytes: &[u8], width: usize) -> Vec<u8> {
    let ascii = |n: u8| if n == 0 { b'`' } else { 32 + n };
    let mut out = Vec::new();
    for line in bytes.chunks(width) {
        out.push(ascii((line.len() & 63) as u8));
        for chunk in line.chunks(3) {
            let mut group = [0; 3];
            group[..chunk.len()].copy_from_slice(chunk);
            let [a, b, c] = group;
            out.extend([a >> 2, (a & 3) << 4 | b >> 4, (b & 15) << 2 | c >> 6, c & 63].map(ascii));
        }
        out.push(b'\n');
    }
    if !bytes.is_empty() {
        out.extend_from_slice(b"`\n");
    }
    out
}

fn uudecode(bytes: &[u8]) -> Vec<u8> {
    let digit = |byte| match byte {
        b' '..=b'_' => Some(byte - 32),
        b'`' => Some(0),
        _ => None,
    };
    let mut out = Vec::new();
    for mut line in bytes.split(|byte| matches!(byte, b'\r' | b'\n')) {
        while let [b' ' | b'\t', rest @ ..] = line {
            line = rest;
        }
        let Some((&first, data)) = line.split_first() else { continue };
        let Some(length) = digit(first) else { break };
        if length == 0 {
            break;
        }
        let first = out.len();
        for group in data.chunks_exact(4).take(usize::from(length).div_ceil(3)) {
            let [Some(a), Some(b), Some(c), Some(d)] = [group[0], group[1], group[2], group[3]].map(digit) else { break };
            out.extend([a << 2 | b >> 4, b << 4 | c >> 2, c << 6 | d]);
        }
        out.truncate(out.len().min(first + usize::from(length)));
    }
    out
}

pub(crate) fn encode_ber(value: i64) -> Result<Vec<u8>, Failure> {
    let mut value = u64::try_from(value).map_err(|_| error("ArgumentError", "can't compress negative numbers"))?;
    let mut out = vec![(value & 127) as u8];
    value >>= 7;
    while value != 0 {
        out.push(128 | (value & 127) as u8);
        value >>= 7;
    }
    out.reverse();
    Ok(out)
}

pub(crate) fn decode_ber(bytes: &[u8]) -> Result<(i64, usize), Failure> {
    let mut value = 0i64;
    for (i, &byte) in bytes.iter().enumerate() {
        value = value.checked_mul(128).filter(|_| i < 9).map(|n| n | i64::from(byte & 127))
            .ok_or_else(|| error("RangeError", "BER unpacking 'w' overflow"))?;
        if byte & 128 == 0 {
            return Ok((value, i + 1));
        }
    }
    Ok((value, bytes.len()))
}

pub(crate) fn encode_unicode(value: i64) -> Result<Vec<u8>, Failure> {
    let cp = u32::try_from(value).ok().filter(|value| *value <= 0x10ffff)
        .ok_or_else(|| error("RangeError", "pack(U): value out of range"))?;
    if let Some(ch) = char::from_u32(cp) {
        return Ok(ch.encode_utf8(&mut [0; 4]).as_bytes().to_vec());
    }
    // mruby's U directive also accepts the UTF-16 surrogate code points.
    Ok(vec![0xe0 | (cp >> 12) as u8, 0x80 | ((cp >> 6) & 63) as u8, 0x80 | (cp & 63) as u8])
}

pub(crate) fn decode_unicode(bytes: &[u8]) -> Result<(i64, usize), Failure> {
    let malformed = || error("ArgumentError", "malformed UTF-8 character");
    let (len, first, minimum) = match bytes.first().copied().ok_or_else(malformed)? {
        byte @ 0..=127 => return Ok((i64::from(byte), 1)),
        byte @ 0xc0..=0xdf => (2, byte & 31, 0x80),
        byte @ 0xe0..=0xef => (3, byte & 15, 0x800),
        byte @ 0xf0..=0xf4 => (4, byte & 7, 0x10000),
        _ => return Err(malformed()),
    };
    let mut value = i64::from(first);
    for &byte in bytes.get(1..len).ok_or_else(malformed)? {
        if byte & 0xc0 != 0x80 {
            return Err(malformed());
        }
        value = value << 6 | i64::from(byte & 63);
    }
    if value < minimum {
        return Err(error("ArgumentError", "redundant UTF-8 sequence"));
    }
    if value > 0x10ffff {
        return Err(malformed());
    }
    Ok((value, len))
}
