//! ASCII needle searches and byte or character offsets in represented Strings.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{Expr, Types},
    machine::Machine,
    value::Value,
};

pub(crate) fn index(
    m: &mut Machine,
    receiver: &Value,
    args: &[Value],
    implicit: bool,
) -> Result<Option<Value>, Failure> {
    let [needle, tail @ ..] = args else { return Ok(None) };
    let offset = match tail {
        [] => Value::int(0),
        [offset] => offset.clone(),
        _ => return Ok(None),
    };
    let (needle, literal) = {
        let arena = m.expressions.borrow();
        let Some(needle) = arena.literal_bytes(needle).filter(|bytes| bytes.is_ascii()) else {
            return Ok(None);
        };
        if !arena.integer_interval(&offset, 64).is_some_and(|(low, high)| {
            low >= i128::from(i64::MIN) && high <= i128::from(i64::MAX)
        }) {
            return Ok(None);
        }
        let literal = arena.literal_bytes(receiver).filter(|bytes| bytes.is_ascii());
        (needle, literal)
    };
    verify(m, "String", "index", implicit)?;
    for selector in [
        "__to_str", "valid_encoding?", "__core_string_length",
        "__core_string_decode", "__core_string_bytesize", "__core_string_byte",
    ] {
        verify(m, "String", selector, selector.starts_with("__"))?;
    }
    for selector in ["__to_int", "<", ">", "<=", "==", "!=", "+"] {
        verify(m, "Integer", selector, false)?;
    }

    let constant = offset.small().ok();
    if let (Some(bytes), Some(start)) = (literal, constant) {
        let length = bytes.len() as i64;
        let start = if start < 0 { start + length } else { start };
        if !(0..=length).contains(&start) {
            return Ok(Some(Value::Nil));
        }
        let index = if needle.is_empty() {
            Some(start)
        } else {
            bytes[start as usize..].windows(needle.len())
                .position(|part| part == needle)
                .map(|index| start + index as i64)
        };
        return Ok(Some(index.map_or(Value::Nil, Value::int)));
    }
    if needle.is_empty() && constant == Some(0) {
        return Ok(Some(Value::int(0)));
    }
    Ok(Some(m.expressions.borrow_mut().intern(
        Expr::StringIndex {
            value: receiver.clone(),
            needle: Value::Bytes(needle.into()),
            start: constant.unwrap_or(0),
            offset: constant.is_none().then(|| offset.into()),
        },
        Types::INT.union(Types::NIL),
    )))
}

// A malformed needle cannot match, even if its bytes occur in the receiver.
// Valid literals, proven-valid request fields and binary strings need no test.
pub(crate) fn checked_search(
    m: &Machine, needle: &Value, result: Value, absent: Value,
) -> Result<Option<Value>, Failure> {
    if crate::branch_facts::valid_content(m, &m.expressions.borrow(), needle) {
        return Ok(Some(result));
    }
    let mut arena = m.expressions.borrow_mut();
    let valid = arena.apply(crate::expr::PureOp::ValidEncoding, vec![needle.clone()], Types::BOOL);
    Ok(Some(arena.select(valid, result, absent)?))
}

pub(crate) fn search(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
) -> Result<Option<Value>, Failure> {
    if !(1..=2).contains(&args.len()) {
        verify(m, "String", name, implicit)?;
        return Err(arity_error(args.len()));
    }
    let needle = &args[0];
    if crate::expr::types(needle) != Some(Types::BYTES) {
        if crate::expr::types(needle) == Some(Types::INT) {
            verify(m, "String", name, implicit)?;
            verify(m, "Integer", "__to_str", false)?;
            return Err(ruby_error("TypeError", "Integer cannot be converted to String"));
        }
        return Ok(None);
    }
    verify(m, "String", name, implicit)?;
    let reverse = name == "rindex";
    let offset = match args.get(1) {
        None => Value::int(if reverse { i64::MAX } else { 0 }),
        Some(offset) => match integer_argument(m, offset)? {
            Some(value) => value,
            None => return Ok(None),
        },
    };
    for helper in ["__to_str", "__core_string_length", "__core_string_bytesize", "__core_string_decode"] {
        verify(m, "String", helper, true)?;
    }
    verify(m, "Integer", "__to_int", false)?;
    verify(m, "String", "valid_encoding?", false)?;
    let result = m.expressions.borrow_mut().intern(
        Expr::StringSearch { value: receiver.clone(), needle: needle.clone(), offset, reverse },
        Types::NIL.union(Types::INT),
    );
    checked_search(m, needle, result, Value::Nil)
}

