//! Lower the legacy Base64 and fixed-width integer codec entry points.
use crate::{
    arrays::returning,
    binary_literals,
    branch_facts,
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, PureOp, Types},
    machine::{Completion, Machine, Step},
    value::Value,
};

const MAX_COUNT: u32 = 1_048_520;

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, class: &str, name: &str, args: &[Value],
    keywords: &[(Value, Value)], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    match (class, name) {
        ("SingletonClass:Base64", "encode64" | "strict_encode64" | "urlsafe_encode64"
            | "decode64" | "strict_decode64" | "urlsafe_decode64") =>
            base64(m, class, name, args, keywords, implicit, destination),
        ("Array", "pack") if keywords.is_empty() =>
            pack(m, receiver, args, implicit, destination),
        ("String", "unpack" | "unpack1") if expr::types(receiver) == Some(Types::BYTES) =>
            unpack(m, receiver, name, args, keywords, implicit, destination),
        _ => Ok(None),
    }
}

fn base64(
    m: &mut Machine, class: &str, name: &str, args: &[Value],
    keywords: &[(Value, Value)], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let [data] = args else { return Ok(None) };
    if expr::types(data) != Some(Types::BYTES) {
        return Ok(None);
    }
    let op = match (name, keywords) {
        ("encode64", []) => PureOp::Base64Encode { line: 45, mode: 0 },
        ("strict_encode64", []) => PureOp::Base64Encode { line: 0, mode: 0 },
        ("urlsafe_encode64", []) => PureOp::Base64Encode { line: 0, mode: 1 },
        ("urlsafe_encode64", [(Value::Symbol(key), padding)]) if key.as_ref() == "padding" => {
            let test = operation(m, PureOp::Truth, vec![padding.clone()], Types::BOOL);
            let Some(padding) = branch_facts::known(m, &test) else {
                return Ok(Some(Step::Refine { value: test, nil_test: false }));
            };
            PureOp::Base64Encode { line: 0, mode: if padding { 1 } else { 2 } }
        }
        ("decode64", []) => PureOp::Base64Decode { mode: 0 },
        ("strict_decode64", []) => PureOp::Base64Decode { mode: 1 },
        ("urlsafe_decode64", []) => PureOp::Base64Decode { mode: 2 },
        _ => return Ok(None),
    };
    verify(m, class, name, implicit)?;
    verify(m, "String", "__to_str", false)?;
    if matches!(name, "strict_decode64" | "urlsafe_decode64") {
        verify(m, class, "__base64_validate_strict", true)?;
        verify(m, class, "base64_digit", true)?;
    }
    match op {
        PureOp::Base64Decode { mode: 1 | 2 } => checked(
            m, op, vec![data.clone(), Value::int(0)], Types::BYTES,
            Value::error_with_message("ArgumentError", Value::text("invalid base64")), false, destination,
        ),
        PureOp::Base64Decode { .. } => {
            let result = operation(m, op, vec![data.clone(), Value::int(0)], Types::BYTES);
            returning(m, result, destination)
        }
        _ => {
            let result = operation(m, op, vec![data.clone()], Types::BYTES);
            returning(m, result, destination)
        }
    }
}

#[derive(Clone, Copy)]
enum Spec {
    Base64 { line: u32 },
    Integer { width: u8, big: bool, signed: bool, count: Option<u32> },
    Float { width: u8, big: bool, count: Option<u32> },
    Text { kind: u8, count: Option<u32> },
    Unicode(Option<u32>),
    Ber(Option<u32>),
}

