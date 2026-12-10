//! Compare nullable Strings using the checked owners without splitting on nil.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, PureOp, Types},
    machine::Machine,
    value::Value,
};

pub(crate) fn nullable(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
) -> Option<Value> {
    let [right] = args else { return None };
    if !m.rack_resources
        || expr::types(receiver) != Some(Types::OPTIONAL_BYTES)
        || !matches!(name, "==" | "===" | "!=")
        || !expr::types(right).is_some_and(|types| types.subset(Types::OPTIONAL_BYTES))
    {
        return None;
    }
    let contracts = m.contracts.as_mut()?;
    for owner in ["NilClass", "String"] {
        contracts
            .intrinsic(&mut m.world, owner, name, implicit)
            .ok()?;
        if matches!(name, "===" | "!=") {
            contracts.intrinsic(&mut m.world, owner, "==", false).ok()?;
        }
    }
    let mut arena = m.expressions.borrow_mut();
    let equal = arena.apply(
        PureOp::Equal,
        vec![receiver.clone(), right.clone()],
        Types::BOOL,
    );
    Some(if name == "!=" {
        arena.apply(PureOp::Not, vec![equal], Types::BOOL)
    } else {
        equal
    })
}

pub(crate) fn send(
    m: &mut Machine,
    left: &Value,
    name: &str,
    right: &Value,
    implicit: bool,
) -> Result<Option<Value>, Failure> {
    let right_types = expr::types(right);
    if expr::types(left) != Some(Types::BYTES) {
        return Ok(None);
    }
    let right_is_string = matches!(right_types, Some(Types::BYTES | Types::OPTIONAL_BYTES));
    if name == "<=>" && !right_is_string {
        if right_types.is_some_and(|types| !types.contains(Types::BYTES))
            || matches!(right, Value::Float(_) | Value::Symbol(_) | Value::Class(_))
        {
            verify(m, "String", name, implicit)?;
            return Ok(Some(Value::Nil));
        }
        return Ok(None);
    }
    if !right_is_string {
        return Ok(None);
    }
    let relation = match name {
        "<" => Some(PureOp::Less),
        "<=" => Some(PureOp::LessEqual),
        ">" => Some(PureOp::Greater),
        ">=" => Some(PureOp::GreaterEqual),
        _ => None,
    };
    if let Some(op) = relation {
        if right_types != Some(Types::BYTES) {
            return Ok(None);
        }
        verify(m, "String", name, implicit)?;
        let order = send(m, left, "<=>", right, false)?.ok_or("String order is unavailable")?;
        verify(m, "Integer", name, false)?;
        return Ok(Some(m.expressions.borrow_mut().apply(
            op, vec![order, Value::int(0)], Types::BOOL,
        )));
    }
    let (a, b, encodings) = {
        let arena = m.expressions.borrow();
        (
            arena.literal_bytes(left),
            arena.literal_bytes(right),
            (arena.encoding(left), arena.encoding(right)),
        )
    };
    if name == "<=>" {
        verify(m, "String", name, implicit)?;
        if let (Some(a), Some(b)) = (a, b) {
            return Ok(Some(Value::int(a.cmp(&b) as i64)));
        }
        let types = if right_types == Some(Types::OPTIONAL_BYTES) {
            Types::INT.union(Types::NIL)
        } else {
            Types::INT
        };
        return Ok(Some(m.expressions.borrow_mut().apply(
            PureOp::StringOrder,
            vec![left.clone(), right.clone()],
            types,
        )));
    }
    if name == "casecmp?" {
        if right_types != Some(Types::BYTES) { return Ok(None); }
        let byte_fold = |value, encoding| encoding == Some(Encoding::Binary)
            || crate::branch_facts::ascii_content(m, value);
        if !byte_fold(left, encodings.0) || !byte_fold(right, encodings.1) {
            return Ok(None);
        }
        verify(m, "String", name, implicit)?;
        verify(m, "String", "__string_try_to_str", false)?;
        verify(m, "String", "__core_string_unicode_case", true)?;
        verify(m, "String", "==", false)?;
        return Ok(Some(m.expressions.borrow_mut().apply(
            PureOp::CaseEqual, vec![left.clone(), right.clone()], Types::BOOL,
        )));
    }
    let (Some(a_mode), Some(b_mode)) = encodings else {
        return Ok(None);
    };
    if a_mode != b_mode
        && ![a, b]
            .iter()
            .any(|bytes| bytes.as_ref().is_some_and(|bytes| bytes.is_ascii()))
    {
        return Ok(None);
    }
    verify(m, "String", name, implicit)?;
    verify(m, "String", "__string_try_to_str", false)?;
    verify(m, "String", "<=>", false)?;
    verify(m, "String", "__core_string_unicode_case", true)?;
    let types = if right_types == Some(Types::OPTIONAL_BYTES) {
        verify(m, "NilClass", "__string_try_to_str", false)?;
        Types::INT.union(Types::NIL)
    } else {
        Types::INT
    };
    Ok(Some(m.expressions.borrow_mut().apply(
        PureOp::CaseCmp,
        vec![left.clone(), right.clone()],
        types,
    )))
}
