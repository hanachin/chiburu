//! Host JSON uses a bounded wire tree and the existing request-local Ruby heap.
use crate::{
    builtins::Failure,
    expr::{self, Types},
    host::{Scalar, WireArgument},
    machine::Machine,
    value::Value,
};

pub(crate) const VALUES: Types = Types(
    Types::OPTIONAL_BYTES.0 | Types::BOOL.0 | Types::INT.0 | Types::ARRAY.0 | Types::HASH.0,
);

pub(crate) fn encode(m: &mut Machine, value: &Value) -> Result<Vec<WireArgument>, Failure> {
    let mut args = Vec::new();
    flatten(m, value, &mut args, 0)?;
    Ok(args)
}

fn fixed(args: &mut Vec<WireArgument>, tag: u8, count: usize) {
    let mut bytes = vec![tag];
    bytes.extend((count as u32).to_le_bytes());
    args.push(WireArgument { kind: Scalar::JsonFixed(bytes), value: Value::Nil });
}

fn flatten(m: &mut Machine, value: &Value, args: &mut Vec<WireArgument>, depth: usize) -> Result<(), Failure> {
    if depth > 32 || args.len() >= 4096 {
        return Err(Failure::Ruby(Value::error("RangeError")));
    }
    let value = m.materialize(value)?;
    if let Value::Local(id) = value {
        // A collector is still a local Ruby object after an ordered loop,
        // but its completed contents are a represented runtime Array.
        if let Some(array) = m.state.runtime_arrays.get(&id) {
            if m.iterator_append_target != Some(id) && expr::types(array) == Some(Types::ARRAY) {
                args.push(WireArgument { kind: Scalar::JsonValue(depth as u8), value: array.clone() });
                return Ok(());
            }
        }
        let object = m.state.object(&value)?.clone();
        match object.kind.as_str() {
            "Hash" => {
                fixed(args, 7, object.pairs.len());
                for (key, item) in object.pairs {
                    let key = match key {
                        Value::Symbol(name) => Value::text(&name),
                        Value::Nil => Value::text(""),
                        Value::Integer(number) => Value::text(&number.to_string()),
                        Value::Bool(flag) => Value::text(if flag { "true" } else { "false" }),
                        other => m.materialize(&other)?,
                    };
                    if expr::types(&key) != Some(Types::BYTES) {
                        return Err(Failure::Ruby(Value::error("TypeError")));
                    }
                    flatten(m, &key, args, depth + 1)?;
                    flatten(m, &item, args, depth + 1)?;
                }
            }
            "Array" => {
                fixed(args, 6, object.data.len());
                for item in object.data {
                    flatten(m, &item, args, depth + 1)?;
                }
            }
            _ => return Err(Failure::Ruby(Value::error("TypeError"))),
        }
        return Ok(());
    }
    let value = match value {
        Value::Symbol(name) => Value::text(&name),
        other => other,
    };
    if !expr::types(&value).is_some_and(|kind| kind.subset(VALUES.union(Types::SYMBOL))) {
        return Err(Failure::Ruby(Value::error("TypeError")));
    }
    args.push(WireArgument { kind: Scalar::JsonValue(depth as u8), value });
    Ok(())
}
