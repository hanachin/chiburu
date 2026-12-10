//! Dynamic signed indices over a small, initialized Array.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    expr::{PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};

pub(crate) fn lookup(
    m: &mut Machine,
    receiver: &Value,
    index: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if !matches!(
        index,
        Value::Dynamic {
            types: Types::INT,
            ..
        }
    ) {
        return Ok(None);
    }
    let (class, elements) = match receiver {
        Value::Local(id) => {
            let object = m.state.object(receiver)?;
            if object.kind != "Array"
                || object.data.len() > 512
                || m.state.runtime_arrays.contains_key(id)
            {
                return Ok(None);
            }
            (object.class.clone(), object.data.clone())
        }
        Value::Saved(id) => {
            let object = &m.world.objects[id];
            let Some(elements) = object["elements"].as_array() else {
                return Ok(None);
            };
            if object["kind"] != "Array" || elements.len() > 512 {
                return Ok(None);
            }
            let elements = elements
                .iter()
                .map(|value| m.world.decode(value))
                .collect::<Result<Vec<_>, _>>()?;
            (m.world.owner(receiver, &m.state)?, elements)
        }
        _ => return Ok(None),
    };
    let interval = m.expressions.borrow().integer_interval(index, 64);
    let Some((low, high)) = interval else {
        return Ok(None);
    };
    if low < i64::MIN as i128 || high > i64::MAX as i128 {
        return Ok(None);
    }
    if verify(m, &class, "[]", implicit).is_err() {
        return Ok(None);
    }
    if elements.len() > 32 {
        return crate::finite_tables::lookup(m, elements, index, (low, high), destination);
    }
    let size = elements.len() as i64;
    let compact = elements
        .iter()
        .all(|value| matches!(value, Value::Nil | Value::Bool(_)) || value.small().is_ok());
    if !compact {
        // Non-scalars and mutable values retain their exact references on each path.
        for (slot, value) in elements.into_iter().enumerate() {
            for candidate in [slot as i64 - size, slot as i64] {
                if !(low..=high).contains(&(candidate as i128)) {
                    continue;
                }
                let test = m.expressions.borrow_mut().apply(
                    PureOp::Equal,
                    vec![index.clone(), Value::int(candidate)],
                    Types::BOOL,
                );
                match crate::branch_facts::known(m, &test) {
                    Some(true) => return returning(m, value, destination),
                    Some(false) => {}
                    None => {
                        return Ok(Some(Step::Refine {
                            value: test,
                            nil_test: false,
                        }))
                    }
                }
            }
        }
        return returning(m, Value::Nil, destination);
    }
    let mut arena = m.expressions.borrow_mut();
    let mut result = Value::Nil;
    for (slot, value) in elements.into_iter().enumerate().rev() {
        for candidate in [slot as i64, slot as i64 - size] {
            if !(low..=high).contains(&(candidate as i128)) || result == value {
                continue;
            }
            let test = arena.apply(
                PureOp::Equal,
                vec![index.clone(), Value::int(candidate)],
                Types::BOOL,
            );
            result = match test {
                Value::Bool(true) => value.clone(),
                Value::Bool(false) => result,
                _ => arena.select(test, value.clone(), result)?,
            };
        }
    }
    drop(arena);
    returning(m, result, destination)
}