fn format(m: &Machine, args: &[Value]) -> Option<Vec<Spec>> {
    let [value] = args else { return None };
    let bytes = m.expressions.borrow().literal_bytes(value)?;
    let mut format = bytes.into_iter().peekable();
    let mut specs = Vec::new();
    while let Some(kind) = format.next() {
        if kind == b'#' {
            format.by_ref().take_while(|&byte| byte != b'\n').for_each(drop);
            continue;
        }
        if kind.is_ascii_whitespace() {
            continue;
        }
        let big = match format.next_if(|byte| matches!(byte, b'<' | b'>')) {
            Some(byte) => byte == b'>',
            None => matches!(kind, b'n' | b'N' | b'g' | b'G'),
        };
        format.next_if(|byte| matches!(byte, b'!' | b'_'));
        let count = if format.next_if_eq(&b'*').is_some() {
            None
        } else if let Some(digit) = format.next_if(u8::is_ascii_digit) {
            let mut count = u32::from(digit - b'0');
            while let Some(digit) = format.next_if(u8::is_ascii_digit) {
                count = count * 10 + u32::from(digit - b'0');
                if count > MAX_COUNT { return None; }
            }
            Some(count)
        } else {
            Some(1)
        };
        if kind == b'm' {
            let line = match count {
                Some(0) => 0,
                Some(count) if count >= 3 => count - count % 3,
                _ => 45,
            };
            specs.push(Spec::Base64 { line });
            continue;
        }
        let extended = match kind {
            b'a' | b'A' | b'Z' | b'b' | b'B' | b'h' | b'H' | b'M' | b'u' => Some(Spec::Text { kind, count }),
            b'f' | b'F' | b'e' | b'g' => Some(Spec::Float { width: 4, big, count }),
            b'd' | b'D' | b'E' | b'G' => Some(Spec::Float { width: 8, big, count }),
            b'U' => Some(Spec::Unicode(count)),
            b'w' => Some(Spec::Ber(count)),
            _ => None,
        };
        if let Some(spec) = extended {
            specs.push(spec);
            continue;
        }
        let width = match kind {
            b'c' | b'C' => 1,
            b's' | b'S' | b'n' | b'v' => 2,
            b'i' | b'I' | b'l' | b'L' | b'N' | b'V' => 4,
            b'q' | b'Q' => 8,
            _ => return None,
        };
        let signed = matches!(kind, b'c' | b's' | b'i' | b'l' | b'q');
        specs.push(Spec::Integer { width, big, signed, count });
    }
    Some(specs)
}

