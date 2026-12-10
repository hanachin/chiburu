//! Lower baseline-validated String byte access on represented Strings.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, PureOp, Types},
    machine::{Call, Machine, Step},
    value::Value,
};
use num_traits::ToPrimitive;

pub(crate) fn send(
    m: &mut Machine,
    receiver: Value,
    args: Vec<Value>,
    implicit: bool,
    destination: usize,
) -> Result<Step, Failure> {
    verify(m, "String", "getbyte", implicit)?;
    let [index] = args.as_slice() else {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    };
    if expr::types(index) == Some(Types::INT)
        && verify(m, "Integer", "__to_int", false).is_ok()
    {
        return primitive(m, &receiver, &args, destination);
    }
    // Run the public wrapper so that a user-defined conversion is dispatched.
    let entry = "String#getbyte";
    let rid = m.world.snapshot["core_methods"][entry]
        .as_u64()
        .ok_or("missing canonical String getbyte body")?;
    Ok(Step::Call(Call {
        rid,
        receiver,
        args,
        closure: Value::Nil,
        block: Value::Nil,
        entry: Some(entry.into()),
        keywords: vec![],
        destination,
    }))
}

pub(crate) fn primitive(
    m: &mut Machine,
    receiver: &Value,
    args: &[Value],
    destination: usize,
) -> Result<Step, Failure> {
    // Coercion can modify the same String through another reference.
    let receiver = m.materialize(receiver)?;
    if expr::types(&receiver) == Some(Types::OPTIONAL_BYTES) {
        return Ok(Step::Refine {
            value: receiver,
            nil_test: true,
        });
    }
    if receiver == Value::Nil {
        return Err(Failure::Ruby(Value::error("TypeError")));
    }
    let [index] = args else {
        return Err("internal String byte receiver/arity".into());
    };
    if expr::types(&receiver) != Some(Types::BYTES) || expr::types(index) != Some(Types::INT) {
        return Err("internal String byte requires represented String and Integer".into());
    }
    let value = {
        let mut arena = m.expressions.borrow_mut();
        if let Value::Integer(index) = index {
            let index = index.to_i64().ok_or("getbyte index outside i64")?;
            if let Some(bytes) = arena.literal_bytes(&receiver) {
                let at = if index < 0 { index + bytes.len() as i64 } else { index };
                let byte = usize::try_from(at).ok().and_then(|at| bytes.get(at));
                let value = byte.map_or(Value::Nil, |byte| Value::int(i64::from(*byte)));
                drop(arena);
                return returned(m, value, destination);
            }
        }
        let index = if crate::decimal_integer::source(&arena, index).is_some() {
            crate::decimal_integer::bounded(&mut arena, index)
                .ok_or("internal String byte requires an exact integer index")?
        } else {
            index.clone()
        };
        arena.apply(PureOp::GetByte, vec![receiver, index], Types::INT.union(Types::NIL))
    };
    returned(m, value, destination)
}

fn returned(m: &mut Machine, value: Value, destination: usize) -> Result<Step, Failure> {
    crate::arrays::returning(m, value, destination)?.ok_or("String byte continuation".into())
}
