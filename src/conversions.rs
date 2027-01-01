//! Lower Kernel's native conversion entry points with the known Ruby layouts.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    expr::{self, Types},
    machine::{Machine, Step},
    value::Value,
};
use num_bigint::BigInt;
use num_traits::{FromPrimitive, ToPrimitive};

type R<T> = Result<T, Failure>;

fn error(class: &str, message: &str) -> Failure {
    Failure::Ruby(Value::error_with_message(class, Value::text(message)))
}

pub(crate) fn kernel_conversion(selector: &str) -> bool {
    matches!(selector, "Array" | "Hash" | "String" | "Integer" | "Float")
}

pub(crate) fn send(
    m: &mut Machine, owner: &str, selector: &str, args: &[Value],
    kw: &[(Value, Value)], implicit: bool, destination: usize,
) -> R<Option<Step>> {
    if !kernel_conversion(selector)
        || !m.world.ancestor_chain(owner)?.iter().any(|owner| owner == "Kernel")
    {
        return Ok(None);
    }
    let key = format!("{}#{selector}", if matches!(selector, "Float" | "Integer") { "Object" } else { "Kernel" });
    if m.world.snapshot["core_methods"][&key].is_null() {
        return Ok(None);
    }
    verify(m, owner, selector, implicit)?;
    let max_arity = if selector == "Integer" { 2 } else { 1 };
    let count = args.len() + usize::from(!kw.is_empty());
    if count == 0 || count > max_arity {
        let expected = if max_arity == 2 { "1..2" } else { "1" };
        return Err(crate::exceptions::wrong_arguments(count, expected));
    }
    let mut argv = args.to_vec();
    if !kw.is_empty() {
        argv.push(crate::hash_constructor::build(m, "Hash", kw.to_vec(), kw.len())?);
    }
    let value = m.materialize(&argv[0])?;
    let result = match selector {
        "Array" => to_array(m, value)?,
        "Hash" => to_hash(m, value)?,
        "String" => to_string(m, value)?,
        "Integer" => {
            let radix = integer_radix(m, argv.get(1))?;
            if expr::types(&value) == Some(Types::BYTES) && m.expressions.borrow().literal_bytes(&value).is_none() {
                if matches!(radix, 0 | 10) && decimal_spelling(m, &value) {
                    // A prefix of a known int61 spelling cannot increase its magnitude.
                    m.expressions.borrow_mut().apply(expr::PureOp::ExactDecimal, vec![value], Types::INT)
                } else {
                    if radix == 1 || radix > 36 {
                        return Err(error("ArgumentError", &format!("illegal radix {radix}")));
                    }
                    // Negative bases still auto-detect a leading zero. All other
                    // inputs with a default radix beyond 36 are invalid.
                    return parse_integer(m, value, radix.max(-37) as i8, true, destination);
                }
            } else {
                to_integer(m, value, radix)?
            }
        }
        "Float" => to_float(m, value)?,
        _ => unreachable!("checked conversion selector"),
    };
    returning(m, result, destination)
}

fn array(m: &mut Machine, items: Vec<Value>) -> Value {
    let (value, state) = m.state.allocate("Array", "Array", Default::default(), items);
    m.state = state;
    value
}

