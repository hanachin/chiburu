//! Bound String repetition before lowering a single allocation and byte copy.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};

const WASM_MEMORY_BYTES: i128 = 1 << 26;
const STRING_HEADER_BYTES: i128 = 8;

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    if expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    verify(m, "String", "*", implicit)?;
    let [count] = args else {
        return Err(ruby_error("ArgumentError", &format!(
            "wrong number of arguments (given {}, expected 1)", args.len()
        )));
    };
    let count = match count {
        Value::Float(bits) => {
            let value = f64::from_bits(*bits).trunc();
            if !value.is_finite() {
                let label = if value.is_nan() {
                    "NaN"
                } else if value.is_sign_negative() {
                    "-Infinity"
                } else {
                    "Infinity"
                };
                return Err(ruby_error("RangeError", &format!("float {label} out of range")));
            }
            let min = i64::MIN as f64;
            if !(min..-min).contains(&value) {
                return Err(ruby_error("RangeError", "integer out of range"));
            }
            Value::int(value as i64)
        }
        Value::Integer(_) if count.small().is_err() =>
            return Err(ruby_error("RangeError", "integer out of range")),
        Value::Nil => return Err(ruby_error("TypeError", "nil cannot be converted to Integer")),
        Value::Bool(value) => return Err(ruby_error("TypeError", &format!(
            "{value} cannot be converted to Integer"
        ))),
        value if expr::types(value) == Some(Types::BYTES) =>
            return Err(ruby_error("TypeError", "String cannot be converted to Integer")),
        value if expr::types(value) == Some(Types::INT) => value.clone(),
        _ => return Err("String repetition requires a represented numeric count".into()),
    };
    let mut arena = m.expressions.borrow_mut();
    let (low, high) = arena.integer_interval(&count, 64)
        .ok_or("String repetition count needs a proved Integer range")?;
    if low < i128::from(i64::MIN) || high > i128::from(i64::MAX) {
        return Err("String repetition count outside signed 64-bit range".into());
    }
    if low < 0 {
        let nonnegative = arena.apply(PureOp::GreaterEqual, vec![count.clone(), Value::int(0)], Types::BOOL);
        drop(arena);
        match crate::branch_facts::known(m, &nonnegative) {
            Some(true) => {}
            Some(false) => return Err(ruby_error("ArgumentError", "negative argument")),
            None => return Ok(Some(Step::Refine { value: nonnegative, nil_test: false })),
        }
        arena = m.expressions.borrow_mut();
    }
    let width = crate::numeric::byte_width(&arena, receiver)
        .map_or(WASM_MEMORY_BYTES, i128::from);
    let max_bytes = width * high.max(0);
    let literal = arena.literal_content(receiver);
    if literal.as_ref().is_some_and(|(bytes, _)| count.small().ok().is_some_and(|n|
        bytes.len() as i128 * i128::from(n) > i128::from(i64::MAX)))
    {
        return Err(ruby_error("ArgumentError", "argument too big"));
    }
    let result = if high == 1 && low == 1 {
        arena.fresh_copy(receiver.clone())
    } else if let Some((bytes, encoding, times)) = literal
        .and_then(|(bytes, encoding)| Some((bytes, encoding, usize::try_from(count.small().ok()?).ok()?)))
        .filter(|(bytes, _, times)| bytes.len().saturating_mul(*times) <= 4096)
    {
        let bytes = if bytes.is_empty() { Vec::new() } else { bytes.repeat(times) };
        let copy = arena.fresh_copy(Value::Bytes(bytes.into()));
        if encoding == Encoding::Utf8 { copy } else { arena.encoded(copy, encoding, Types::BYTES) }
    } else {
        if max_bytes > WASM_MEMORY_BYTES - STRING_HEADER_BYTES {
            // The inferred upper bound may span the entire request arena,
            // e.g. the length of a capture from a loop-carried String.
            // For an exact unit width, test the count before any narrowing
            // or multiplication in Wasm. Keep static oversize refusals.
            let Some((bytes, _)) = arena.literal_content(receiver)
                .filter(|(bytes, _)| !bytes.is_empty() && count.small().is_err()) else {
                return Err("String repetition may exceed Wasm memory".into());
            };
            let limit = (WASM_MEMORY_BYTES - STRING_HEADER_BYTES) / bytes.len() as i128;
            let fits = arena.apply(PureOp::LessEqual, vec![count.clone(), Value::int(limit as i64)], Types::BOOL);
            drop(arena);
            match crate::branch_facts::known(m, &fits) {
                Some(true) => {}
                Some(false) => return Err(ruby_error("RangeError", "String repetition exceeds Wasm memory")),
                None => return Ok(Some(Step::Refine { value: fits, nil_test: false })),
            }
            arena = m.expressions.borrow_mut();
        }
        arena.apply(PureOp::StringRepeat, vec![receiver.clone(), count], Types::BYTES)
    };
    drop(arena);
    crate::arrays::returning(m, result, destination)
}

fn ruby_error(class: &str, message: &str) -> Failure {
    Failure::Ruby(Value::error_with_message(class, Value::text(message)))
}
