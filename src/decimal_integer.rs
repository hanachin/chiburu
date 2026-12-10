//! Check deferred decimal operands before using them as exact integers.
use std::ops::ControlFlow;

use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Expr, Expressions, PureOp, Types},
    integer_limits::{range_error, MAXIMUM, MINIMUM},
    machine::{Machine, Step},
    value::Value,
};

pub(crate) fn source<'a>(arena: &'a Expressions, parsed: &Value) -> Option<&'a Value> {
    let Value::Dynamic { id, .. } = parsed else {
        return None;
    };
    match arena.nodes.get(id.0 as usize)? {
        Expr::Apply {
            op: PureOp::IntegerParse,
            args,
        } => args.first(),
        _ => None,
    }
}

/// Whether the operand can be used without invoking decimal materialization.
pub(crate) fn already_exact(arena: &Expressions, operand: &Value) -> bool {
    let Value::Dynamic { id, types } = operand else { return true };
    if !types.contains(Types::INT) { return true; }
    // A choice can carry a deferred decimal in either arm.
    !matches!(arena.nodes.get(id.0 as usize),
        None | Some(Expr::Select { .. } | Expr::Apply { op: PureOp::IntegerParse, .. }))
}

/// Lift a deferred decimal only when its source width proves an exact int61.
pub(crate) fn bounded(arena: &mut Expressions, parsed: &Value) -> Option<Value> {
    let source = source(arena, parsed)?.clone();
    let width = crate::numeric::byte_width(arena, &source).filter(|width| *width <= 18)?;
    let limit = 10i64.pow(width) - 1;
    let value = arena.apply(PureOp::ExactDecimal, vec![source], Types::INT);
    Some(arena.apply(PureOp::BoundedInteger { low: -limit, high: limit }, vec![value], Types::INT))
}

/// Return a represented decimal and, if needed, its int61 admission test.
pub(crate) fn materialize(arena: &mut Expressions, operand: &Value) -> Option<(Value, Option<Value>)> {
    materialize_value(arena, operand, 64)
}

fn materialize_value(
    arena: &mut Expressions,
    operand: &Value,
    depth: usize,
) -> Option<(Value, Option<Value>)> {
    if depth == 0 || !expr::types(operand)?.contains(Types::INT) {
        return None;
    }
    if let Some(parsed) = source(arena, operand).cloned() {
        if let Some(value) = bounded(arena, operand) {
            return Some((value, None));
        }
        let value = arena.apply(PureOp::ExactDecimal, vec![parsed], Types::INT);
        let test = arena.apply(PureOp::Int61Fits, vec![value.clone()], Types::BOOL);
        let value = arena.apply(
            PureOp::BoundedInteger {
                low: MINIMUM as i64,
                high: MAXIMUM as i64,
            },
            vec![value],
            Types::INT,
        );
        return Some((value, Some(test)));
    }
    let Value::Dynamic { id, .. } = operand else { return None };
    let Expr::Select { test, yes, no } = arena.nodes.get(id.0 as usize)?.clone() else {
        return None;
    };
    let converted_yes = materialize_value(arena, &yes, depth - 1);
    let converted_no = materialize_value(arena, &no, depth - 1);
    if converted_yes.is_none() && converted_no.is_none() {
        return None;
    }
    let (yes, guard_yes) = converted_yes.unwrap_or((yes, None));
    let (no, guard_no) = converted_no.unwrap_or((no, None));
    let guard = if guard_yes.is_some() || guard_no.is_some() {
        Some(arena.select(
            test.as_ref().clone(),
            guard_yes.unwrap_or(Value::Bool(true)),
            guard_no.unwrap_or(Value::Bool(true)),
        ).ok()?)
    } else {
        None
    };
    Some((arena.select(test.as_ref().clone(), yes, no).ok()?, guard))
}