fn pack(
    m: &mut Machine, receiver: &Value, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let Value::Local(id) = receiver else { return Ok(None) };
    if m.state.runtime_arrays.contains_key(id) {
        return Ok(None);
    }
    let Some(specs) = format(m, args) else { return Ok(None) };
    verify_pack(m, "Array", "pack", implicit)?;
    let mut items = m.state.object(receiver)?.data.clone().into_iter();
    let mut pieces = Vec::new();
    let mut reads_shared_string = false;
    let mut known = true;
    let only_base64 = !specs.is_empty() && specs.iter().all(|spec| matches!(spec, Spec::Base64 { .. }));
    for spec in specs {
        match spec {
            Spec::Base64 { line } => {
                if let Some(value) = items.next() {
                    let value = m.materialize(&value)?;
                    if !pack_operand(&value, Types::BYTES)? {
                        return Ok(None);
                    }
                    let mut arena = m.expressions.borrow_mut();
                    reads_shared_string |= arena.mutable_string_content(&value)
                        || arena.shared_string_retags && arena.may_alias_retagged_string(&value);
                    known &= arena.literal_bytes(&value).is_some();
                    pieces.push(arena.apply(PureOp::Base64Encode { line, mode: 0 }, vec![value], Types::BYTES));
                }
            }
            Spec::Integer { width, big, count, .. } => {
                for value in items.by_ref().take(count.map_or(usize::MAX, |n| n as usize)) {
                    let value = m.materialize(&value)?;
                    if !pack_operand(&value, Types::INT)? {
                        return Ok(None);
                    }
                    let mut arena = m.expressions.borrow_mut();
                    let chunk = if let Ok(bits) = value.small() {
                        let bytes = bits.to_le_bytes();
                        let mut bytes = bytes[..width as usize].to_vec();
                        if big { bytes.reverse(); }
                        let literal = arena.fresh_copy(Value::Bytes(bytes.into()));
                        arena.encoded(literal, Encoding::Binary, Types::BYTES)
                    } else if arena.integer_interval(&value, 64).is_some_and(|(low, high)|
                        low >= i128::from(i64::MIN) && high <= i128::from(i64::MAX))
                    {
                        known = false;
                        arena.apply(PureOp::PackInteger { width, big }, vec![value], Types::BYTES)
                    } else {
                        return Ok(None);
                    };
                    pieces.push(chunk);
                }
            }
            Spec::Text { kind, count } => {
                let Some(value) = items.next() else {
                    return Err(binary_literals::error("ArgumentError", "too few arguments"));
                };
                let value = m.materialize(&value)?;
                if !pack_operand(&value, Types::BYTES)? {
                    return Ok(None);
                }
                let Some(bytes) = m.expressions.borrow().literal_bytes(&value) else { return Ok(None) };
                pieces.push(codec_bytes(m, binary_literals::encode_text(kind, count, &bytes)?));
            }
            Spec::Float { width, big, count } => {
                for value in items.by_ref().take(repeat(count)) {
                    let number = match m.resolve(&value) {
                        Value::Float(bits) => f64::from_bits(bits),
                        Value::Integer(number) => num_traits::ToPrimitive::to_f64(&number)
                            .ok_or("pack Float conversion exceeds the represented domain")?,
                        Value::Dynamic { .. } => return Ok(None),
                        _ => return Err(binary_literals::error("TypeError", "can't convert to Float")),
                    };
                    let mut bytes = if width == 4 { (number as f32).to_le_bytes().to_vec() }
                        else { number.to_le_bytes().to_vec() };
                    if big { bytes.reverse(); }
                    pieces.push(codec_bytes(m, bytes));
                }
            }
            Spec::Unicode(count) | Spec::Ber(count) => {
                for value in items.by_ref().take(repeat(count)) {
                    let value = m.resolve(&value);
                    if !pack_operand(&value, Types::INT)? { return Ok(None); }
                    if matches!(spec, Spec::Unicode(_)) && matches!(value, Value::Dynamic { .. }) {
                        match runtime_character(m, value, true, "pack(U): value out of range")? {
                            std::ops::ControlFlow::Break(step) => return Ok(Some(step)),
                            std::ops::ControlFlow::Continue(piece) => pieces.push(piece),
                        }
                        continue;
                    }
                    let number = value.small().map_err(|_| "pack requires a known bounded Integer")?;
                    let bytes = if matches!(spec, Spec::Unicode(_)) {
                        binary_literals::encode_unicode(number)?
                    } else {
                        binary_literals::encode_ber(number)?
                    };
                    pieces.push(codec_bytes(m, bytes));
                }
            }
        }
    }
    let mut arena = m.expressions.borrow_mut();
    let mut pieces = pieces.into_iter();
    let result = match pieces.next() {
        Some(first) => pieces.fold(first, |left, right| {
            arena.apply(PureOp::Concat, vec![left, right], Types::BYTES)
        }),
        None => arena.fresh_copy(Value::text("")),
    };
    let encoding = if known { Encoding::Utf8 } else if only_base64 { Encoding::Ascii } else { Encoding::Binary };
    let result = if arena.encoding(&result) == Some(encoding) {
        result
    } else {
        arena.encoded(result, encoding, Types::BYTES)
    };
    drop(arena);
    if reads_shared_string && !m.pure_array_callback {
        let (saved, action) = crate::predicate_values::snapshot(m, result)?;
        return crate::arrays::returning_with_action(m, saved, destination, Some(action));
    }
    returning(m, result, destination)
}

