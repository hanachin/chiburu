//! Lower the String methods that expose bytes, characters, and codepoints.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, Expr, PureOp, StringUnitKind, Types},
    machine::{Call, Completion, Machine, Step},
    value::Value,
};

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    use StringUnitKind::*;
    let mode = match name {
        "bytes" | "each_byte" => Byte,
        "chars" | "each_char" | "chr" => Character,
        "codepoints" | "each_codepoint" | "ord" => Codepoint,
        _ => return Ok(None),
    };
    if !args.is_empty() || expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    let literal = m.expressions.borrow().literal_content(receiver);
    if *block != Value::Nil || name.starts_with("each_") {
        if !matches!(block, Value::Block { .. }) || literal.is_none() || matches!(name, "ord" | "chr") {
            return Ok(None);
        }
        // Keep the Ruby iterator's yield, receiver reads, and block completion.
        verify(m, "String", name, implicit)?;
        let entry = format!("String#{name}");
        let rid = m.world.snapshot["core_methods"][&entry].as_u64()
            .ok_or("String iterator needs its canonical Ruby body")?;
        return Ok(Some(Step::Call(Call {
            rid,
            receiver: receiver.clone(),
            args: vec![],
            closure: Value::Nil,
            block: block.clone(),
            entry: Some(entry),
            keywords: vec![],
            destination,
        })));
    }
    verify(m, "String", name, implicit)?;
    if matches!(name, "bytes" | "chars" | "codepoints") {
        verify(m, "Array", "<<", false)?;
        verify(m, "Integer", "<", false)?;
        verify(m, "Integer", "+", false)?;
    }
    let helpers: &[&str] = match name {
        "bytes" => &["each_byte", "__core_string_bytesize", "__core_string_byte"],
        "chars" => &["each_char", "__core_string_length", "__core_string_char_slice"],
        "codepoints" => &["each_codepoint", "__core_string_length", "__core_string_codepoint"],
        "ord" => &["empty?", "raise", "__core_string_codepoint"],
        "chr" => &["empty?", "__core_string_char_slice"],
        _ => unreachable!("String units selector"),
    };
    for helper in helpers {
        verify(m, "String", helper, true)?;
    }
    if let Some((bytes, encoding)) = literal {
        match name {
            "chr" => {
                let unit = characters(&bytes, encoding).next().unwrap_or_default();
                return returning(m, text(m, unit, encoding), destination);
            }
            "ord" => {
                let unit = characters(&bytes, encoding).next()
                    .ok_or_else(|| Failure::Ruby(argument("empty string")))?;
                return returning(m, literal_codepoint(unit, encoding)?, destination);
            }
            "chars" if bytes.len() <= 256 => {
                let result = literal_characters(m, &bytes, encoding);
                return returning(m, result, destination);
            }
            "bytes" | "codepoints" if bytes.len() <= 256 => {
                let items = if mode == Byte {
                    bytes.into_iter().map(|byte| Value::int(i64::from(byte))).collect()
                } else {
                    characters(&bytes, encoding)
                        .map(|unit| literal_codepoint(unit, encoding))
                        .collect::<Result<Vec<_>, _>>()?
                };
                let result = local_array(m, items);
                return returning(m, result, destination);
            }
            _ => {}
        }
    }

    if name == "chr" {
        let value = m.expressions.borrow_mut().fresh(
            Expr::StringCharacter { value: receiver.clone() }, Types::BYTES,
        );
        return returning(m, value, destination);
    }
    if name == "ord" {
        let empty = m.expressions.borrow_mut().apply(PureOp::Empty, vec![receiver.clone()], Types::BOOL);
        match crate::branch_facts::known(m, &empty) {
            Some(true) => return Err(Failure::Ruby(argument("empty string"))),
            Some(false) => {}
            None => return Ok(Some(Step::Refine { value: empty, nil_test: false })),
        }
        return validated(m, Expr::StringOrdinal { value: receiver.clone() }, Types::INT, destination);
    }
    let operation = Expr::StringUnits { value: receiver.clone(), mode };
    if mode == Codepoint {
        validated(m, operation, Types::ARRAY, destination)
    } else {
        let array = m.expressions.borrow_mut().fresh(operation, Types::ARRAY);
        returning(m, array, destination)
    }
}

pub(crate) fn literal_characters(m: &mut Machine, bytes: &[u8], encoding: Encoding) -> Value {
    let items = characters(bytes, encoding).map(|unit| text(m, unit, encoding)).collect();
    local_array(m, items)
}

fn local_array(m: &mut Machine, items: Vec<Value>) -> Value {
    let (result, state) = m.state.allocate("Array", "Array", Default::default(), items);
    m.state = state;
    result
}