fn to_array(m: &mut Machine, value: Value) -> R<Value> {
    if expr::types(&value) == Some(Types::ARRAY)
        || m.state.object(&value).is_ok_and(|o| o.kind == "Array")
    {
        return Ok(value);
    }
    if let Some(converted) = crate::hash_keys::source_callback(m, &value, "to_a", vec![])? {
        return if expr::types(&converted) == Some(Types::ARRAY)
            || m.state.object(&converted).is_ok_and(|o| o.kind == "Array")
        {
            Ok(converted)
        } else if represented(m, &converted)? {
            Ok(array(m, vec![value]))
        } else {
            Err("Array conversion needs a known to_a result type".into())
        };
    }
    let owner = m.world.owner(&value, &m.state)?;
    if value == Value::Nil {
        verify(m, &owner, "to_a", false)?;
        return Ok(array(m, vec![]));
    }
    if crate::collection_equality::known_kind(m, &value)? == Some("Hash") {
        verify(m, &owner, "to_a", false)?;
        let pairs = m.state.object(&value)?.pairs.clone();
        let items = pairs.into_iter().map(|(key, value)| array(m, vec![key, value])).collect();
        return Ok(array(m, items));
    }
    if let Some(items) = crate::ranges::splat(m, &value)? {
        return Ok(array(m, items));
    }
    if crate::reflection::presence(&m.world, &owner, "to_a")?.0 {
        return Err("Array conversion needs a represented to_a body".into());
    }
    if crate::reflection::response_hook(&mut m.world, &owner)?.is_some() || !represented(m, &value)? {
        return Err("Array conversion needs known method lookup".into());
    }
    Ok(array(m, vec![value]))
}

fn to_hash(m: &mut Machine, value: Value) -> R<Value> {
    if m.state.object(&value).is_ok_and(|o| o.kind == "Hash") || expr::types(&value) == Some(Types::HASH) {
        return Ok(value);
    }
    if value == Value::Nil || crate::collection_equality::known_kind(m, &value)? == Some("Array")
        && m.state.object(&value)?.data.is_empty()
    {
        return crate::hash_constructor::build(m, "Hash", vec![], 0);
    }
    if expr::types(&value) == Some(Types::ARRAY)
        || matches!(&value, Value::Local(id) if m.state.runtime_arrays.contains_key(id))
    {
        return Err("Hash conversion needs the Array length".into());
    }
    Err(type_error(m, &value, "Hash")?)
}

fn to_string(m: &mut Machine, value: Value) -> R<Value> {
    if expr::types(&value) == Some(Types::BYTES) || crate::class_copy::string_contents(m, &value).is_some() {
        return Ok(value);
    }
    if let Some(converted) = crate::hash_keys::source_callback(m, &value, "to_s", vec![])? {
        return if expr::types(&converted) == Some(Types::BYTES) {
            Ok(converted)
        } else {
            Err("String conversion needs the object's native fallback display".into())
        };
    }
    if m.world.is_main(&value) {
        let owner = m.world.owner(&value, &m.state)?;
        verify(m, &owner, "to_s", false)?;
        return Ok(m.expressions.borrow_mut().fresh_copy(Value::text("main")));
    }
    if crate::collection_equality::known_kind(m, &value)?.is_some() {
        return crate::collection_text::known_inspection(m, &value);
    }
    if let Value::Float(bits) = value {
        verify(m, "Float", "to_s", false)?;
        let text = crate::float_text::format(f64::from_bits(bits));
        return Ok(m.expressions.borrow_mut().fresh_copy(Value::text(&text)));
    }
    if let Value::Symbol(ref symbol) = value {
        verify(m, "Symbol", "to_s", false)?;
        return Ok(m.expressions.borrow_mut().fresh_copy(Value::text(symbol)));
    }
    if m.state.object(&value).is_ok_and(|o| o.kind == "Instance")
        || matches!(&value, Value::Saved(id) if m.world.objects[id]["kind"] == "Instance")
    {
        return Err("String conversion needs the object's native address display".into());
    }
    crate::dynamic::send(m, &value, "to_s", &[], false)?
        .filter(|value| expr::types(value) == Some(Types::BYTES))
        .ok_or_else(|| "String conversion needs a represented to_s body".into())
}