pub(crate) fn runtime_character(
    m: &Machine, mut cp: Value, unicode: bool, error: &str,
) -> Result<std::ops::ControlFlow<Step, Value>, Failure> {
    use std::ops::ControlFlow::{Break, Continue};
    if let Break(step) = crate::decimal_integer::exact_values(m, std::slice::from_mut(&mut cp))? {
        return Ok(Break(step));
    }
    let limit = if unicode { 0x10ffff } else { 255 };
    let mut arena = m.expressions.borrow_mut();
    let (low, high) = arena.integer_interval(&cp, 64).ok_or("character needs a represented Integer")?;
    if low < i128::from(i64::MIN) || high > i128::from(i64::MAX) {
        return Err("character exceeds the represented Integer range".into());
    }
    if low < 0 || high > i128::from(limit) {
        let min = arena.apply(PureOp::GreaterEqual, vec![cp.clone(), Value::int(0)], Types::BOOL);
        let max = arena.apply(PureOp::LessEqual, vec![cp.clone(), Value::int(limit)], Types::BOOL);
        let test = arena.select(min, max, Value::Bool(false))?;
        drop(arena);
        match branch_facts::known(m, &test) {
            Some(false) => return Err(binary_literals::error("RangeError", error)),
            None => return Ok(Break(Step::Refine { value: test, nil_test: false })),
            Some(true) => {}
        }
        arena = m.expressions.borrow_mut();
    }
    // Match the tag of the literal path. Neither a raw byte nor a
    // surrogate code point establishes that the bytes are valid UTF-8.
    let result = if unicode {
        arena.apply(PureOp::PackUnicode, vec![cp], Types::BYTES)
    } else {
        let byte = arena.apply(PureOp::PackInteger { width: 1, big: false }, vec![cp], Types::BYTES);
        arena.encoded(byte, Encoding::Utf8, Types::BYTES)
    };
    Ok(Continue(result))
}

fn pack_operand(value: &Value, expected: Types) -> Result<bool, Failure> {
    match expr::types(value) {
        Some(types) if types == expected => Ok(true),
        Some(types) if types != Types(0) && !types.contains(expected) =>
            Err(Failure::Ruby(Value::error("TypeError"))),
        _ => Ok(false),
    }
}