fn characters(mut rest: &[u8], encoding: Encoding) -> impl Iterator<Item = &[u8]> {
    std::iter::from_fn(move || {
        if rest.is_empty() {
            return None;
        }
        let width = if encoding == Encoding::Utf8 { utf8_width(rest) } else { 1 };
        let unit = &rest[..width];
        rest = &rest[width..];
        Some(unit)
    })
}

fn validated(
    m: &mut Machine,
    operation: Expr,
    types: Types,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let value = m.expressions.borrow_mut().fresh(operation, types.union(Types::NIL));
    let (value, action) = match crate::predicate_values::capture(m, &value)? {
        Some((saved, action)) => (saved, Some(action)),
        None => (value, None),
    };
    let mut arena = m.expressions.borrow_mut();
    let nil = arena.apply(PureOp::IsNil, vec![value.clone()], Types::BOOL);
    let test = arena.apply(PureOp::Not, vec![nil], Types::BOOL);
    let Value::Dynamic { id, .. } = value else {
        unreachable!("String units expression")
    };
    let result = Value::Dynamic { id, types };
    let failure = Completion::Raise(argument("invalid UTF-8 byte sequence"));
    Ok(Some(match action {
        Some(action) => Step::CheckedHash {
            action,
            test,
            result,
            failure,
            destination,
        },
        None => Step::Checked {
            success_alias: None,
            test,
            result,
            failure,
            destination,
        },
    }))
}

fn argument(message: &str) -> Value {
    Value::error_with_message("ArgumentError", Value::text(message))
}

fn text(m: &Machine, bytes: &[u8], encoding: Encoding) -> Value {
    let mut arena = m.expressions.borrow_mut();
    let value = arena.fresh_copy(Value::Bytes(bytes.to_vec().into()));
    if encoding == Encoding::Utf8 { value } else { arena.encoded(value, encoding, Types::BYTES) }
}

pub(crate) fn decode_strict(bytes: &[u8], encoding: Encoding) -> (i64, i64) {
    let Some(&first) = bytes.first() else { return (-1, 0); };
    match encoding {
        Encoding::Binary => (i64::from(first), 1),
        Encoding::Ascii => (if first.is_ascii() { i64::from(first) } else { -1 }, 1),
        Encoding::Utf8 => {
            let width = utf8_width(bytes);
            std::str::from_utf8(&bytes[..width]).ok().and_then(|text| text.chars().next())
                .map_or((-1, 1), |ch| (i64::from(u32::from(ch)), width as i64))
        }
    }
}

// Invalid units occupy one character per byte. Scrubbing instead consumes
// the maximal prefix of a well-formed sequence.
pub(crate) fn utf8_width(bytes: &[u8]) -> usize {
    let width = match bytes[0] {
        0xc2..=0xdf => 2,
        0xe0..=0xef => 3,
        0xf0..=0xf4 => 4,
        _ => return 1,
    };
    match bytes.get(..width) {
        Some(unit) if std::str::from_utf8(unit).is_ok() => width,
        _ => 1,
    }
}

fn codepoint(unit: &[u8], encoding: Encoding) -> Option<u32> {
    let first = u32::from(unit[0]);
    if encoding != Encoding::Utf8 || first < 128 {
        return Some(first);
    }
    if unit.len() == 1 {
        return None;
    }
    let prefix = first & ((1 << (7 - unit.len())) - 1);
    Some(unit[1..].iter().fold(prefix, |value, byte| (value << 6) | u32::from(byte & 63)))
}

fn literal_codepoint(unit: &[u8], encoding: Encoding) -> Result<Value, Failure> {
    codepoint(unit, encoding)
        .map(|number| Value::int(i64::from(number)))
        .ok_or_else(|| Failure::Ruby(argument("invalid UTF-8 byte sequence")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn utf8_width_rejects_non_scalar_sequences_and_truncated_input() {
        for bad in [&b"\xc0\x80"[..], b"\xe0\x9f\xbf", b"\xed\xa0\x80",
            b"\xf0\x8f\xbf\xbf", b"\xf4\x90\x80\x80", b"\xf5\x80\x80\x80", b"\xe3\x81"] {
            assert_eq!(utf8_width(bad), 1);
            assert_eq!(decode_strict(bad, Encoding::Utf8), (-1, 1));
            assert_eq!(decode_strict(bad, Encoding::Binary), (i64::from(bad[0]), 1));
        }
        for ch in ['\u{80}', '\u{800}', '\u{d7ff}', '\u{e000}', '\u{10000}', '\u{10ffff}'] {
            assert_eq!(utf8_width(ch.to_string().as_bytes()), ch.len_utf8());
        }
    }
}
