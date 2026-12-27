//! String edit planning. Validate the span before publishing any new content.
use crate::{
    builtins::Failure,
    character_strings::integer_argument,
    dynamic::verify,
    expr::{self, Encoding, Expr, PureOp, StringEditSpan, Types},
    machine::{Machine, Step},
    string_replace,
    value::Value,
};

type R<T> = Result<T, Failure>;

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
    destination: usize,
) -> R<Option<Step>> {
    if !matches!(name, "[]=" | "bytesplice" | "setbyte") || expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    verify(m, "String", name, implicit)?;
    if name == "setbyte" {
        return setbyte(m, receiver, args, destination);
    }
    let literal = m.expressions.borrow().literal_content(receiver);
    let bytes = name == "bytesplice";
    let (range, pos, count, value, source) = match args {
        [range, value, source] if bytes && range_fields(m, range).is_some() =>
            (Some(range), range, None, value, std::slice::from_ref(source)),
        [start, count, value, _, _] if bytes =>
            (None, start, Some(count), value, &args[3..]),
        [first, value] if !bytes || range_fields(m, first).is_some() =>
            (range_fields(m, first).map(|_| first), first, None, value, &[][..]),
        [first, count, value] => (None, first, Some(count), value, &[][..]),
        _ => return Err(error("ArgumentError")),
    };
    let Some(replacement) = string_argument(m, value)? else { return Ok(None) };
    verify(m, "String", "__core_string_mutable", true)?;
    verify(m, "String", "__core_string_replace", true)?;
    let span = if let Some(range) = range {
        let size = literal.as_ref().map(|(text, mode)| unit_count(text, *mode, bytes));
        let Some(span) = range_span(m, range, size, bytes)? else { return Ok(None) };
        span
    } else if !bytes && count.is_none() && expr::types(pos) == Some(Types::BYTES) {
        verify(m, "String", "index", false)?;
        StringEditSpan::Match { needle: pos.clone() }
    } else {
        let Some(start) = checked_integer(m, pos)? else { return Ok(None) };
        let count = match count {
            Some(count) => match checked_integer(m, count)? {
                Some(count) => count,
                None => return Ok(None),
            },
            None => Value::int(1),
        };
        StringEditSpan::Index { start, count, bytes }
    };
    let replace_with = if source.is_empty() {
        replacement.clone()
    } else {
        let Some(source) = slice_source(m, &replacement, source)? else { return Ok(None) };
        source
    };
    let Some(replace_with) = present(m, replace_with.clone(), "IndexError")? else {
        return Ok(Some(Step::Refine { value: replace_with, nil_test: true }));
    };
    let edited = splice(m, receiver, literal, &replace_with, span)?;
    finish(m, receiver, edited, (!bytes).then_some(replacement), destination)
}

pub(crate) fn setbyte(
    m: &mut Machine,
    receiver: &Value,
    args: &[Value],
    destination: usize,
) -> R<Option<Step>> {
    let [index, byte] = args else { return Err(error("ArgumentError")) };
    let Some(index) = checked_integer(m, index)? else { return Ok(None) };
    let Some(byte) = checked_integer(m, byte)? else { return Ok(None) };
    verify(m, "String", "__core_string_setbyte", true)?;
    let literal = m.expressions.borrow().literal_content(receiver);
    let result = if let Ok(byte) = byte.small() {
        Value::int(i64::from(byte as u8))
    } else {
        m.expressions.borrow_mut().apply(PureOp::Octet, vec![byte.clone()], Types::INT)
    };
    let edited = if let (Some((mut bytes, mode)), Ok(index), Ok(byte)) = (literal, index.small(), result.small()) {
        let index = normalize(index, bytes.len());
        let byte_at = bytes.get_mut(index).ok_or_else(|| error("IndexError"))?;
        *byte_at = byte as u8;
        literal_result(m, bytes, mode)
    } else {
        m.expressions.borrow_mut().intern(
            Expr::StringSetByte { value: receiver.clone(), index, byte },
            Types::OPTIONAL_BYTES,
        )
    };
    finish(m, receiver, edited, Some(result), destination)
}