/// Materialize only the operands consumed by this operation. The caller
/// retries the operation under the recorded guard before committing writes.
pub(crate) fn exact_values(
    m: &Machine,
    values: &mut [Value],
) -> Result<ControlFlow<Step>, Failure> {
    for operand in values {
        let converted = materialize(&mut m.expressions.borrow_mut(), operand);
        let Some((value, test)) = converted else { continue };
        if let Some(test) = test {
            match crate::branch_facts::known(m, &test) {
                Some(true) => {}
                Some(false) => return Err(Failure::Ruby(range_error())),
                None => return Ok(ControlFlow::Break(Step::Refine {
                    value: test,
                    nil_test: false,
                })),
            }
        }
        *operand = value;
    }
    Ok(ControlFlow::Continue(()))
}

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    owner: &str,
    name: &str,
    args: &[Value],
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let comparison = match name {
        "==" | "!=" | "===" | "eql?" => Some(PureOp::Equal),
        "<" => Some(PureOp::Less),
        "<=" => Some(PureOp::LessEqual),
        ">" => Some(PureOp::Greater),
        ">=" => Some(PureOp::GreaterEqual),
        _ => None,
    };
    match (name, args) {
        ("[]", [index])
            if matches!(owner, "Array" | "String") && expr::types(index) == Some(Types::INT) => {}
        ("[]=", [_, _]) if owner == "Array" && matches!(receiver, Value::Local(_))
            && matches!(m.stack.last().and_then(|frame| frame.entry.as_deref()),
                        Some("Array#map!" | "Array#collect!")) => {}
        ("abs" | "-@" | "succ" | "next", []) if owner == "Integer" => {}
        ("to_i" | "to_int" | "to_s" | "inspect", []) if owner == "Integer" => {
            let exact = bounded(&mut m.expressions.borrow_mut(), receiver);
            let Some(exact) = exact else { return Ok(None) };
            verify(m, "Integer", name, implicit)?;
            let result = if matches!(name, "to_s" | "inspect") {
                m.expressions.borrow_mut().apply(PureOp::ToString, vec![exact], Types::BYTES)
            } else {
                exact
            };
            return crate::arrays::returning(m, result, destination);
        }
        ("+" | "-" | "*" | "==" | "!=" | "===" | "eql?" | "<=>" | "<" | "<=" | ">" | ">=", [right])
            if owner == "Integer" && expr::types(right) == Some(Types::INT) => {}
        ("/" | "div" | "%", [Value::Integer(_)]) if owner == "Integer" => {}
        _ => return Ok(None),
    }
    let mut operands = vec![receiver.clone()];
    operands.extend_from_slice(args);
    let parsed = {
        let arena = m.expressions.borrow();
        operands.iter().filter_map(|value| {
            let source = source(&arena, value)?;
            Some(crate::numeric::byte_width(&arena, source).is_some_and(|width| width <= 18))
        }).collect::<Vec<_>>()
    };
    if parsed.is_empty() {
        return Ok(None);
    }
    if comparison.is_some()
        && (matches!(receiver, Value::Integer(_)) || matches!(args, [Value::Integer(_)]))
        && parsed.contains(&false)
    {
        // Unbounded decimal-versus-constant comparisons use saturation.
        return Ok(None);
    }
    verify(m, owner, name, implicit)?;
    if let ControlFlow::Break(step) = exact_values(m, &mut operands)? {
        return Ok(Some(step));
    }
    if let Some(op) = comparison {
        if matches!(name, "!=" | "===") {
            verify(m, "Integer", "==", false)?;
        }
        if let [left, right] = operands.as_slice() {
            if let Some(result) = crate::integer_limits::compare_on_path(m, op, left, right) {
                return crate::arrays::returning(m, Value::Bool(result != (name == "!=")), destination);
            }
        }
        let result = {
            let mut arena = m.expressions.borrow_mut();
            let result = arena.apply(op, operands, Types::BOOL);
            if name == "!=" {
                arena.apply(PureOp::Not, vec![result], Types::BOOL)
            } else {
                result
            }
        };
        return crate::arrays::returning(m, result, destination);
    }
    let receiver = operands.remove(0);
    m.call(
        receiver,
        name,
        operands,
        Value::Nil,
        implicit,
        vec![],
        destination,
    )
    .map(Some)
}
