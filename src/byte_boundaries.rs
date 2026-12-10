//! Ordered alternatives of source-known ASCII prefixes or suffixes.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{PureOp, Types},
    machine::Machine,
    value::Value,
};

pub(crate) fn alternatives(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
) -> Result<Option<Value>, Failure> {
    let op = match name {
        "start_with?" => PureOp::StartsWith,
        "end_with?" => PureOp::EndsWith,
        _ => return Ok(None),
    };
    if args.len() == 1 {
        return Ok(None);
    }
    let literals: Option<Vec<_>> = {
        let arena = m.expressions.borrow();
        args.iter().map(|value| {
            arena.literal_bytes(value).filter(|bytes| bytes.is_ascii())
        }).collect()
    };
    let Some(literals) = literals else { return Ok(None) };
    verify(m, "String", name, implicit)?;
    let mut arena = m.expressions.borrow_mut();
    let mut result = Value::Bool(false);
    for bytes in literals.into_iter().rev() {
        if bytes.is_empty() {
            result = Value::Bool(true);
        } else if result != Value::Bool(true) {
            let test = arena.apply(op, vec![receiver.clone(), Value::Bytes(bytes.into())], Types::BOOL);
            result = if result == Value::Bool(false) { test } else {
                match test {
                    Value::Bool(true) => Value::Bool(true),
                    Value::Bool(false) => result,
                    _ => arena.select(test, Value::Bool(true), result)?,
                }
            };
        }
    }
    Ok(Some(result))
}

pub(crate) fn class_equal(
    m: &mut Machine,
    name: &str,
    args: &[Value],
    implicit: bool,
) -> Result<Option<Value>, Failure> {
    let ("==" | "===", [other @ Value::Class(_)]) = (name, args) else {
        return Ok(None);
    };
    verify(m, "String", name, implicit)?;
    if name == "===" {
        verify(m, "String", "==", false)?;
    }
    let owner = m.world.owner(other, &m.state)?;
    verify(m, &owner, "respond_to?", false)?;
    if crate::reflection::presence(&m.world, &owner, "to_str")?.0
        || crate::reflection::response_hook(&mut m.world, &owner)?.is_some()
    {
        return Err("String comparison conversion/delegation requires source analysis".into());
    }
    Ok(Some(Value::Bool(false)))
}

/// At byte zero, Ruby clamps any nonnegative length to the receiver's size.
pub(crate) fn byte_prefix(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value], implicit: bool,
) -> Result<Option<Value>, Failure> {
    let ("byteslice", [start, length @ Value::Dynamic { types: Types::INT, .. }]) = (name, args) else {
        return Ok(None);
    };
    if *start != Value::int(0) || !m.expressions.borrow().integer_interval(length, 64)
        .is_some_and(|(low, high)| low >= 0 && high <= i128::from(i64::MAX)) {
        return Ok(None);
    }
    verify(m, "String", name, implicit)?;
    Ok(Some(m.expressions.borrow_mut().apply(PureOp::Slice,
        vec![receiver.clone(), Value::int(0), length.clone()], Types::BYTES)))
}
