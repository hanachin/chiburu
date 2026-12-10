//! Fold the legacy binary64 scalar routines when their operands are source-known.
use crate::{builtins::Failure, dynamic::verify, expr::{self, PureOp, Types}, machine::{Machine, Step}, value::Value};
use num_bigint::BigInt;
use num_traits::{Signed, ToPrimitive};
use std::cmp::Ordering;

fn int_float(integer: &BigInt, bits: u64) -> Option<Ordering> {
    let value = f64::from_bits(bits);
    if value.is_nan() { return None; }
    if value.is_infinite() {
        return Some(if value.is_sign_positive() { Ordering::Less } else { Ordering::Greater });
    }
    let exponent = ((bits >> 52) & 2047) as i32;
    let mut significand = BigInt::from(bits & ((1 << 52) - 1));
    let power = if exponent == 0 { -1074 } else {
        significand += BigInt::from(1u64 << 52);
        exponent - 1075
    };
    if bits >> 63 != 0 { significand = -significand; }
    Some(if power >= 0 { integer.cmp(&(significand << power as usize)) }
        else { (integer << (-power) as usize).cmp(&significand) })
}

fn numeric_order(left: &Value, right: &Value) -> Option<Option<Ordering>> {
    Some(match (left, right) {
        (Value::Integer(a), Value::Float(b)) => int_float(a, *b),
        (Value::Float(a), Value::Integer(b)) => int_float(b, *a).map(Ordering::reverse),
        (Value::Float(a), Value::Float(b)) => f64::from_bits(*a).partial_cmp(&f64::from_bits(*b)),
        _ => return None,
    })
}

fn comparison(left: &Value, right: &Value, name: &str) -> Option<bool> {
    let order = numeric_order(left, right)?;
    Some(match name {
        "==" | "===" => order == Some(Ordering::Equal),
        "!=" => order != Some(Ordering::Equal),
        "<" => order == Some(Ordering::Less),
        "<=" => matches!(order, Some(Ordering::Less | Ordering::Equal)),
        ">" => order == Some(Ordering::Greater),
        ">=" => matches!(order, Some(Ordering::Greater | Ordering::Equal)),
        _ => return None,
    })
}

fn verify_comparison(m: &mut Machine, owner: &str, name: &str, implicit: bool) -> Result<(), Failure> {
    verify(m, owner, name, implicit)?;
    if matches!(name, "!=" | "===") { verify(m, owner, "==", false)?; }
    Ok(())
}

fn float(value: f64) -> Value {
    Value::Float(value.to_bits())
}

fn as_float(value: &Value) -> Option<f64> {
    match value {
        Value::Float(bits) => Some(f64::from_bits(*bits)),
        Value::Integer(integer) => integer.to_f64(),
        _ => None,
    }
}

pub(crate) fn divide_values(left: &Value, right: &Value) -> Result<Option<Value>, Failure> {
    match (left, right) {
        (Value::Integer(left), Value::Integer(right)) => crate::value::floor_div(left, right)
            .map(|value| Some(Value::Integer(value)))
            .map_err(|_| ruby_error("ZeroDivisionError", "divided by 0")),
        (Value::Float(_), _) | (_, Value::Float(_)) => Ok(as_float(left).zip(as_float(right))
            .map(|(left, right)| float(left / right))),
        _ => Ok(None),
    }
}

fn ruby_error(class: &str, message: &str) -> Failure {
    Failure::Ruby(Value::error_with_message(class, Value::text(message)))
}

fn checked_finite(value: f64) -> Result<f64, Failure> {
    if value.is_finite() {
        Ok(value)
    } else {
        Err(ruby_error("FloatDomainError", &crate::float_text::format(value)))
    }
}

fn integer_conversion(value: f64) -> Option<Value> {
    const LIMIT: f64 = 9223372036854775808.0;
    (-LIMIT..LIMIT).contains(&value).then(|| Value::int(value as i64))
}