pub(crate) fn rpartition(
    m: &mut Machine, receiver: &Value, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<crate::machine::Step>, Failure> {
    let [needle] = args else { return Ok(None) };
    let Some(((text, text_mode), (pattern, pattern_mode))) = ({
        let arena = m.expressions.borrow();
        arena.literal_content(receiver).zip(arena.literal_content(needle))
    }) else { return Ok(None) };
    if !text.is_ascii() || !pattern.is_ascii() {
        return Ok(None);
    }
    verify(m, "String", "rpartition", implicit)?;
    for helper in ["__to_str", "rindex", "__core_string_char_slice", "dup"] {
        verify(m, "String", helper, true)?;
    }
    let found = if pattern.is_empty() { Some(text.len()) }
        else { text.windows(pattern.len()).rposition(|window| window == pattern) };
    let items = {
        let mut arena = m.expressions.borrow_mut();
        let mut string = |bytes: &[u8], mode| {
            let value = arena.fresh_copy(Value::Bytes(bytes.to_vec().into()));
            arena.encoded(value, mode, Types::BYTES)
        };
        if let Some(pos) = found {
            vec![string(&text[..pos], text_mode), string(&pattern, pattern_mode),
                string(&text[pos + pattern.len()..], text_mode)]
        } else {
            vec![string(b"", crate::expr::Encoding::Utf8), string(b"", crate::expr::Encoding::Utf8),
                string(&text, text_mode)]
        }
    };
    let value = crate::method_value::array(m, items);
    crate::arrays::returning(m, value, destination)
}

pub(crate) fn normalize_slice(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
) -> Result<Option<Value>, Failure> {
    if !(1..=2).contains(&args.len()) {
        verify(m, "String", name, implicit)?;
        return Err(arity_error(args.len()));
    }
    if let [needle] = args {
        if name != "byteslice" && crate::expr::types(needle) == Some(Types::BYTES) {
            verify(m, "String", name, implicit)?;
            verify(m, "String", "index", false)?;
            verify(m, "String", "dup", false)?;
            verify(m, "String", "valid_encoding?", false)?;
            let result = m.expressions.borrow_mut().fresh(
                Expr::Apply {
                    op: crate::expr::PureOp::StringNeedleSlice,
                    args: vec![receiver.clone(), needle.clone()],
                },
                Types::OPTIONAL_BYTES,
            );
            return checked_search(m, needle, result, Value::Nil);
        }
    }
    if let [range @ Value::Local(_), _] = args {
        if name == "byteslice" && m.state.object(range)?.kind == "Range" {
            verify(m, "String", name, implicit)?;
            return Err(ruby_error("TypeError", "Range cannot be converted to Integer"));
        }
    }
    if !args.iter().any(|value| {
        matches!(value, Value::Float(_) | Value::Nil)
            || crate::expr::types(value) == Some(Types::BYTES)
    }) {
        return Ok(None);
    }
    verify(m, "String", name, implicit)?;
    let mut normalized = Vec::with_capacity(args.len());
    for value in args {
        if let Some(number) = integer_argument(m, value)? {
            normalized.push(number);
        } else {
            return Ok(None);
        }
    }
    crate::dynamic::send(m, receiver, name, &normalized, implicit)
}

pub(crate) fn integer_argument(m: &mut Machine, value: &Value) -> Result<Option<Value>, Failure> {
    match value {
        Value::Float(bits) => {
            verify(m, "Float", "__to_int", false)?;
            let number = f64::from_bits(*bits).trunc();
            let lower = i64::MIN as f64;
            if !(lower..-lower).contains(&number) {
                return Err(ruby_error("RangeError", "float out of Integer range"));
            }
            Ok(Some(Value::int(number as i64)))
        }
        Value::Nil => {
            verify(m, "NilClass", "__to_int", false)?;
            Err(ruby_error("TypeError", "nil cannot be converted to Integer"))
        }
        value if crate::expr::types(value) == Some(Types::BYTES) => {
            verify(m, "String", "__to_int", false)?;
            Err(ruby_error("TypeError", "String cannot be converted to Integer"))
        }
        _ => Ok(m.expressions.borrow().integer_interval(value, 64)
            .filter(|(low, high)| *low >= i128::from(i64::MIN) && *high <= i128::from(i64::MAX))
            .map(|_| value.clone())),
    }
}

fn arity_error(given: usize) -> Failure {
    ruby_error("ArgumentError", &format!("wrong number of arguments (given {given}, expected 1..2)"))
}

fn ruby_error(class: &str, message: &str) -> Failure {
    Failure::Ruby(Value::error_with_message(class, Value::text(message)))
}