// Integer() is stricter than String#to_i. A decimal spelling from
// Integer#to_s cannot contain a radix prefix, leading zeroes or junk.
// A prefix retaining at least the sign and one digit keeps this property.
pub(crate) fn decimal_spelling(m: &Machine, value: &Value) -> bool {
    use crate::expr::{Expr, Expressions, PureOp};
    fn proven(arena: &Expressions, value: &Value, budget: &mut usize) -> bool {
        if *budget == 0 || arena.mutable_string_content(value) {
            return false;
        }
        *budget -= 1;
        let Value::Dynamic { id, .. } = value else {
            let Value::Bytes(bytes) = value else { return false };
            let Some(n) = std::str::from_utf8(bytes).ok().and_then(|s| s.parse::<i64>().ok()) else {
                return false;
            };
            return (-(1i64 << 60)..(1i64 << 60)).contains(&n) && n.to_string().as_bytes() == bytes.as_slice();
        };
        match &arena.nodes[id.0 as usize] {
            Expr::Apply { op: PureOp::ToString, args } => {
                matches!(args.as_slice(), [arg] if expr::types(arg) == Some(Types::INT))
            }
            Expr::Copy { value } | Expr::Encoded { value, .. } | Expr::Snapshot { value, .. } => {
                proven(arena, value, budget)
            }
            Expr::Select { yes, no, .. } => proven(arena, yes, budget) && proven(arena, no, budget),
            Expr::StringRange { value, start, end, inclusive, .. } => {
                *start == Value::int(0)
                    && end.small().is_ok_and(|n| n >= if *inclusive { 1 } else { 2 })
                    && proven(arena, value, budget)
            }
            _ => false,
        }
    }
    proven(&m.expressions.borrow(), value, &mut 64)
}

// Evaluate once, before any later mutation of the source. Keep the two
// failure tags internal to the send and use the ordinary Ruby unwind path.
pub(crate) fn parse_integer(m: &mut Machine, source: Value, radix: i8, strict: bool, destination: usize) -> R<Option<Step>> {
    use crate::expr::PureOp;
    let raw = m.expressions.borrow_mut().fresh(expr::Expr::Apply {
        op: PureOp::ParseInteger { radix, strict }, args: vec![source],
    }, Types::INT.union(Types::BOOL).union(Types::NIL));
    // A pure iterator evaluates the guard and value against the same
    // element. Its expression body cannot contain an ordered snapshot.
    let (saved, action) = if m.pure_array_callback {
        (raw, None)
    } else {
        let (saved, action) = crate::predicate_values::snapshot(m, raw)?;
        (saved, Some(action))
    };
    let mut arena = m.expressions.borrow_mut();
    let invalid = arena.apply(PureOp::IsNil, vec![saved.clone()], Types::BOOL);
    let (saved, error) = if strict {
        let status = arena.select(invalid, Value::int(1), Value::int(2))?;
        (saved, crate::exception_union::Alternatives::errors(status, vec![
            Value::error_with_message("ArgumentError", Value::text("invalid string for number")),
            crate::integer_limits::range_error(),
        ]))
    } else {
        // String#to_i returns zero for an empty numeric prefix.
        (arena.select(invalid, Value::int(0), saved)?, crate::integer_limits::range_error())
    };
    let Value::Dynamic { id, .. } = saved else { unreachable!() };
    let test = arena.apply(PureOp::Truth, vec![saved.clone()], Types::BOOL);
    let result = arena.apply(PureOp::BoundedInteger {
        low: crate::integer_limits::MINIMUM as i64, high: crate::integer_limits::MAXIMUM as i64,
    }, vec![Value::Dynamic { id, types: Types::INT }], Types::INT);
    let failure = crate::machine::Completion::Raise(error);
    Ok(Some(match action {
        Some(action) => Step::CheckedHash { action, test, result, failure, destination },
        None => Step::Checked { test, result, failure, destination, success_alias: None },
    }))
}

fn integer_radix(m: &Machine, base: Option<&Value>) -> R<i64> {
    Ok(match base {
        None => 0,
        Some(Value::Integer(base)) => base.to_i64().ok_or("Integer radix out of range")?,
        Some(Value::Float(bits)) => {
            let number = f64::from_bits(*bits);
            BigInt::from_f64(number.trunc()).and_then(|value| value.to_i64())
                .ok_or("Integer radix Float out of range")?
        }
        Some(base) if represented(m, base)? => return Err(type_error(m, base, "Integer")?),
        Some(_) => return Err("Integer conversion needs a known radix".into()),
    })
}

