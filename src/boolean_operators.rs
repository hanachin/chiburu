//! NilClass, FalseClass and TrueClass eager truth operators.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    expr::{PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value], implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if !matches!(name, "&" | "|" | "^") || !matches!(receiver,
        Value::Nil | Value::Bool(_) | Value::Dynamic { types: Types::BOOL, .. })
    {
        return Ok(None);
    }
    if matches!(receiver, Value::Dynamic { .. }) {
        verify(m, "TrueClass", name, implicit)?;
        verify(m, "FalseClass", name, implicit)?;
    } else {
        verify(m, receiver.class(), name, implicit)?;
    }
    let [right] = args else {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    };
    let right = m.resolve(right);
    let left = m.resolve(receiver);
    let result = {
        let mut arena = m.expressions.borrow_mut();
        let truth = arena.apply(PureOp::Truth, vec![right], Types::BOOL);
        let (yes, no) = match name {
            "&" => (truth, Value::Bool(false)),
            "|" => (Value::Bool(true), truth),
            "^" => (arena.apply(PureOp::Not, vec![truth.clone()], Types::BOOL), truth),
            _ => unreachable!("selected truth operator"),
        };
        arena.select(left, yes, no)?
    };
    returning(m, result, destination)
}