fn rounding(name: &str, value: f64, places: i64) -> Result<Value, Failure> {
    // The mruby `round` entry has a different large-value result from the
    // other three rounding methods and preserves nonfinite values for places > 0.
    if name == "round" {
        if places > 0 && !value.is_finite() { return Ok(float(value)); }
        checked_finite(value)?;
        if places > 17 { return Ok(float(value)); }
        if places < -17 { return Ok(Value::int(0)); }
        let scale = 10f64.powi(places.unsigned_abs() as i32);
        if places > 0 {
            let rounded = (value * scale).round() / scale;
            return Ok(float(if rounded.is_finite() { rounded } else { value }));
        }
        let rounded = (value / scale).round() * scale;
        return Ok(integer_conversion(rounded).unwrap_or_else(|| float(rounded)));
    }
    if places > 0 && (places > 15 || value == 0.0) { return Ok(float(value)); }
    if value == 0.0 { return Ok(Value::int(0)); }
    let scale = if places.unsigned_abs() > 308 { f64::INFINITY } else { 10f64.powf(places.unsigned_abs() as f64) };
    let scaled = if places < 0 { value / scale } else { value * scale };
    let rounded = match name {
        "ceil" => scaled.ceil(),
        "floor" => scaled.floor(),
        _ => scaled.trunc(),
    };
    if places > 0 { return checked_finite(rounded / scale).map(float); }
    let rounded = checked_finite(rounded * scale)?;
    integer_conversion(rounded).ok_or_else(|| ruby_error("RangeError", "integer overflow in rounding"))
}

fn divmod(left: f64, right: f64) -> Result<(f64, f64), Failure> {
    if right.is_nan() { return Ok((right, right)); }
    if right == 0.0 { return Err(ruby_error("ZeroDivisionError", "divided by 0")); }
    let mut remainder = if right.is_infinite() && !left.is_infinite() { left } else { left % right };
    let mut quotient = if left.is_infinite() && !right.is_infinite() { left } else { ((left - remainder) / right).round() };
    if remainder == 0.0 { remainder = 0.0; }
    if quotient == 0.0 { quotient = 0.0; }
    if right * remainder < 0.0 {
        remainder += right;
        quotient -= 1.0;
    }
    Ok((quotient, remainder))
}

pub(crate) fn send(m: &mut Machine, receiver: &Value, name: &str, args: &[Value], implicit: bool, destination: usize) -> Result<Option<Step>, Failure> {
    if name == "to_f" && args.is_empty() && expr::types(receiver) == Some(Types::BYTES) {
        let bytes = m.expressions.borrow().literal_bytes(receiver);
        if let Some(bytes) = bytes {
            verify(m, "String", name, implicit)?;
            return crate::arrays::returning(m, float(crate::float_text::parse(&bytes)), destination);
        }
    }
    let integer = expr::types(receiver) == Some(Types::INT);
    if integer && args == [Value::Nil] && matches!(name, "<" | "<=" | ">" | ">=" | "+" | "-" | "*" | "/" | "%") {
        if crate::reflection::presence(&m.world, "NilClass", "coerce")?.0 { return Ok(None); }
        verify(m, "Integer", name, implicit)?;
        verify(m, "NilClass", "method_missing", false)?;
        let (class, message) = if matches!(name, "<" | "<=" | ">" | ">=") {
            ("ArgumentError", "comparison of Integer with nil failed")
        } else { ("TypeError", "nil can't be coerced into Integer") };
        let mut error = Value::error(class);
        if let Value::Error { message: field, .. } = &mut error { *field = Box::new(Value::text(message)); }
        return Err(Failure::Ruby(error));
    }
    if integer && name == "to_s" && args == [Value::int(10)] {
        if crate::decimal_integer::source(&m.expressions.borrow(), receiver).is_some() { return Ok(None); }
        if let Some(step) = crate::decimal_integer::send(m, receiver, "Integer", name, &[], implicit, destination)? { return Ok(Some(step)); }
        verify(m, "Integer", name, implicit)?;
        let result = m.expressions.borrow_mut().apply(PureOp::ToString, vec![receiver.clone()], Types::BYTES);
        return crate::arrays::returning(m, result, destination);
    }
    if let Value::Integer(value) = receiver {
        let bits = match (name, args) {
            ("<<" | ">>" | "&" | "|" | "^", [Value::Integer(right)]) => match name {
                "<<" | ">>" => {
                    let count = right.to_i64().filter(|n| (-1024..=1024).contains(n)).ok_or("constant shift exceeds supported width")?;
                    let width = count.unsigned_abs() as usize;
                    if (name == "<<") == (count >= 0) { value << width } else { value >> width }
                }
                "&" => value & right, "|" => value | right, _ => value ^ right,
            },
            ("~", []) => !value,
            ("bit_length", []) => BigInt::from(if value.is_negative() { (!value).bits() } else { value.bits() }),
            ("**", [Value::Integer(power)]) if power.is_negative() => {
                let power = power.to_i32().ok_or("constant exponent outside supported width")?;
                let base = as_float(receiver).ok_or("Integer cannot be converted to Float")?;
                verify(m, "Integer", name, implicit)?;
                return crate::arrays::returning(m, float(base.powf(f64::from(power))), destination);
            }
            ("**", [Value::Integer(power)]) => {
                let power = power.to_u32().filter(|power| value.bits().saturating_mul(u64::from(*power)) <= 4096 && *power <= 4096)
                    .ok_or("constant power exceeds supported width")?;
                verify(m, "Integer", name, implicit)?;
                return crate::arrays::returning(m, Value::Integer(value.pow(power)), destination);
            }
            ("to_f", []) => {
                verify(m, "Integer", name, implicit)?;
                let float = value.to_f64().unwrap_or(if value.is_negative() { f64::NEG_INFINITY } else { f64::INFINITY });
                return crate::arrays::returning(m, Value::Float(float.to_bits()), destination);
            }
            _ => return float_send(m, receiver, name, args, implicit, destination),
        };
        if bits.to_i64().is_none() { return Err("constant bit operation needs wider representation".into()); }
        verify(m, "Integer", name, implicit)?;
        return crate::arrays::returning(m, Value::Integer(bits), destination);
    }
    float_send(m, receiver, name, args, implicit, destination)
}

