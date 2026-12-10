//! Carry block presence through a source proof without exporting a callback ABI.
use crate::{builtins::Failure, value::Value};
use std::rc::Rc;

const KIND: &str = "native_block_presence";

pub(crate) fn opaque(value: &Value) -> bool {
    matches!(value, Value::Record(kind, fields) if kind.as_ref() == KIND && fields.is_empty())
}

pub(crate) fn formal(value: &Value) -> Option<Value> {
    match value {
        Value::Nil => Some(Value::Nil),
        Value::Block { .. } => Some(Value::Record(KIND.into(), Rc::new(Vec::new()))),
        value if opaque(value) => Some(value.clone()),
        _ => None,
    }
}

pub(crate) fn validate_send(receiver: &Value, args: &[Value], keywords: &[(Value, Value)]) -> Result<(), Failure> {
    if opaque(receiver) || args.iter().any(opaque)
        || keywords.iter().any(|(key, value)| opaque(key) || opaque(value))
    {
        return Err("native block proof cannot observe or invoke a callback".into());
    }
    Ok(())
}