fn unpack(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value],
    keywords: &[(Value, Value)], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some(specs) = format(m, args) else { return Ok(None) };
    let offset = match keywords {
        [] => Value::int(0),
        [(Value::Symbol(key), value)] if key.as_ref() == "offset" && expr::types(value) == Some(Types::INT) => value.clone(),
        _ => return Ok(None),
    };
    verify_pack(m, "String", name, implicit)?;
    if name == "unpack1" {
        verify(m, "String", "unpack", true)?;
        verify(m, "Array", "[]", false)?;
    }
    if offset != Value::int(0) {
        let mut arena = m.expressions.borrow_mut();
        let bounds = arena.integer_interval(&offset, 64).ok_or("unpack requires a represented offset")?;
        if bounds.0 < i128::from(i64::MIN) || bounds.1 > i128::from(i64::MAX) {
            return Ok(None);
        }
        let length = match arena.literal_bytes(receiver) {
            Some(bytes) => Value::int(bytes.len() as i64),
            None => arena.apply(PureOp::ByteSize, vec![receiver.clone()], Types::INT),
        };
        let low = arena.apply(PureOp::GreaterEqual, vec![offset.clone(), Value::int(0)], Types::BOOL);
        let high = arena.apply(PureOp::LessEqual, vec![offset.clone(), length], Types::BOOL);
        let test = arena.select(low, high, Value::Bool(false))?;
        drop(arena);
        match branch_facts::known(m, &test) {
            Some(true) => {}
            Some(false) => return Err(Failure::Ruby(Value::error_with_message(
                "ArgumentError", Value::text("offset outside of string"),
            ))),
            None => return Ok(Some(Step::Refine { value: test, nil_test: false })),
        }
    }
    if !specs.iter().any(|spec| matches!(spec, Spec::Base64 { .. })) {
        let literal = m.expressions.borrow().literal_bytes(receiver);
        if let (Some(bytes), Ok(offset)) = (literal, offset.small()) {
            return known_unpack(m, &bytes[offset as usize..], &specs, name == "unpack1", destination);
        }
    }
    if let [Spec::Integer { width, big, signed, count }] = specs.as_slice() {
        let count = count.map_or(-1, |n| n as i32);
        let op = PureOp::UnpackIntegers { width: *width, big: *big, signed: *signed, count };
        let operands = vec![receiver.clone(), offset];
        if *width == 8 {
            return checked(m, op, operands, Types::ARRAY, integer_overflow(), name == "unpack1", destination);
        }
        let result = operation(m, op, operands, Types::ARRAY);
        let result = if name == "unpack1" {
            operation(m, PureOp::ArrayAt, vec![result, Value::int(0)], Types::INT.union(Types::NIL))
        } else {
            result
        };
        return returning(m, result, destination);
    }
    if !specs.iter().all(|spec| matches!(spec, Spec::Base64 { .. })) {
        return Ok(None);
    }
    let (source, action) = if name == "unpack" && !specs.is_empty() {
        let shared = {
            let arena = m.expressions.borrow();
            arena.mutable_string_content(receiver)
                || arena.shared_string_retags && arena.may_alias_retagged_string(receiver)
        };
        if shared && !m.pure_array_callback {
            let copy = m.expressions.borrow_mut().fresh_copy(receiver.clone());
            let (saved, action) = crate::predicate_values::snapshot(m, copy)?;
            (saved, Some(action))
        } else {
            (receiver.clone(), None)
        }
    } else {
        (receiver.clone(), None)
    };
    let mut items = Vec::new();
    let mut offset = offset;
    for index in 0..specs.len() {
        let operands = vec![source.clone(), offset];
        items.push(operation(m, PureOp::Base64Decode { mode: 3 }, operands.clone(), Types::BYTES));
        if name == "unpack1" || index == specs.len() - 1 {
            break;
        }
        offset = operation(m, PureOp::Base64End, operands, Types::INT);
    }
    if name == "unpack1" {
        return returning(m, items.into_iter().next().unwrap_or(Value::Nil), destination);
    }
    let (result, state) = m.state.allocate("Array", "Array", Default::default(), items);
    m.state = state;
    crate::arrays::returning_with_action(m, result, destination, action)
}

fn repeat(count: Option<u32>) -> usize {
    count.map_or(usize::MAX, |n| n as usize)
}

fn codec_bytes(m: &Machine, bytes: Vec<u8>) -> Value {
    let mut arena = m.expressions.borrow_mut();
    let bytes = arena.fresh_copy(Value::Bytes(bytes.into()));
    arena.encoded(bytes, Encoding::Utf8, Types::BYTES)
}