fn float_send(m: &mut Machine, receiver: &Value, name: &str, args: &[Value], implicit: bool, destination: usize) -> Result<Option<Step>, Failure> {
    if let Value::Float(bits) = receiver {
        let number = f64::from_bits(*bits);
        if let Some(result) = float_unary(m, number, name, args, implicit)? {
            return crate::arrays::returning(m, result, destination);
        }
    }
    let [right] = args else { return Ok(None) };
    if let Some(result) = float_binary(m, receiver, right, name, implicit)? {
        return crate::arrays::returning(m, result, destination);
    }
    if name == "<=>" {
        if let Some(order) = numeric_order(receiver, right) {
            let owner = m.world.owner(receiver, &m.state)?;
            verify(m, &owner, name, implicit)?;
            let result = order.map_or(Value::Nil, |order| Value::int(order as i64));
            return crate::arrays::returning(m, result, destination);
        }
    }
    if let Value::Float(bits) = receiver {
        if name == "eql?" {
            verify(m, "Float", name, implicit)?;
            let same = matches!(right, Value::Float(other) if f64::from_bits(*bits) == f64::from_bits(*other));
            return crate::arrays::returning(m, Value::Bool(same), destination);
        }
    }
    if !matches!(name, "==" | "===" | "!=" | "<" | "<=" | ">" | ">=") { return Ok(None); }
    let owner = if matches!(receiver, Value::Float(_)) { "Float" } else { "Integer" };
    if let Some(result) = comparison(receiver, right, name) {
        verify_comparison(m, owner, name, implicit)?;
        return crate::arrays::returning(m, Value::Bool(result), destination);
    }
    let (dynamic, bits, reverse) = match (receiver, right) {
        (value @ Value::Dynamic { types: Types::INT, .. }, Value::Float(bits)) => (value, *bits, false),
        (Value::Float(bits), value @ Value::Dynamic { types: Types::INT, .. }) => (value, *bits, true),
        _ => return Ok(None),
    };
    let literal = f64::from_bits(bits);
    let operation = if reverse { match name { "<" => ">", "<=" => ">=", ">" => "<", ">=" => "<=", other => other } } else { name };
    verify_comparison(m, owner, name, implicit)?;
    if !literal.is_finite() {
        let result = comparison(&Value::int(0), &Value::Float(bits), operation).unwrap();
        return crate::arrays::returning(m, Value::Bool(result), destination);
    }
    let dynamic = crate::decimal_integer::bounded(&mut m.expressions.borrow_mut(), dynamic).unwrap_or_else(|| dynamic.clone());
    let (low, high) = m.expressions.borrow().integer_interval(&dynamic, 64).ok_or("dynamic Float comparison requires exact bounds")?;
    const EXACT: i128 = 1 << 53;
    if literal.fract() != 0.0 || !(literal.abs() < EXACT as f64 || low >= -EXACT && high <= EXACT && literal.abs() <= EXACT as f64) {
        return Err("dynamic Float comparison requires exact bounds".into());
    }
    let threshold = Value::int(literal as i64);
    let comparison = match operation {
        "==" | "===" | "!=" => PureOp::Equal, "<" => PureOp::Less, "<=" => PureOp::LessEqual,
        ">" => PureOp::Greater, _ => PureOp::GreaterEqual,
    };
    let mut arena = m.expressions.borrow_mut();
    let mut result = arena.apply(comparison, vec![dynamic.clone(), threshold], Types::BOOL);
    if operation == "!=" { result = arena.apply(PureOp::Not, vec![result], Types::BOOL); }
    drop(arena);
    crate::arrays::returning(m, result, destination)
}

