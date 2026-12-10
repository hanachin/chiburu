//! The legacy Float text paths specialized to source-known binary64 values.

const SCALES: [(i32, f64, f64); 9] = [
    (256, 1e256, 1e-256), (128, 1e128, 1e-128), (64, 1e64, 1e-64),
    (32, 1e32, 1e-32), (16, 1e16, 1e-16), (8, 1e8, 1e-8),
    (4, 1e4, 1e-4), (2, 1e2, 1e-2), (1, 1e1, 1e-1),
];
const PRECISION: usize = 15;

pub(crate) fn format(value: f64) -> String {
    if value.is_nan() { return "NaN".into(); }
    let sign = if value.is_sign_negative() { "-" } else { "" };
    if value.is_infinite() { return format!("{sign}Infinity"); }
    let mut magnitude = value.abs();
    if magnitude == 0.0 { return format!("{sign}0.0"); }

    // Retain the legacy exponent layout. mruby 4.0.0 scales then rounds to
    // 15 significant digits when it turns a Float into a Ruby String.
    let mut exponent = 0;
    if magnitude < 1.0 {
        for (step, large, small) in SCALES {
            if magnitude < small {
                magnitude *= large;
                exponent -= step;
            }
        }
        if magnitude < 1.0 {
            if magnitude >= 0.999999999995 {
                magnitude = 1.0;
            } else {
                magnitude *= 10.0;
                exponent -= 1;
            }
        }
    } else {
        for (step, large, small) in SCALES {
            if magnitude >= large {
                magnitude *= small;
                exponent += step;
            }
        }
        if magnitude >= 10.0 {
            magnitude *= 0.1;
            exponent += 1;
        }
    }
    let scientific = !(-4..PRECISION as i32).contains(&exponent);
    let mut significand = 0u64;
    for _ in 0..PRECISION {
        let digit = (magnitude as u64).min(9);
        significand = significand * 10 + digit;
        magnitude = (magnitude - digit as f64) * 10.0;
    }
    if magnitude >= 5.0 {
        significand += 1;
        if significand == 10u64.pow(PRECISION as u32) {
            significand /= 10;
            exponent += 1;
        }
    }
    let digits = format!("{significand:0PRECISION$}");
    let digits = digits.trim_end_matches('0');
    let (integer, fraction) = if scientific {
        digits.split_at(1)
    } else if exponent < 0 {
        return format!("{sign}0.{}{digits}", "0".repeat((-exponent - 1) as usize));
    } else if exponent as usize + 1 >= digits.len() {
        return format!("{sign}{digits}{}.0", "0".repeat(exponent as usize + 1 - digits.len()));
    } else {
        digits.split_at(exponent as usize + 1)
    };
    let fraction = if fraction.is_empty() { "0" } else { fraction };
    if scientific {
        let direction = if exponent < 0 { '-' } else { '+' };
        format!("{sign}{integer}.{fraction}e{direction}{:02}", exponent.unsigned_abs())
    } else {
        format!("{sign}{integer}.{fraction}")
    }
}

fn space(byte: u8) -> bool {
    matches!(byte, b' ' | b'\t'..=b'\r')
}

fn power10(exponent: i32) -> f64 {
    match exponent {
        ..=-324 => 0.0,
        309.. => f64::INFINITY,
        _ => format!("1e{exponent}").parse().expect("decimal power"),
    }
}

