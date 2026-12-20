//! Array positions, independent of the representation of each element.
//! A successful subscript is in [-length, length). Only the negative
//! half wraps. Thus two different valid indices alias iff their distance
//! equals the array length, even when they straddle zero.
use super::*;
use crate::integer_limits::MEMORY_LIMIT;

pub(in crate::arrays) fn cursor(m: &Machine, parameter: ExprId, rows: &Value) -> Value {
    let Value::Dynamic { id: array, .. } = *rows else { unreachable!("object Array snapshot") };
    m.expressions.borrow_mut().intern(Expr::IterationIndex { parameter, array }, Types::INT)
}

fn length(m: &Machine, rows: &Value) -> Value {
    operation(m, PureOp::ByteSize, vec![rows.clone()], Types::INT)
}

// Recognize offsets from one base without assuming a sign for the base.
pub(in crate::arrays) fn offset<'a>(arena: &'a expr::Expressions, mut index: &'a Value) -> (&'a Value, i128) {
    let mut delta = 0_i128;
    while let Value::Dynamic { id, .. } = index {
        let Expr::Apply { op, args } = &arena.nodes[id.0 as usize] else { break };
        match (op, args.as_slice()) {
            (PureOp::BoundedInteger { .. }, [inner]) => index = inner,
            (PureOp::Add | PureOp::Subtract, [base, constant]) => {
                let Ok(n) = constant.small() else { break };
                delta += if *op == PureOp::Add { n as i128 } else { -(n as i128) };
                index = base;
            }
            _ => break,
        }
    }
    (index, delta)
}

fn sign(arena: &expr::Expressions, index: &Value) -> Option<bool> {
    let (lo, hi) = arena.integer_interval(index, 64)?;
    if lo >= 0 { Some(false) } else if hi < 0 { Some(true) } else { None }
}

// Called only for indices proven present. The selected result is always
// nonnegative and below the length of this exact snapshot.
pub(in crate::arrays) fn normalized(m: &Machine, rows: &Value, index: &Value) -> Value {
    let negative = sign(&m.expressions.borrow(), index);
    if negative == Some(false) { return index.clone(); }
    let bounded = operation(m, PureOp::BoundedInteger { low: -MEMORY_LIMIT as i64, high: MEMORY_LIMIT as i64 - 1 },
        vec![index.clone()], Types::INT);
    let wrapped = operation(m, PureOp::Add, vec![length(m, rows), bounded], Types::INT);
    if negative == Some(true) { return wrapped; }
    let test = operation(m, PureOp::Less, vec![index.clone(), Value::int(0)], Types::BOOL);
    m.expressions.borrow_mut().select(test, wrapped, index.clone()).expect("two integer positions")
}

// Ruby predicates discard path-local type refinements. Positions are
// integers by construction, so preserve the operand types for lowering.
fn equal(m: &Machine, left: Value, right: Value) -> Value {
    m.expressions.borrow_mut().intern(Expr::Apply {
        op: PureOp::Equal, args: vec![left, right],
    }, Types::BOOL)
}

// Fuse a prior edit into the consumer as "if i == target". For a
// successful read rows[i + d] and an edited position p in [0, n), the
// only possible iterations are p - d and p - d - n. At most one is in
// [0, n). Subtract n at most once: Ruby negative indices wrap only once.
// The resulting target depends on the edit and the length, not the loop.
fn iteration_match(m: &Machine, rows: &Value, key: &Value, index: &Value) -> Option<Value> {
    let (cursor, delta) = {
        let arena = m.expressions.borrow();
        let (base, delta) = offset(&arena, index);
        let Value::Dynamic { id, .. } = base else { return None };
        let Expr::IterationIndex { array, parameter } = arena.nodes[id.0 as usize] else { return None };
        if !matches!(rows, Value::Dynamic { id, .. } if *id == array) { return None; }
        // An expression created in the callback can rely on a guard in
        // that iteration. Only move keys available before the loop.
        if matches!(key, Value::Dynamic { id, .. } if id.0 >= parameter.0) { return None; }
        (base.clone(), delta)
    };
    if !(-2 * MEMORY_LIMIT..MEMORY_LIMIT).contains(&delta) { return Some(Value::Bool(false)); }
    let position = normalized(m, rows, key);
    if delta == 0 { return Some(equal(m, cursor, position)); }
    let target = if let Ok(p) = position.small() {
        let target = i128::from(p) - delta;
        if !(0..2 * MEMORY_LIMIT).contains(&target) { return Some(Value::Bool(false)); }
        Value::int(target as i64)
    } else {
        let position = operation(m, PureOp::BoundedInteger { low: 0, high: MEMORY_LIMIT as i64 - 1 },
            vec![position], Types::INT);
        operation(m, PureOp::Subtract, vec![position, Value::int(delta as i64)], Types::INT)
    };
    let target = if delta < 0 {
        let n = length(m, rows);
        let positive = operation(m, PureOp::Less, vec![target.clone(), n.clone()], Types::BOOL);
        let wrapped = operation(m, PureOp::Subtract, vec![target.clone(), n], Types::INT);
        m.expressions.borrow_mut().select(positive, target, wrapped).ok()?
    } else { target };
    Some(equal(m, cursor, target))
}