fn float_unary(m: &mut Machine, number: f64, name: &str, args: &[Value], implicit: bool) -> Result<Option<Value>, Failure> {
    let result = match (name, args) {
        ("ceil" | "floor" | "round" | "truncate", [] | [Value::Integer(_)]) => {
            let places = args.first().map_or(Ok(0), Value::small)?;
            verify(m, "Float", name, implicit)?;
            return rounding(name, number, places).map(Some);
        }
        ("to_i" | "to_int", []) => {
            verify(m, "Float", name, implicit)?;
            let value = checked_finite(number)?.trunc();
            return integer_conversion(value).map(Some).ok_or_else(|| ruby_error("RangeError", "integer overflow in to_f"));
        }
        ("to_s" | "inspect", []) => {
            let text = Value::text(&crate::float_text::format(number));
            m.expressions.borrow_mut().fresh_copy(text)
        }
        ("to_f" | "+@", []) => float(number),
        ("-@", []) => float(-number),
        ("abs", []) => float(number.abs()),
        ("finite?", []) => Value::Bool(number.is_finite()),
        ("nan?", []) => Value::Bool(number.is_nan()),
        ("infinite?", []) if number.is_infinite() => Value::int(if number.is_sign_negative() { -1 } else { 1 }),
        ("infinite?", []) => Value::Nil,
        _ => return Ok(None),
    };
    verify(m, "Float", name, implicit)?;
    Ok(Some(result))
}

fn float_binary(m: &mut Machine, left: &Value, right: &Value, name: &str, implicit: bool) -> Result<Option<Value>, Failure> {
    let float_left = matches!(left, Value::Float(_));
    let float_operation = float_left || matches!(right, Value::Float(_)) || matches!(name, "quo" | "fdiv");
    if !float_operation || !matches!(name, "+" | "-" | "*" | "/" | "%" | "modulo" | "**" | "divmod" | "quo" | "fdiv") {
        return Ok(None);
    }
    let Some(left_value) = as_float(left) else { return Ok(None) };
    let owner = if float_left { "Float" } else { "Integer" };
    let right_value = match as_float(right) {
        Some(value) => value,
        None if float_left && right == &Value::Nil => {
            verify(m, owner, name, implicit)?;
            return Err(ruby_error("TypeError", "can't convert nil into Float"));
        }
        None => return Ok(None),
    };
    verify(m, owner, name, implicit)?;
    if matches!(name, "quo" | "fdiv") {
        verify(m, owner, "to_f", false)?;
        verify(m, "Float", "/", false)?;
    }
    if name == "modulo" {
        verify(m, owner, "%", false)?;
    }
    let result = match name {
        "+" => left_value + right_value,
        "-" => left_value - right_value,
        "*" => left_value * right_value,
        "/" | "quo" | "fdiv" => left_value / right_value,
        "**" => left_value.powf(right_value),
        "%" | "modulo" => divmod(left_value, right_value)?.1,
        "divmod" => {
            let (quotient, remainder) = divmod(left_value, right_value)?;
            let items = vec![integer_conversion(quotient).unwrap_or_else(|| float(quotient)), float(remainder)];
            let (values, state) = m.state.allocate("Array", "Array", Default::default(), items);
            m.state = state;
            return Ok(Some(values));
        }
        _ => unreachable!("classified Float arithmetic"),
    };
    Ok(Some(float(result)))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn compare_without_rounding_integers() {
        let value = BigInt::from((1u64 << 53) + 1);
        let bits = ((1u64 << 53) as f64).to_bits();
        assert_eq!(int_float(&value, bits), Some(Ordering::Greater));
        assert_eq!(int_float(&BigInt::from(0), (-0.0f64).to_bits()), Some(Ordering::Equal));
        assert_eq!(int_float(&BigInt::from(0), 1), Some(Ordering::Less));
        assert_eq!(int_float(&BigInt::from(0), f64::NAN.to_bits()), None);
        assert_eq!(int_float(&BigInt::from(0), f64::NEG_INFINITY.to_bits()), Some(Ordering::Greater));
    }
}
