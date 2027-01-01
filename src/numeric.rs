//! Integer observations of Strings and exact or comparison-only decimal parsing.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, Expr, Expressions, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};
use num_bigint::BigInt;
use num_traits::ToPrimitive;

/// Upper bound on the number of bytes in a represented String. Nil contributes
/// zero when a caller subsequently uses to_s or refines to the present branch.
pub(crate) fn byte_width(arena: &Expressions, value: &Value) -> Option<u32> {
    fn width(arena: &Expressions, value: &Value, fuel: &mut u32) -> Option<u32> {
        *fuel = fuel.checked_sub(1)?;
        match value {
            Value::Nil => Some(0),
            Value::Bytes(bytes) => u32::try_from(bytes.len()).ok(),
            Value::Dynamic { id, .. } => match arena.nodes.get(id.0 as usize)? {
                Expr::Field(_) | Expr::TextInput | Expr::Body => Some(1_048_576),
                Expr::StringCharacter { .. } => Some(4),
                Expr::StringRange { start, end, inclusive, bytes, .. } if !arena.mutable_string_content(value) => {
                    let (first, last) = (start.small().ok()?, end.small().ok()?);
                    if first < 0 || last < 0 { return None; }
                    let count = (last - first).checked_add(i64::from(*inclusive))?.max(0);
                    u32::try_from(count).ok()?.checked_mul(if *bytes { 1 } else { 4 })
                }
                Expr::HostSlot { kind: crate::host::Scalar::Bytes { .. }, .. }
                | Expr::WireField { kind: crate::host::Scalar::Bytes { .. }, .. } => Some(1_048_576),
                Expr::ClassName { display, .. } => u32::try_from(display.len()).ok(),
                Expr::KnownBytes { bytes, .. } => u32::try_from(bytes.len()).ok(),
                Expr::ResponseField { literal: Some(bytes), .. } => u32::try_from(bytes.len()).ok(),
                Expr::Copy { value }
                | Expr::Encoded { value, .. }
                | Expr::Snapshot { value, .. }
                | Expr::IvarDecimalSnapshot { source: value }
                | Expr::MatchCapture { subject: value, .. } => width(arena, value, fuel),
                Expr::Substitute { value, pattern, replacement, global, .. } => {
                    let source = width(arena, value, fuel)?;
                    let Value::Bytes(pattern) = pattern else { return None };
                    let pattern = u32::try_from(pattern.len()).ok()?;
                    if pattern == 0 {
                        return None;
                    }
                    substitution_width(source, pattern, width(arena, replacement, fuel)?, *global)
                }
                Expr::Select { yes, no, .. } => Some(width(arena, yes, fuel)?.max(width(arena, no, fuel)?)),
                Expr::Apply { op, args } => match (op, args.as_slice()) {
                    (PureOp::Concat, [left, right]) => width(arena, left, fuel)?
                        .checked_add(width(arena, right, fuel)?),
                    (PureOp::Slice | PureOp::CharSlice, [source, _, count]) => {
                        let count = match count {
                            Value::Integer(count) => count.to_i128(),
                            Value::Dynamic { id, .. } => match arena.nodes.get(id.0 as usize)? {
                                Expr::Apply { op: PureOp::BoundedInteger { high, .. }, .. }
                                | Expr::RegionValue { integer_bounds: Some((_, high)), .. } => Some(i128::from(*high)),
                                _ => None,
                            },
                            _ => None,
                        };
                        let unit = if *op == PureOp::Slice
                            || matches!(arena.encoding(source), Some(Encoding::Binary | Encoding::Ascii))
                        {
                            1
                        } else {
                            4
                        };
                        let cap = count.and_then(|count| u32::try_from(count.max(0)).ok())
                            .and_then(|count| count.checked_mul(unit));
                        match (cap, width(arena, source, fuel)) {
                            (Some(cap), Some(source)) => Some(cap.min(source)),
                            (cap, source) => cap.or(source),
                        }
                    }
                    (PureOp::ByteSliceOne, [_, _]) => Some(1),
                    (PureOp::CharSlice, [source, _]) => {
                        Some(width(arena, source, fuel).unwrap_or(4).min(4))
                    }
                    (PureOp::StringRepeat, [source, count]) => {
                        let count = u32::try_from(count.small().ok()?.max(0)).ok()?;
                        width(arena, source, fuel)?.checked_mul(count)
                    }
                    (PureOp::Strip | PureOp::LStrip | PureOp::RStrip | PureOp::Reverse
                        | PureOp::StringReverse, [source]) => {
                        width(arena, source, fuel)
                    }
                    (PureOp::StringDeleteEdge { .. }, [source, _]) => width(arena, source, fuel),
                    (PureOp::Pad { width: target, .. }, [source]) => {
                        width(arena, source, fuel)?.checked_add(u32::from(*target))
                    }
                    (PureOp::ToString, [Value::Nil]) => Some(0),
                    (PureOp::ToString, [Value::Bool(_)]) => Some(5),
                    (PureOp::ToString, [Value::Integer(number)]) => u32::try_from(number.to_string().len()).ok(),
                    (PureOp::ToString, [source])
                        if expr::types(source).is_some_and(|types| types.subset(Types::OPTIONAL_BYTES)) =>
                    {
                        width(arena, source, fuel)
                    }
                    _ => None,
                },
                _ => None,
            },
            _ => None,
        }
    }
    width(arena, value, &mut 64)
}