pub(in crate::arrays) fn same(m: &Machine, rows: &Value, left: &Value, right: &Value) -> Value {
    if left == right { return Value::Bool(true); }
    let distance = {
        let arena = m.expressions.borrow();
        let (a, i) = offset(&arena, left);
        let (b, j) = offset(&arena, right);
        if a == b { Some(i.abs_diff(j)) }
        else if let (Ok(a), Ok(b)) = (a.small(), b.small()) {
            Some((i + a as i128).abs_diff(j + b as i128))
        } else { None }
    };
    if let Some(distance) = distance {
        if distance == 0 { return Value::Bool(true); }
        let (a, b) = {
            let arena = m.expressions.borrow();
            (sign(&arena, left), sign(&arena, right))
        };
        if a.is_some() && a == b || distance > MEMORY_LIMIT as u128 { return Value::Bool(false); }
        return equal(m, length(m, rows), Value::int(distance as i64));
    }
    if let Some(test) = iteration_match(m, rows, left, right) { return test; }
    equal(m, normalized(m, rows, left), normalized(m, rows, right))
}

pub(super) fn matches(m: &Machine, rows: &Value, parameter: ExprId, key: &Value) -> Value {
    equal(m, cursor(m, parameter, rows), normalized(m, rows, key))
}

fn required_length(index: i64) -> u64 {
    index.unsigned_abs() + u64::from(index >= 0)
}

// Successful indices form one contiguous interval. Reuse previous
// presence tests for the same snapshot, including adjacent dynamic reads.
pub(in crate::arrays) fn out_of_bounds(m: &Machine, rows: &Value, index: &Value) -> Option<bool> {
    let arena = m.expressions.borrow();
    let (base, delta) = offset(&arena, index);
    if let Value::Dynamic { id, .. } = base {
        if let Expr::IterationIndex { array, .. } = arena.nodes[id.0 as usize] {
            if matches!(rows, Value::Dynamic { id, .. } if *id == array) && matches!(delta, -1 | 0) {
                return Some(false);
            }
        }
    }
    let mut first = i128::MAX;
    let mut last = i128::MIN;
    let mut below = i128::MIN;
    let mut above = i128::MAX;
    for (test, truth) in m.state.assumptions.iter() {
        let (Value::Dynamic { id, .. }, Value::Bool(missing)) = (test, truth) else { continue };
        let Expr::Apply { op: PureOp::IsNil, args } = &arena.nodes[id.0 as usize] else { continue };
        let Value::Dynamic { id, .. } = args[0] else { continue };
        let Expr::Apply { op: PureOp::ArrayAt, args } = &arena.nodes[id.0 as usize] else { continue };
        let [array, other] = args.as_slice() else { continue };
        if rows != array { continue; }
        if let (Ok(i), Ok(j)) = (index.small(), other.small()) {
            let (need, threshold) = (required_length(i), required_length(j));
            if (*missing && threshold <= need) || (!*missing && threshold >= need) { return Some(*missing); }
        }
        let (origin, d) = offset(&arena, other);
        if base != origin { continue; }
        if d == delta { return Some(*missing); }
        if !*missing {
            first = first.min(d);
            last = last.max(d);
        } else if d < delta {
            below = below.max(d);
        } else {
            above = above.min(d);
        }
    }
    if first <= delta && delta <= last { return Some(false); }
    if first < below || last > above { return Some(true); }
    None
}
