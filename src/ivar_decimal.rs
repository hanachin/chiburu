//! An outlined private binding can carry the source of an arbitrary Integer.
//! The caller retains a deferred Integer, so unsupported uses still refuse.
use crate::{
    builtins::Failure,
    expr::{self, Expr, Expressions, PureOp, Types},
    machine::Machine,
    value::Value,
};
use std::rc::Rc;

const CELL: &str = "ivar-decimal";

fn parts(value: &Value) -> Option<(&Value, &Value)> {
    let Value::Record(kind, fields) = value else { return None };
    if kind.as_ref() != CELL {
        return None;
    }
    let [ordinary, decimal] = fields.as_slice() else { unreachable!() };
    Some((ordinary, decimal))
}

/// These private values stay in the compiler's ivar map. Duplicating the
/// receiver copies the map, and overwriting the ivar replaces both arms.
pub(crate) fn cell(ordinary: Value, decimal: Value) -> Value {
    Value::Record(CELL.into(), Rc::new(vec![ordinary, decimal]))
}

pub(crate) fn read(machine: &Machine, value: Value) -> Result<Value, Failure> {
    let Some((ordinary, decimal)) = parts(&value) else { return Ok(value) };
    let absent = machine.expressions.borrow_mut().apply(
        PureOp::IsNil, vec![decimal.clone()], Types::BOOL,
    );
    match machine.resolve(&absent) {
        Value::Bool(true) => Ok(machine.resolve(ordinary)),
        Value::Bool(false) => Ok(restore(
            &mut machine.expressions.borrow_mut(), decimal.clone(), Types::INT,
        )),
        test => Err(Failure::Refine(test)),
    }
}

pub(crate) fn split(arena: &mut Expressions, value: &Value) -> Option<(Value, Value)> {
    split_at(arena, value, 64)
}

fn split_at(arena: &mut Expressions, value: &Value, depth: usize) -> Option<(Value, Value)> {
    if depth == 0 {
        return None;
    }
    if let Some((ordinary, decimal)) = parts(value) {
        return Some((ordinary.clone(), decimal.clone()));
    }
    if let Some(source) = crate::decimal_integer::source(arena, value).cloned() {
        // A narrowed optional decimal has the same source expression. Keep
        // its nil guard in the decimal arm when the slot itself is optional.
        let types = if expr::types(value) == Some(Types::INT) { Types::BYTES } else { expr::types(&source)? };
        let decimal = arena.intern(Expr::IvarDecimalSnapshot { source }, types);
        return Some((Value::Nil, decimal));
    }
    if let Value::Integer(integer) = value {
        return Some((Value::Nil, Value::text(&integer.to_string())));
    }
    if expr::types(value).is_some_and(|types| types.contains(Types::INT) && types.subset(Types::INT.union(Types::NIL)))
        && arena.integer_interval(value, 64).is_some_and(|(low, high)| {
            low >= crate::integer_limits::MINIMUM && high <= crate::integer_limits::MAXIMUM
        })
    {
        return Some((Value::Nil, digits(arena, value.clone())));
    }
    if let Value::Dynamic { id, .. } = value {
        if let Expr::Select { test, yes, no } = arena.nodes.get(id.0 as usize)?.clone() {
            let (left, left_digits) = split_at(arena, &yes, depth - 1)?;
            let (right, right_digits) = split_at(arena, &no, depth - 1)?;
            if left_digits != Value::Nil || right_digits != Value::Nil {
                return Some((
                    arena.select(test.as_ref().clone(), left, right).ok()?,
                    arena.select(test.as_ref().clone(), left_digits, right_digits).ok()?,
                ));
            }
        }
    }
    Some((value.clone(), Value::Nil))
}

pub(crate) fn snapshot(arena: &mut Expressions, value: &Value) -> Option<Value> {
    snapshot_at(arena, value, 64)
}

fn snapshot_at(arena: &mut Expressions, value: &Value, depth: usize) -> Option<Value> {
    if depth == 0 {
        return None;
    }
    if let Some(source) = crate::decimal_integer::source(arena, value).cloned() {
        let types = expr::types(&source)?;
        return Some(arena.intern(Expr::IvarDecimalSnapshot { source }, types));
    }
    let Value::Dynamic { id, .. } = value else { return None };
    let Expr::Select { test, yes, no } = arena.nodes.get(id.0 as usize)?.clone() else { return None };
    let left = snapshot_at(arena, &yes, depth - 1);
    let right = snapshot_at(arena, &no, depth - 1);
    if left.is_none() && right.is_none() {
        return None;
    }
    let yes = left.unwrap_or_else(|| digits(arena, yes));
    let no = right.unwrap_or_else(|| digits(arena, no));
    arena.select(test.as_ref().clone(), yes, no).ok()
}

pub(crate) fn digits(arena: &mut Expressions, value: Value) -> Value {
    match value {
        Value::Nil => Value::Nil,
        Value::Integer(integer) => Value::text(&integer.to_string()),
        value => {
            let types = expr::types(&value).expect("represented binding Integer");
            if types.contains(Types::NIL) {
                let absent = arena.apply(PureOp::IsNil, vec![value.clone()], Types::BOOL);
                let text = arena.apply(PureOp::ToString, vec![value], Types::BYTES);
                arena.select(absent, Value::Nil, text).expect("optional decimal bytes")
            } else {
                arena.apply(PureOp::ToString, vec![value], Types::BYTES)
            }
        }
    }
}

pub(crate) fn restore(arena: &mut Expressions, source: Value, types: Types) -> Value {
    arena.apply(PureOp::IntegerParse, vec![source], types)
}