pub(crate) fn substitution_width(source: u32, pattern: u32, replacement: u32, global: bool) -> Option<u32> {
    let count = if global { source.checked_div(pattern)? } else { 1 };
    source.checked_add(count.checked_mul(replacement.saturating_sub(pattern))?)
}

fn parse_integer(bytes: &[u8], radix: Option<u32>) -> BigInt {
    let start = bytes
        .iter()
        .position(|b| !matches!(b, b' ' | b'\t'..=b'\r'))
        .unwrap_or(bytes.len());
    let (negative, bytes) = match &bytes[start..] {
        [b'-', rest @ ..] => (true, rest),
        [b'+', rest @ ..] => (false, rest),
        rest => (false, rest),
    };
    let prefix = match bytes {
        [b'0', b'b' | b'B', ..] => Some(2),
        [b'0', b'o' | b'O', ..] => Some(8),
        [b'0', b'd' | b'D', ..] => Some(10),
        [b'0', b'x' | b'X', ..] => Some(16),
        _ => None,
    };
    let base = match radix {
        Some(0) => prefix.unwrap_or(if bytes.first() == Some(&b'0') { 8 } else { 10 }),
        Some(base) => base,
        None => 10,
    };
    let bytes = if radix.is_some() && prefix == Some(base) { &bytes[2..] } else { bytes };
    let mut digits = Vec::new();
    let is_digit = |byte: u8| char::from(byte).is_digit(base);
    for (i, byte) in bytes.iter().copied().enumerate() {
        if is_digit(byte) {
            digits.push(byte);
        } else if byte != b'_'
            || digits.is_empty()
            || !bytes.get(i + 1).is_some_and(|next| is_digit(*next))
        {
            break;
        }
    }
    let value = BigInt::parse_bytes(&digits, base).unwrap_or_default();
    if negative {
        -value
    } else {
        value
    }
}

/// A deferred decimal must retain the bytes observed at the send. This is
/// observable when a collection or native call exposes a shared String.
pub(crate) fn snapshot_decimal(
    m: &mut Machine,
    source: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if expr::types(source) != Some(Types::BYTES) {
        return Ok(None);
    }
    {
        let arena = m.expressions.borrow();
        if !arena.shared_string(source, 64)
            && !crate::heap_strings::tracked(&arena, source)
            && !m.state.escaped_bytes.contains(source)
        {
            return Ok(None);
        }
    }
    verify(m, "String", "to_i", implicit)?;
    let (result, action) = {
        let mut arena = m.expressions.borrow_mut();
        let copy = arena.fresh_copy(source.clone());
        let event = arena.nodes.len() as u32;
        let value = arena.fresh(Expr::Snapshot { event, value: copy.clone(), frozen: false, ascii: false }, Types::BYTES);
        let result = arena.apply(PureOp::IntegerParse, vec![value], Types::INT);
        (result, crate::runtime_hashes::Action::Snapshot { event, value: copy })
    };
    m.reload()?;
    let frame = m.stack.last_mut().ok_or("decimal snapshot continuation")?;
    frame.registers[destination] = result;
    frame.pc += 1;
    Ok(Some(Step::IteratorHash(action)))
}