fn to_integer(m: &mut Machine, value: Value, radix: i64) -> R<Value> {
    if expr::types(&value) == Some(Types::BYTES) {
        let bytes = known_bytes(m, &value)?;
        return integer(&bytes, radix)?.map(|number| Value::Integer(number.into()))
            .ok_or_else(|| invalid_number(m, &value, "number"));
    }
    if radix != 0 {
        if matches!(value, Value::Nil | Value::Integer(_) | Value::Float(_))
            || expr::types(&value) == Some(Types::INT)
        {
            return Err(error("ArgumentError", "base specified for non string value"));
        }
        return Err("Integer conversion with a radix needs a represented native String conversion".into());
    }
    if expr::types(&value) == Some(Types::INT) {
        return Ok(value);
    }
    if let Value::Float(bits) = value {
        let number = f64::from_bits(bits);
        if let Some(integer) = BigInt::from_f64(number.trunc()) {
            return Ok(Value::Integer(integer.into()));
        }
        let text = if number.is_nan() { "NaN" } else if number.is_sign_negative() { "-Infinity" } else { "Infinity" };
        return Err(error("RangeError", &format!("float {text} out of range")));
    }
    if value == Value::Nil { return Err(error("TypeError", "can't convert nil into Integer")); }
    Err(type_error(m, &value, "Integer")?)
}

fn to_float(m: &mut Machine, value: Value) -> R<Value> {
    if matches!(value, Value::Float(_)) { return Ok(value); }
    if let Value::Integer(ref number) = value {
        let float = number.to_f64().ok_or("Float conversion needs a represented Integer")?;
        return Ok(Value::Float(float.to_bits()));
    }
    if expr::types(&value) == Some(Types::BYTES) {
        let bytes = known_bytes(m, &value)?;
        let start = bytes.iter().position(|byte| !space(byte)).unwrap_or(bytes.len());
        let digits = &bytes[start..];
        if digits.len() > 2 && matches!(digits.get(..2), Some(b"0x" | b"0X")) {
            return integer(digits, 0)?.and_then(|integer| integer.to_f64())
                .map(|number| Value::Float(number.to_bits()))
                .ok_or_else(|| invalid_number(m, &Value::Bytes(digits.to_vec().into()), "number"));
        }
        if digits.iter().take_while(|byte| **byte != b'_').any(|byte| *byte == 0) {
            return Err(error("ArgumentError", "string for Float contains null byte"));
        }
        return crate::float_text::parse_strict(trim(digits))?
            .map(|number| Value::Float(number.to_bits()))
            .ok_or_else(|| {
                if let Some(end) = bytes.iter().position(|byte| *byte == 0) {
                    invalid_number(m, &Value::Bytes(bytes[..end].to_vec().into()), "float")
                } else {
                    invalid_number(m, &value, "float")
                }
            });
    }
    if expr::types(&value) == Some(Types::INT) {
        return Err("Float conversion needs a represented binary64 result".into());
    }
    if value == Value::Nil { return Err(error("TypeError", "can't convert nil into Float")); }
    Err(type_error(m, &value, "Float")?)
}

fn known_bytes(m: &Machine, value: &Value) -> R<Vec<u8>> {
    m.expressions.borrow().literal_content(value).map(|(bytes, _)| bytes)
        .ok_or_else(|| "numeric conversion needs source-known String contents".into())
}