pub(crate) fn parse(bytes: &[u8]) -> f64 {
    let Some(first) = bytes.iter().position(|&byte| !space(byte)) else { return 0.0 };
    let bytes = &bytes[first..];
    if bytes.len() > 2 && (bytes.starts_with(b"0x") || bytes.starts_with(b"0X")) {
        return 0.0;
    }
    // As in mruby's non-strict scanner, underscores are filtered at most
    // through the fixed-size decimal buffer. An unfiltered prefix stays borrowed.
    let special = bytes.iter().position(|&byte| matches!(byte, b'_' | b' ' | 0));
    let mut filtered = Vec::new();
    let digits = match special {
        Some(index) if bytes[index] == b'_' => {
            let mut previous = 0;
            let mut point = false;
            for (index, &byte) in bytes.iter().enumerate() {
                if byte == b'_' {
                    if !u8::is_ascii_digit(&previous) || index + 1 == bytes.len() { break; }
                } else {
                    point |= byte == b'.';
                    if filtered.len() == 79 {
                        if point { break; }
                        return f64::INFINITY;
                    }
                    filtered.push(byte);
                }
                previous = byte;
            }
            &filtered
        }
        Some(index) => &bytes[..index],
        None => bytes,
    };
    decimal_prefix(digits)
}

pub(crate) fn parse_strict(bytes: &[u8]) -> Result<Option<f64>, crate::builtins::Failure> {
    if bytes.len() > 79 {
        return Err("Float conversion exceeds the supported native decimal buffer".into());
    }
    let mut filtered = Vec::with_capacity(bytes.len());
    for (index, &byte) in bytes.iter().enumerate() {
        if byte == b'_' {
            if index == 0 || !bytes[index - 1].is_ascii_digit()
                || !bytes.get(index + 1).is_some_and(u8::is_ascii_digit)
            {
                return Ok(None);
            }
        } else {
            filtered.push(byte);
        }
    }
    let (number, consumed) = read_decimal(&filtered);
    Ok((consumed != 0 && consumed == filtered.len()).then_some(number))
}

fn decimal_prefix(bytes: &[u8]) -> f64 {
    read_decimal(bytes).0
}

fn read_decimal(mut bytes: &[u8]) -> (f64, usize) {
    let length = bytes.len();
    let negative = bytes.starts_with(b"-");
    if negative || bytes.starts_with(b"+") { bytes = &bytes[1..]; }
    let whole_end = bytes.iter().take_while(|byte| byte.is_ascii_digit()).count();
    let sign_len = length - bytes.len();
    let mut consumed = sign_len;
    let mut whole = 0u64;
    let mut overflow = false;
    for &byte in &bytes[..whole_end] {
        if whole > (u64::MAX - 9) / 10 {
            overflow = true;
            break;
        }
        whole = whole * 10 + u64::from(byte - b'0');
        consumed += 1;
    }
    bytes = &bytes[whole_end..];
    let mut value = whole as f64;
    let mut fractional_digits = 0;
    if let Some(rest) = bytes.strip_prefix(b".") {
        fractional_digits = rest.iter().take_while(|byte| byte.is_ascii_digit()).count();
        let precision = fractional_digits.min(17);
        if !overflow && precision != 0 {
            let fraction = rest[..precision].iter().fold(0u64, |n, &byte| n * 10 + u64::from(byte - b'0'));
            value += fraction as f64 * power10(-(precision as i32));
        }
        bytes = &rest[fractional_digits..];
        consumed = length - bytes.len();
    }
    if whole_end == 0 && fractional_digits == 0 { return (0.0, 0); }
    if matches!(bytes.first(), Some(b'e' | b'E')) {
        let mut exponent_bytes = &bytes[1..];
        let negative_exponent = exponent_bytes.starts_with(b"-");
        if negative_exponent || exponent_bytes.starts_with(b"+") { exponent_bytes = &exponent_bytes[1..]; }
        if !exponent_bytes.first().is_some_and(u8::is_ascii_digit) { return (value, consumed); }
        let exponent_digits = exponent_bytes.iter().take_while(|byte| byte.is_ascii_digit()).count();
        let exponent = exponent_bytes[..exponent_digits].iter()
            .fold(0i32, |n, &byte| (n * 10 + i32::from(byte - b'0')).min(10_000));
        value *= power10(if negative_exponent { -exponent } else { exponent });
        consumed = length - exponent_bytes.len() + exponent_digits;
    }
    (if negative { -value } else { value }, consumed)
}