fn splice(
    m: &mut Machine,
    receiver: &Value,
    literal: Option<(Vec<u8>, Encoding)>,
    replacement: &Value,
    span: StringEditSpan,
) -> R<Value> {
    if let Some((mut text, mode)) = literal {
        let at = match &span {
            StringEditSpan::Index { start, count, bytes } => {
                match (start.small(), count.small()) {
                    (Ok(start), Ok(count)) => Some(literal_span(&text, mode, *bytes, start, count)?),
                    _ => None,
                }
            }
            StringEditSpan::Match { needle } => {
                let pattern = m.expressions.borrow().literal_bytes(needle);
                if let Some(pattern) = pattern {
                    let begin = if pattern.is_empty() {
                        Some(0)
                    } else {
                        text.windows(pattern.len()).position(|window| window == pattern)
                    }.ok_or_else(|| error("IndexError"))?;
                    Some(begin..begin + pattern.len())
                } else {
                    None
                }
            }
        };
        if let Some(at) = at {
            let bytes = m.expressions.borrow().literal_bytes(replacement);
            if let Some(bytes) = bytes {
                text.splice(at, bytes);
                return Ok(literal_result(m, text, mode));
            }
        }
    }
    Ok(m.expressions.borrow_mut().intern(
        Expr::StringSplice { value: receiver.clone(), replacement: replacement.clone(), span },
        Types::OPTIONAL_BYTES,
    ))
}

fn literal_span(text: &[u8], mode: Encoding, bytes: bool, start: i64, count: i64) -> R<std::ops::Range<usize>> {
    let count = usize::try_from(count).map_err(|_| error("IndexError"))?;
    if bytes || mode != Encoding::Utf8 || text.is_ascii() {
        let start = normalize(start, text.len());
        if start > text.len() {
            return Err(error("IndexError"));
        }
        return Ok(start..start.saturating_add(count).min(text.len()));
    }
    let length = if start < 0 { unit_count(text, mode, false) } else { 0 };
    let index = normalize(start, length);
    let first = byte_offset(text, index).ok_or_else(|| error("IndexError"))?;
    let last = byte_offset(&text[first..], count).map_or(text.len(), |end| first + end);
    Ok(first..last)
}

fn byte_offset(text: &[u8], count: usize) -> Option<usize> {
    let mut offset = 0;
    for _ in 0..count {
        let tail = text.get(offset..).filter(|tail| !tail.is_empty())?;
        offset += crate::string_units::utf8_width(tail);
    }
    Some(offset)
}

fn unit_count(text: &[u8], mode: Encoding, bytes: bool) -> usize {
    if bytes || mode != Encoding::Utf8 || text.is_ascii() {
        return text.len();
    }
    let mut rest = text;
    let mut length = 0;
    while !rest.is_empty() {
        rest = &rest[crate::string_units::utf8_width(rest)..];
        length += 1;
    }
    length
}

fn normalize(index: i64, size: usize) -> usize {
    let index = if index < 0 { i128::from(index) + size as i128 } else { i128::from(index) };
    usize::try_from(index).unwrap_or(usize::MAX)
}

fn range_fields(m: &Machine, value: &Value) -> Option<[Value; 3]> {
    let object = m.state.object(value).ok()?;
    if object.class != "Range" || object.kind != "Range" {
        return None;
    }
    object.data.clone().try_into().ok()
}

fn range_span(m: &mut Machine, range: &Value, size: Option<usize>, bytes: bool) -> R<Option<StringEditSpan>> {
    let Some([first, last, Value::Bool(exclusive)]) = range_fields(m, range) else {
        return Err(error("TypeError"));
    };
    for name in ["begin", "end", "exclude_end?"] {
        verify(m, "Range", name, false)?;
    }
    // An inclusive -1 and an omitted end both run through the last unit.
    // The runtime normalizes negative starts and clamps the count to the
    // remaining bytes or characters. Every Wasm string has a u32 byte size.
    if size.is_none() && (last == Value::Nil || (!exclusive && last == Value::int(-1))) {
        let start = if first == Value::Nil {
            Value::int(0)
        } else if let Some(index) = checked_integer(m, &first)? {
            index
        } else {
            return Ok(None);
        };
        return Ok(Some(StringEditSpan::Index {
            start, count: Value::int(i64::from(u32::MAX)), bytes,
        }));
    }
    let endpoint = |m: &mut Machine, value: &Value| -> R<Option<i128>> {
        let Some(endpoint) = checked_integer(m, value)? else { return Ok(None) };
        let Ok(endpoint) = endpoint.small() else { return Ok(None) };
        Ok(if endpoint < 0 {
            size.map(|size| i128::from(endpoint) + size as i128)
        } else {
            Some(i128::from(endpoint))
        })
    };
    let start = if first == Value::Nil { 0 } else {
        let Some(start) = endpoint(m, &first)? else { return Ok(None) };
        start
    };
    if start < 0 {
        return Err(error(if bytes { "ArgumentError" } else { "IndexError" }));
    }
    let end = if last == Value::Nil { i128::from(i64::MAX) } else {
        let Some(end) = endpoint(m, &last)? else { return Ok(None) };
        end + i128::from(!exclusive)
    };
    let count = end.saturating_sub(start).clamp(0, i128::from(i64::MAX)) as i64;
    Ok(Some(StringEditSpan::Index { start: Value::int(start as i64), count: Value::int(count), bytes }))
}