fn invalid_number(m: &mut Machine, value: &Value, target: &str) -> Failure {
    let rendered = match crate::collection_text::known_inspection(m, value) {
        Ok(rendered) => rendered,
        Err(error) => return error,
    };
    let mut arena = m.expressions.borrow_mut();
    let prefix = Value::text(&format!("invalid string for {target}("));
    let body = arena.apply(expr::PureOp::Concat, vec![prefix, rendered], Types::BYTES);
    let message = arena.apply(expr::PureOp::Concat, vec![body, Value::text(")")], Types::BYTES);
    Failure::Ruby(Value::error_with_message("ArgumentError", message))
}

pub(crate) fn type_error(m: &Machine, value: &Value, target: &str) -> R<Failure> {
    if !represented(m, value)? {
        return Err("conversion needs a known source type".into());
    }
    let description = match value {
        Value::Nil => "nil".into(),
        Value::Bool(value) => value.to_string(),
        _ => {
            let owner = m.world.owner(value, &m.state)?;
            let class = m.world.classes.get(&owner).ok_or("conversion source class missing")?;
            if class["anonymous"] == true || class["request_named"] == true || owner.starts_with("SingletonClass:") {
                return Err("conversion diagnostic needs a named source class".into());
            }
            class["display_name"].as_str().unwrap_or(&owner).to_owned()
        }
    };
    Ok(error("TypeError", &format!("{description} cannot be converted to {target}")))
}

fn represented(m: &Machine, value: &Value) -> R<bool> {
    Ok(match value {
        Value::Class(_) | Value::Local(_) | Value::Saved(_) | Value::Nil | Value::Bool(_)
        | Value::Float(_) | Value::Integer(_) | Value::Symbol(_) | Value::Block { .. } => true,
        _ => expr::types(value).is_some_and(|types| types.0.count_ones() == 1 && matches!(
            types, Types::BYTES | Types::ARRAY | Types::HASH | Types::INT
        )) && m.world.owner(value, &m.state).is_ok(),
    })
}

fn space(byte: &u8) -> bool {
    matches!(byte, b' ' | b'\t'..=b'\r')
}

fn trim(bytes: &[u8]) -> &[u8] {
    let begin = bytes.iter().position(|b| !space(b)).unwrap_or(bytes.len());
    let end = bytes.iter().rposition(|b| !space(b)).map_or(begin, |end| end + 1);
    &bytes[begin..end]
}

fn integer(bytes: &[u8], mut radix: i64) -> R<Option<BigInt>> {
    let text = trim(bytes);
    let (negative, text) = if let Some(text) = text.strip_prefix(b"-") {
        (true, text)
    } else {
        (false, text.strip_prefix(b"+").unwrap_or(text))
    };
    let prefix = match text.get(0..2) {
        Some(b"0x" | b"0X") => Some(16),
        Some(b"0b" | b"0B") => Some(2),
        Some(b"0o" | b"0O") => Some(8),
        Some(b"0d" | b"0D") => Some(10),
        _ => None,
    };
    if radix <= 0 {
        radix = if text.starts_with(b"0") { prefix.unwrap_or(8) }
            else if radix < -1 { radix.checked_neg().ok_or("Integer radix out of range")? }
            else { 10 };
    }
    if !(2..=36).contains(&radix) {
        return Err(error("ArgumentError", &format!("illegal radix {radix}")));
    }
    let text = if prefix == Some(radix) { &text[2..] } else { text };
    if text.len() > 8192 { return Err("Integer conversion exceeds static budget".into()); }
    let mut digits = Vec::with_capacity(text.len());
    let mut previous_digit = false;
    for &byte in text {
        if byte == 0 {
            return Err(error("ArgumentError", "string contains null byte"));
        }
        if byte == b'_' && previous_digit {
            previous_digit = false;
        } else if char::from(byte).to_digit(radix as u32).is_some() {
            digits.push(byte);
            previous_digit = true;
        } else {
            return Ok(None);
        }
    }
    if !previous_digit { return Ok(None); }
    Ok(BigInt::parse_bytes(&digits, radix as u32).map(|number| if negative { -number } else { number }))
}