pub(crate) fn send(
    machine: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
) -> Result<Option<Value>, Failure> {
    if name == "to_i" && args.is_empty() {
        let class = match expr::types(receiver) {
            Some(Types::NIL) => "NilClass",
            Some(Types::BYTES) => "String",
            _ => return Ok(None),
        };
        verify(machine, class, name, implicit)?;
        if class == "NilClass" {
            return Ok(Some(Value::int(0)));
        }
        let mut arena = machine.expressions.borrow_mut();
        return Ok(Some(match arena.literal_bytes(receiver) {
            Some(bytes) => Value::Integer(parse_integer(&bytes, None)),
            None => arena.apply(PureOp::IntegerParse, vec![receiver.clone()], Types::INT),
        }));
    }
    if name == "to_i" && expr::types(receiver) == Some(Types::BYTES) {
        if let [base @ Value::Integer(_)] = args {
            verify(machine, "String", name, implicit)?;
            verify(machine, "Integer", "__to_int", false)?;
            let base = base.small().ok().filter(|n| *n == 0 || (2..=36).contains(n))
                .ok_or_else(|| Failure::Ruby(Value::error_with_message(
                    "ArgumentError", Value::text("invalid radix"),
                )))?;
            let bytes = machine.expressions.borrow().literal_bytes(receiver);
            return Ok(bytes.map(|bytes| Value::Integer(parse_integer(&bytes, Some(base as u32)))));
        }
    }
    let [right] = args else { return Ok(None) };
    let (relation, reversed) = match name {
        "==" | "===" => (PureOp::Equal, PureOp::Equal),
        "<" => (PureOp::Less, PureOp::Greater),
        "<=" => (PureOp::LessEqual, PureOp::GreaterEqual),
        ">" => (PureOp::Greater, PureOp::Less),
        ">=" => (PureOp::GreaterEqual, PureOp::LessEqual),
        _ => return Ok(None),
    };
    let (parsed, limit, relation) = match (receiver, right) {
        (Value::Dynamic { .. }, Value::Integer(_)) => (receiver, right, relation),
        (Value::Integer(_), Value::Dynamic { .. }) => (right, receiver, reversed),
        _ => return Ok(None),
    };
    let Some(types) = expr::types(parsed) else {
        return Ok(None);
    };
    if types != Types::INT
        && !(types == Types::INT.union(Types::NIL)
            && relation == PureOp::Equal && matches!(receiver, Value::Integer(_)))
    {
        return Ok(None);
    }
    let Ok(limit) = limit.small() else { return Ok(None) };
    const BOUND: i64 = 1 << 62;
    if !(-BOUND < limit && limit < BOUND) {
        return Ok(None);
    }
    let result = compare_decimal(&mut machine.expressions.borrow_mut(), parsed, limit, relation, 64);
    let Some(result) = result else { return Ok(None) };
    verify(machine, "Integer", name, implicit)?;
    if name == "===" {
        verify(machine, "Integer", "==", false)?;
    }
    Ok(Some(result))
}

fn compare_decimal(
    arena: &mut expr::Expressions,
    parsed: &Value,
    limit: i64,
    relation: PureOp,
    depth: usize,
) -> Option<Value> {
    if depth == 0 {
        return None;
    }
    if let Some(value) = crate::decimal_integer::source(arena, parsed).cloned() {
        return Some(arena.intern(Expr::DecimalCompare { value, limit, relation }, Types::BOOL));
    }
    let Value::Dynamic { id, .. } = parsed else { return None };
    let Expr::Select { test, yes, no } = arena.nodes.get(id.0 as usize)?.clone() else {
        return None;
    };
    let compare_yes = compare_decimal(arena, &yes, limit, relation, depth - 1);
    let compare_no = compare_decimal(arena, &no, limit, relation, depth - 1);
    if compare_yes.is_none() && compare_no.is_none() {
        return None;
    }
    let mut ordinary = |value: Value| {
        arena.apply(relation, vec![value, Value::int(limit)], Types::BOOL)
    };
    let yes = compare_yes.unwrap_or_else(|| ordinary(yes));
    let no = compare_no.unwrap_or_else(|| ordinary(no));
    arena.select(test.as_ref().clone(), yes, no).ok()
}