fn slice_source(m: &mut Machine, source: &Value, args: &[Value]) -> R<Option<Value>> {
    let literal = m.expressions.borrow().literal_content(source);
    let (start, count) = match args {
        [range] => {
            let Some(StringEditSpan::Index { start, count, .. }) =
                range_span(m, range, literal.as_ref().map(|(bytes, _)| bytes.len()), true)?
            else { return Ok(None) };
            (start, count)
        }
        [start, count] => {
            let Some(start) = checked_integer(m, start)? else { return Ok(None) };
            let Some(count) = checked_integer(m, count)? else { return Ok(None) };
            (start, count)
        }
        _ => return Err(error("ArgumentError")),
    };
    if let (Some((bytes, mode)), Ok(start), Ok(count)) = (literal, start.small(), count.small()) {
        let span = literal_span(&bytes, mode, true, start, count)?;
        return Ok(Some(literal_result(m, bytes[span].to_vec(), mode)));
    }
    // This view is an internal operand, so reanalysis of the bounds check
    // must refer to the same expression instead of creating a Ruby object.
    Ok(Some(m.expressions.borrow_mut().intern(
        Expr::Apply { op: PureOp::Slice, args: vec![source.clone(), start, count] },
        Types::OPTIONAL_BYTES,
    )))
}

fn checked_integer(m: &mut Machine, value: &Value) -> R<Option<Value>> {
    if matches!(value, Value::Dynamic { types: Types::BOOL, .. }) {
        for class in ["TrueClass", "FalseClass"] {
            if crate::reflection::presence(&m.world, class, "to_int")?.0 {
                return Ok(None);
            }
            verify(m, class, "__to_int", false)?;
        }
        return Err(error("TypeError"));
    }
    if matches!(value, Value::Symbol(_) | Value::Bool(_)) {
        let class = m.world.owner(value, &m.state)?;
        verify(m, &class, "__to_int", false)?;
        return Err(error("TypeError"));
    }
    if matches!(value, Value::Integer(_)) && value.small().is_err() {
        return Err(error("RangeError"));
    }
    if expr::types(value) == Some(Types::INT) {
        verify(m, "Integer", "__to_int", false)?;
    }
    integer_argument(m, value)
}

fn string_argument(m: &mut Machine, value: &Value) -> R<Option<Value>> {
    if expr::types(value) == Some(Types::BYTES) {
        verify(m, "String", "__to_str", false)?;
        return Ok(Some(value.clone()));
    }
    let class = m.world.owner(value, &m.state)?;
    if matches!(class.as_str(), "Object" | "Integer" | "Symbol" | "Float" | "NilClass" | "FalseClass" | "TrueClass") {
        verify(m, &class, "__to_str", false)?;
        return Err(error("TypeError"));
    }
    Ok(None)
}

fn literal_result(m: &Machine, bytes: Vec<u8>, mode: Encoding) -> Value {
    let mut arena = m.expressions.borrow_mut();
    let value = arena.fresh_copy(Value::Bytes(bytes.into()));
    if mode == Encoding::Utf8 { value } else { arena.encoded(value, mode, Types::BYTES) }
}

fn present(m: &Machine, value: Value, class: &str) -> R<Option<Value>> {
    let value = m.resolve(&value);
    match value.nil_known() {
        Some(true) => Err(error(class)),
        Some(false) => Ok(Some(value)),
        None => Ok(None),
    }
}

fn finish(
    m: &mut Machine,
    receiver: &Value,
    edited: Value,
    result: Option<Value>,
    destination: usize,
) -> R<Option<Step>> {
    let Some(bytes) = present(m, edited.clone(), "IndexError")? else {
        return Ok(Some(Step::Refine { value: edited, nil_test: true }));
    };
    let preserves_encoding = if let Value::Dynamic { id, .. } = &edited {
        let arena = m.expressions.borrow();
        match &arena.nodes[id.0 as usize] {
            Expr::StringSetByte { value, .. } => value == receiver,
            Expr::StringSplice { value, replacement, .. } => value == receiver
                && arena.literal_bytes(replacement).is_some_and(|bytes| bytes.is_empty()),
            _ => false,
        }
    } else {
        false
    };
    let (updated, action) = if preserves_encoding && crate::string_mutability::shared(m, receiver) {
        // The edit takes its tag from this receiver at the edit site, even
        // when a caller can retag the shared String between invocations.
        crate::string_mutability::check_for_content_change(m, receiver)?;
        (receiver.clone(), Some(string_replace::write_shared_contents(m, receiver, &bytes)?))
    } else {
        string_replace::apply(m, receiver, &bytes)?
    };
    string_replace::finish(m, result.unwrap_or(updated), action, destination)
}

fn error(class: &str) -> Failure {
    Failure::Ruby(Value::error(class))
}
