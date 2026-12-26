//! Preserve identity when conversion returns a String and when comparing fresh copies.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Expr, Expressions, PureOp, Types},
    ids::ExprId,
    machine::Machine,
    value::Value,
};

// A computed key in a closed request can select among several stored
// strings. Test the selected pointer only when no arm constructs a string.
fn stored_alternative(arena: &Expressions, value: &Value) -> bool {
    if crate::value_join::stored_string(arena, value) { return true; }
    if !matches!(value, Value::Dynamic { .. }) { return false; }
    let mut pending = vec![value];
    let mut seen = std::collections::HashSet::new();
    while let Some(v) = pending.pop() {
        if *v == Value::Nil || crate::value_join::stored_string(arena, v) { continue; }
        let Value::Dynamic { id, .. } = v else { return false };
        if !seen.insert(*id) { continue; }
        let Expr::Select { yes, no, .. } = &arena.nodes[id.0 as usize] else { return false };
        pending.extend([yes, no]);
    }
    true
}

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
) -> Result<Option<Value>, Failure> {
    let [other] = args else { return Ok(None) };
    let right = expr::types(other);
    if name == "try_convert" {
        if matches!(receiver, Value::Class(class) if class.as_ref() == "String")
            && matches!(right, Some(Types::BYTES | Types::OPTIONAL_BYTES))
        {
            let owner = m.world.owner(receiver, &m.state)?;
            verify(m, &owner, name, implicit)?;
            return Ok(Some(other.clone()));
        }
        return Ok(None);
    }
    // Only one incoming path may alias another, possibly absent String.
    // Compare the original pointers, including nil, without a second lookup.
    if name == "equal?" && [receiver, other].iter().all(|v|
        expr::types(v).is_some_and(|ty| ty.subset(Types::OPTIONAL_BYTES))) {
        let represented = {
            let arena = m.expressions.borrow();
            let stored_key = |v: &Value| matches!(v, Value::Dynamic { id, .. }
                if matches!(&arena.nodes[id.0 as usize], Expr::Apply { op: PureOp::ArrayAt, args }
                    if arena.hash_api_pair(&args[0]).is_some() && matches!(args[1].small(), Ok(0 | -2))));
            (receiver != other && stored_alternative(&arena, receiver)
                && stored_alternative(&arena, other))
                || (stored_key(receiver) && allocation(&arena, other).is_some())
                || (stored_key(other) && allocation(&arena, receiver).is_some())
        };
        if represented {
            let types = expr::types(receiver).unwrap();
            if types.contains(Types::BYTES) { verify(m, "String", name, implicit)?; }
            if types.contains(Types::NIL) { verify(m, "NilClass", name, implicit)?; }
            return Ok(Some(m.expressions.borrow_mut().intern(
                Expr::SamePointer { left: receiver.clone(), right: other.clone() }, Types::BOOL,
            )));
        }
    }
    if expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    let same = if receiver == other {
        Some(true)
    } else if right.is_some_and(|types| !types.contains(Types::BYTES)) {
        Some(false)
    } else {
        let arena = m.expressions.borrow();
        match (allocation(&arena, receiver), allocation(&arena, other)) {
            (Some(left), Some(right)) => Some(left == right),
            _ => match (arena.literal_bytes(receiver), arena.literal_bytes(other)) {
                (Some(left), Some(right)) if left != right => Some(false),
                _ => None,
            },
        }
    };
    if same.is_none() && right == Some(Types::BYTES) {
        let native_message = |value: &Value| {
            matches!(value, Value::Dynamic { id, .. }
                if matches!(&m.expressions.borrow().nodes[id.0 as usize],
                    Expr::NativeErrorField { field: 2, .. } | Expr::NativeValue { field: 2, .. }))
        };
        let carried_string = |value: &Value| {
            let arena = m.expressions.borrow();
            let mut source = value;
            for _ in 0..64 {
                let Value::Dynamic { id, .. } = source else { return false };
                match &arena.nodes[id.0 as usize] {
                    Expr::HandlerValue { joined_string, .. } => return *joined_string,
                    Expr::HashReadSlot { environment_string, .. } => return *environment_string,
                    Expr::Encoded { value, .. } | Expr::KnownBytes { value, .. }
                    | Expr::Snapshot { value, .. } => source = value,
                    _ => return false,
                }
            }
            false
        };
        let observe_shared = {
            let arena = m.expressions.borrow();
            [receiver, other].iter().any(|value| arena.mutable_string_content(value)
                || (arena.shared_string_retags && arena.may_alias_retagged_string(value)))
        };
        if native_message(receiver) || native_message(other) || observe_shared
            || carried_string(receiver) || carried_string(other)
        {
            verify(m, "String", name, implicit)?;
            return Ok(Some(m.expressions.borrow_mut().intern(
                Expr::SamePointer { left: receiver.clone(), right: other.clone() }, Types::BOOL,
            )));
        }
    }
    if same.is_some() {
        verify(m, "String", name, implicit)?;
    }
    Ok(same.map(Value::Bool))
}

pub(crate) fn allocation<'a>(arena: &'a Expressions, mut value: &'a Value) -> Option<ExprId> {
    while let Value::Dynamic { id, .. } = value {
        match arena.nodes.get(id.0 as usize)? {
            Expr::Encoded { value: inner, .. } | Expr::Snapshot { value: inner, .. } => value = inner,
            Expr::Copy { .. } | Expr::Apply { op: PureOp::StringDeleteEdge { .. }, .. } => return Some(*id),
            _ => return None,
        }
    }
    None
}