fn known_unpack(
    m: &mut Machine, mut source: &[u8], specs: &[Spec], first: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    const MAX_ITEMS: usize = 8192;
    let mut items = Vec::new();
    for &spec in specs {
        if let Spec::Text { kind, count } = spec {
            if items.len() == MAX_ITEMS { return Err("literal unpack exceeds static array budget".into()); }
            let (bytes, consumed) = binary_literals::decode_text(kind, count, source)?;
            items.push(codec_bytes(m, bytes));
            source = &source[consumed..];
            if first { break; }
        } else {
            let (width, count) = match spec {
                Spec::Integer { width, count, .. } | Spec::Float { width, count, .. } => (width as usize, count),
                Spec::Unicode(count) | Spec::Ber(count) => (1, count),
                _ => return Err("unexpected literal unpack directive".into()),
            };
            for index in 0..repeat(count) {
                if source.is_empty() { break; }
                if items.len() == MAX_ITEMS { return Err("literal unpack exceeds static array budget".into()); }
                let (value, consumed) = match spec {
                    Spec::Unicode(_) => {
                        let (code, consumed) = binary_literals::decode_unicode(source)?;
                        (Value::int(code), consumed)
                    }
                    Spec::Ber(_) => {
                        let (number, consumed) = binary_literals::decode_ber(source)?;
                        (Value::int(number), consumed)
                    }
                    _ if source.len() < width => {
                        let pending = count.map_or(0, |n| n as usize - index);
                        if items.len() + pending > MAX_ITEMS {
                            return Err("literal unpack exceeds static array budget".into());
                        }
                        items.resize(items.len() + pending, Value::Nil);
                        break;
                    }
                    Spec::Integer { big, signed, .. } => {
                        let mut bytes = [0; 8];
                        bytes[..width].copy_from_slice(&source[..width]);
                        if big { bytes[..width].reverse(); }
                        if signed && bytes[width - 1] >= 128 { bytes[width..].fill(255); }
                        let integer = i64::from_le_bytes(bytes);
                        if width == 8 && ((!signed && integer < 0) || !(-(1i64 << 60)..(1i64 << 60)).contains(&integer)) {
                            return Err(Failure::Ruby(integer_overflow()));
                        }
                        (Value::int(integer), width)
                    }
                    Spec::Float { big, .. } => {
                        let mut bytes = [0; 8];
                        bytes[..width].copy_from_slice(&source[..width]);
                        if big { bytes[..width].reverse(); }
                        let number = if width == 4 { f32::from_le_bytes(bytes[..4].try_into().unwrap()) as f64 }
                            else { f64::from_le_bytes(bytes) };
                        (Value::Float(number.to_bits()), width)
                    }
                    _ => return Err("unexpected literal unpack directive".into()),
                };
                items.push(value);
                source = &source[consumed..];
            }
        }
    }
    if first {
        return returning(m, items.into_iter().next().unwrap_or(Value::Nil), destination);
    }
    let (result, state) = m.state.allocate("Array", "Array", Default::default(), items);
    m.state = state;
    returning(m, result, destination)
}

fn verify_pack(m: &mut Machine, owner: &str, name: &str, implicit: bool) -> Result<(), Failure> {
    verify(m, owner, name, implicit)?;
    verify(m, "Object", "__pack_specs", true)?;
    verify(m, "String", "__to_str", false)?;
    if owner == "Array" {
        verify(m, "Object", "__pack_codec", true)?;
        verify(m, "Array", "[]", false)?;
        verify(m, "String", "<<", false)?;
    } else {
        verify(m, "Object", "__unpack_codec", true)?;
        verify(m, "Integer", "__to_int", false)?;
    }
    Ok(())
}

fn operation(m: &Machine, op: PureOp, args: Vec<Value>, types: Types) -> Value {
    m.expressions.borrow_mut().apply(op, args, types)
}

fn checked(
    m: &mut Machine, op: PureOp, args: Vec<Value>, types: Types, error: Value,
    first_integer: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let value = operation(m, op, args, types.union(Types::NIL));
    let (value, action) = match crate::predicate_values::capture(m, &value)? {
        Some((snap, action)) => (snap, Some(action)),
        None => (value, None),
    };
    let nil = operation(m, PureOp::IsNil, vec![value.clone()], Types::BOOL);
    let test = operation(m, PureOp::Not, vec![nil], Types::BOOL);
    let Value::Dynamic { id, .. } = value else { unreachable!("checked codec result") };
    let result = Value::Dynamic { id, types };
    let result = if first_integer {
        operation(m, PureOp::ArrayAt, vec![result, Value::int(0)], Types::INT.union(Types::NIL))
    } else {
        result
    };
    let failure = Completion::Raise(error);
    Ok(Some(match action {
        Some(action) => Step::CheckedHash { action, test, result, failure, destination },
        None => Step::Checked { success_alias: None, test, result, failure, destination },
    }))
}

fn integer_overflow() -> Value {
    Value::error_with_message("RangeError", Value::text("integer out of range"))
}
