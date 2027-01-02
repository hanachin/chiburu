//! One conservative integer interval proof shared by analysis and Wasm lowering.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Expr, Expressions, PureOp, Types},
    host::Scalar,
    ids::ExprId,
    machine::{Call, Completion, Machine, Step},
    value::Value,
};
use num_traits::{Signed, ToPrimitive, Zero};
use std::collections::HashMap;

type Interval = (i128, i128);
pub(crate) const MEMORY_LIMIT: i128 = 1 << 26;
pub(crate) const MINIMUM: i128 = -(1 << 60);
pub(crate) const MAXIMUM: i128 = (1 << 60) - 1;
pub(crate) const FINITE_LIMIT: usize = 6;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(crate) enum IntegerDomain {
    Range(i64, i64),
    // Sorted distinct choices, padded with copies of the last choice.
    Finite([i64; FINITE_LIMIT]),
}

impl IntegerDomain {
    fn singleton(value: i64) -> Self {
        Self::Finite([value; FINITE_LIMIT])
    }

    pub(crate) fn annotate(self, arena: &mut Expressions, value: Value, types: Types) -> Value {
        let (low, high) = self.bounds();
        if low == high && types == Types::INT { return Value::int(low); }
        let op = match self {
            Self::Range(low, high) => PureOp::BoundedInteger { low, high },
            Self::Finite(values) => PureOp::KnownIntegers(values),
        };
        arena.apply(op, vec![value], types)
    }

    pub(crate) fn bounds(self) -> (i64, i64) {
        match self {
            Self::Range(low, high) => (low, high),
            Self::Finite(values) => (values[0], values[values.len() - 1]),
        }
    }

    pub(crate) fn union(self, other: Self) -> Self {
        if let (Self::Finite(left), Self::Finite(right)) = (self, other) {
            let mut merged = [0; FINITE_LIMIT * 2];
            merged[..FINITE_LIMIT].copy_from_slice(&left);
            merged[FINITE_LIMIT..].copy_from_slice(&right);
            merged.sort_unstable();
            let mut values = [merged[0]; FINITE_LIMIT];
            let mut count = 1;
            for value in merged.into_iter().skip(1) {
                if value == values[count - 1] {
                    continue;
                }
                if count == values.len() {
                    return Self::Range(merged[0], merged[merged.len() - 1]);
                }
                values[count] = value;
                count += 1;
            }
            values[count..].fill(merged[merged.len() - 1]);
            return Self::Finite(values);
        }
        let (a, b) = self.bounds();
        let (c, d) = other.bounds();
        Self::Range(a.min(c), b.max(d))
    }
}

fn int61((low, high): Interval) -> bool {
    MINIMUM <= low && high <= MAXIMUM
}

fn arithmetic_bounds(op: PureOp, (low, high): Interval, (a, b): Interval) -> Option<Interval> {
    Some(match op {
        PureOp::Add => (low.checked_add(a)?, high.checked_add(b)?),
        PureOp::Subtract => (low.checked_sub(b)?, high.checked_sub(a)?),
        // Sign extension commutes with XOR. Preserve the byte bound of
        // getbyte operands when the result feeds another byte operation.
        PureOp::BitXor if low >= 0 && high <= 255 && a >= 0 && b <= 255 => (0, 255),
        PureOp::BitXor if int61((low, high)) && int61((a, b)) => (MINIMUM, MAXIMUM),
        PureOp::Multiply => {
            let products = [
                low.checked_mul(a)?,
                low.checked_mul(b)?,
                high.checked_mul(a)?,
                high.checked_mul(b)?,
            ];
            (*products.iter().min()?, *products.iter().max()?)
        }
        PureOp::Absolute => {
            let (a, b) = (low.checked_abs()?, high.checked_abs()?);
            (if low <= 0 && 0 <= high { 0 } else { a.min(b) }, a.max(b))
        }
        PureOp::Divide if a == b && a != 0 => {
            let floor = |value: i128| {
                let q = value.checked_div(a)?;
                let r = value.checked_rem(a)?;
                Some(q - i128::from(r != 0 && (value < 0) != (a < 0)))
            };
            let (a, b) = (floor(low)?, floor(high)?);
            (a.min(b), a.max(b))
        }
        PureOp::Modulo if a == b && a != 0 => {
            if a > 0 {
                (0, a - 1)
            } else {
                (a + 1, 0)
            }
        }
        _ => return None,
    })
}

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if expr::types(receiver) != Some(Types::INT) {
        return Ok(None);
    }
    match (name, args) {
        ("to_s", [Value::Integer(_)]) if matches!(receiver, Value::Integer(_)) => {
            verify(m, "Integer", name, implicit)?;
            return native_to_s(m, receiver, args, destination).map(Some);
        }
        ("odd?" | "even?", []) if matches!(receiver, Value::Dynamic { .. }) => {
            return canonical_call(m, "Integer", receiver, name, args, &Value::Nil, implicit, destination);
        }
        ("divmod", [Value::Integer(_)]) => {
            return canonical_call(m, "Numeric", receiver, name, args, &Value::Nil, implicit, destination);
        }
        ("<=>" | "eql?", [right]) if expr::types(right) == Some(Types::INT) => {
            verify(m, "Integer", name, implicit)?;
            let value = if let (Value::Integer(left), Value::Integer(right)) = (receiver, right) {
                if name == "eql?" { Value::Bool(left == right) }
                else { Value::int(left.cmp(right) as i64) }
            } else {
                let mut arena = m.expressions.borrow_mut();
                let operands = vec![receiver.clone(), right.clone()];
                if name == "eql?" {
                    arena.apply(PureOp::Equal, operands, Types::BOOL)
                } else {
                    let less = arena.apply(PureOp::Less, operands.clone(), Types::BOOL);
                    let greater = arena.apply(PureOp::Greater, operands, Types::BOOL);
                    let nonnegative = arena.select(greater, Value::int(1), Value::int(0))?;
                    arena.select(less, Value::int(-1), nonnegative)?
                }
            };
            return crate::arrays::returning(m, value, destination);
        }
        ("eql?", [right]) if !expr::types(right).is_some_and(|types| types.contains(Types::INT))
            && m.world.owner(right, &m.state)? != "Integer" => {
            verify(m, "Integer", name, implicit)?;
            return crate::arrays::returning(m, Value::Bool(false), destination);
        }
        ("ceil" | "floor" | "round" | "truncate", []) => {
            verify(m, "Integer", name, implicit)?;
            return crate::arrays::returning(m, receiver.clone(), destination);
        }
        ("finite?", []) => {
            verify(m, "Integer", name, implicit)?;
            return crate::arrays::returning(m, Value::Bool(true), destination);
        }
        ("succ" | "next", []) => {
            verify(m, "Integer", name, implicit)?;
            verify(m, "Integer", "+", false)?;
            return m.call(receiver.clone(), "+", vec![Value::int(1)], Value::Nil,
                          false, vec![], destination).map(Some);
        }
        ("zero?", []) => {
            verify(m, "Integer", name, implicit)?;
            verify(m, "Integer", "==", false)?;
            return m.call(
                receiver.clone(), "==", vec![Value::int(0)], Value::Nil, false, vec![], destination,
            ).map(Some);
        }
        ("freeze" | "frozen?", []) => {
            verify(m, "Integer", name, implicit)?;
            let value = if name == "freeze" { receiver.clone() } else { Value::Bool(true) };
            return crate::arrays::returning(m, value, destination);
        }
        ("==" | "===" | "!=", [Value::Nil | Value::Bool(_)]) => {
            verify(m, "Integer", name, implicit)?;
            if name != "==" {
                verify(m, "Integer", "==", false)?;
            }
            return crate::arrays::returning(m, Value::Bool(name == "!="), destination);
        }
        ("inspect", []) if matches!(receiver, Value::Dynamic { .. }) => {
            let arena = m.expressions.borrow();
            if !arena.integer_interval(receiver, 64).is_some_and(int61) {
                return Ok(None);
            }
            drop(arena);
            verify(m, "Integer", name, implicit)?;
            let result = m.expressions.borrow_mut().apply(PureOp::ToString, vec![receiver.clone()], Types::BYTES);
            return crate::arrays::returning(m, result, destination);
        }
        ("==" | "===" | "!=" | "<" | "<=" | ">" | ">=", [right])
            if expr::types(right) == Some(Types::INT) && !m.state.assumptions.is_empty() =>
        {
            let (op, inverse) = relation(name).expect("Integer relation");
            if let Some(result) = compare_on_path(m, op, receiver, right) {
                verify(m, "Integer", name, implicit)?;
                if matches!(name, "===" | "!=") {
                    verify(m, "Integer", "==", false)?;
                }
                return crate::arrays::returning(m, Value::Bool(result != inverse), destination);
            }
        }
        _ => {}
    }
    let zero;
    let modulus;
    let (op, left, right) = match (name, args) {
        // A short unpack, a missing array index, etc. may yield nil.
        // Re-dispatch on each branch so Ruby coercion and rescue still apply.
        ("+" | "-" | "*" | "^" | "/" | "%" | "<" | "<=" | ">" | ">=", [right])
            if expr::types(right) == Some(Types::INT.union(Types::NIL)) =>
        {
            return Ok(Some(Step::Refine { value: right.clone(), nil_test: true }));
        }
        ("+", [right]) => (PureOp::Add, receiver, right),
        ("-", [right]) => (PureOp::Subtract, receiver, right),
        ("*", [right]) => (PureOp::Multiply, receiver, right),
        ("^", [Value::Nil]) if !crate::reflection::presence(&m.world, "NilClass", "coerce")?.0 => {
            verify(m, "Integer", name, implicit)?;
            return Err(Failure::Ruby(error("TypeError", "nil can't be coerced into Integer")));
        }
        ("^", [right]) if expr::types(right) == Some(Types::INT) => (PureOp::BitXor, receiver, right),
        ("/" | "div", [right @ Value::Integer(_)]) => (PureOp::Divide, receiver, right),
        ("%", [right @ Value::Integer(_)]) => (PureOp::Modulo, receiver, right),
        // Masking the low k bits is Euclidean remainder modulo 2**k,
        // including for negative receivers. Verify & at the call site.
        ("&", [Value::Integer(mask)]) if matches!(receiver, Value::Dynamic { .. }) => {
            let Some(divisor) = mask.to_u64().and_then(|n| n.checked_add(1))
                .filter(|n| n.is_power_of_two() && i128::from(*n) <= MAXIMUM)
            else { return Ok(None) };
            modulus = Value::int(divisor as i64);
            (PureOp::Modulo, receiver, &modulus)
        }
        ("abs" | "-@", []) => {
            zero = Value::int(0);
            if name == "abs" {
                (PureOp::Absolute, receiver, &zero)
            } else {
                (PureOp::Subtract, &zero, receiver)
            }
        }
        _ => return Ok(None),
    };
    if ![left, right]
        .iter()
        .any(|v| matches!(v, Value::Dynamic { .. }))
    {
        let (Value::Integer(left), Value::Integer(right)) = (left, right) else {
            return Ok(None);
        };
        let value = match name {
            "abs" => left.abs(),
            "^" => left ^ right,
            "-@" => -right,
            "/" | "div" | "%" if right.is_zero() => {
                verify_operation(m, name, implicit)?;
                return Err(Failure::Ruby(error("ZeroDivisionError", "divided by 0")));
            }
            "div" => crate::value::floor_div(left, right).map_err(Failure::Ruby)?,
            _ => return Ok(None),
        };
        verify_operation(m, name, implicit)?;
        return crate::arrays::returning(m, Value::Integer(value), destination);
    }
    let (a, b, original_a, original_b) = {
        let arena = m.expressions.borrow();
        let Some(a) = arena.integer_interval(left, 64) else {
            return Ok(None);
        };
        let Some(b) = arena.integer_interval(right, 64) else {
            return Ok(None);
        };
        (narrow(m, &arena, left, a), narrow(m, &arena, right, b), a, b)
    };
    if !int61(a) || !int61(b) {
        return Ok(None);
    }
    verify_operation(m, name, implicit)?;
    if matches!(op, PureOp::Divide | PureOp::Modulo) && b == (0, 0) {
        return Err(Failure::Ruby(error("ZeroDivisionError", "divided by 0")));
    }
    let (low, high) = arithmetic_bounds(op, a, b).ok_or("int61 arithmetic bounds")?;
    if high < MINIMUM || low > MAXIMUM {
        return Err(Failure::Ruby(range_error()));
    }
    let operand = |arena: &mut Expressions, value: &Value, interval: Interval, original: Interval| {
        if interval == original {
            return value.clone();
        }
        let (low, high) = interval;
        arena.apply(
            PureOp::BoundedInteger { low: low as i64, high: high as i64 },
            vec![value.clone()],
            Types::INT,
        )
    };
    let mut arena = m.expressions.borrow_mut();
    let left = operand(&mut arena, left, a, original_a);
    let right = operand(&mut arena, right, b, original_b);
    let operands = vec![left, right];
    if int61((low, high)) {
        let value = arena.apply(op, operands, Types::INT);
        drop(arena);
        return crate::arrays::returning(m, value, destination);
    }
    let (raw, test) = if op == PureOp::Multiply {
        let test = arena.apply(PureOp::Int61ProductFits, operands.clone(), Types::BOOL);
        (
            arena.apply(PureOp::GuardedMultiply, operands, Types::INT),
            test,
        )
    } else {
        let raw = arena.apply(op, operands, Types::INT);
        let test = arena.apply(PureOp::Int61Fits, vec![raw.clone()], Types::BOOL);
        (raw, test)
    };
    let result = arena.apply(
        PureOp::BoundedInteger {
            low: low.max(MINIMUM) as i64,
            high: high.min(MAXIMUM) as i64,
        },
        vec![raw],
        Types::INT,
    );
    Ok(Some(Step::Checked {
        success_alias: None,
        test,
        result,
        failure: Completion::Raise(range_error()),
        destination,
    }))
}

pub(crate) fn native_to_s(m: &mut Machine, receiver: &Value, args: &[Value], destination: usize) -> Result<Step, Failure> {
    let base = match args {
        [] => 10,
        [base] => base.small().ok().filter(|base| (2..=36).contains(base))
            .ok_or_else(|| Failure::Ruby(Value::error("ArgumentError")))? as u32,
        _ => return Err(crate::exceptions::wrong_arguments(args.len(), "0..1")),
    };
    let value = match receiver {
        Value::Integer(number) => {
            let text = number.to_str_radix(base);
            m.expressions.borrow_mut().fresh_copy(Value::text(&text))
        }
        _ if base == 10 && expr::types(receiver) == Some(Types::INT) =>
            m.expressions.borrow_mut().apply(PureOp::ToString, vec![receiver.clone()], Types::BYTES),
        _ => return Err("native Integer display needs a source-known radix and integer representation".into()),
    };
    crate::arrays::returning(m, value, destination)?.ok_or("native Integer display continuation".into())
}

pub(crate) fn iterate(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if !matches!(block, Value::Block { .. }) {
        return Ok(None);
    }
    let Ok(start) = receiver.small() else { return Ok(None) };
    // The captured body runs through the normal block and loop analysis.
    let within_budget = match (name, args) {
        ("times", []) => start <= 4096,
        ("upto", [limit]) => limit.small().is_ok_and(|limit| limit.saturating_sub(start) <= 255),
        ("downto", [limit]) => limit.small().is_ok_and(|limit| start.saturating_sub(limit) <= 255),
        _ => false,
    };
    if !within_budget {
        return Ok(None);
    }
    canonical_call(m, "Integer", receiver, name, args, block, implicit, destination)
}

fn canonical_call(
    m: &mut Machine,
    owner: &str,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let entry = format!("{owner}#{name}");
    let Some(rid) = m.world.snapshot["core_methods"][&entry].as_u64() else { return Ok(None) };
    verify(m, "Integer", name, implicit)?;
    Ok(Some(Step::Call(Call {
        rid, receiver: receiver.clone(), args: args.to_vec(), block: block.clone(),
        closure: Value::Nil, entry: Some(entry), keywords: vec![], destination,
    })))
}

fn relation(name: &str) -> Option<(PureOp, bool)> {
    Some(match name {
        "==" | "===" => (PureOp::Equal, false),
        "!=" => (PureOp::Equal, true),
        "<" => (PureOp::Less, false),
        "<=" => (PureOp::LessEqual, false),
        ">" => (PureOp::Greater, false),
        ">=" => (PureOp::GreaterEqual, false),
        _ => return None,
    })
}

fn state_interval(m: &Machine, arena: &Expressions, value: &Value) -> Option<Interval> {
    Some(narrow(m, arena, value, arena.integer_interval(value, 64)?))
}

// Bounds for a carried loop value include the conditions taken on that edge.
pub(crate) fn loop_interval(m: &Machine, value: &Value) -> Option<(i64, i64)> {
    fn bounds(
        m: &Machine, arena: &Expressions, value: &Value,
        assumptions: &crate::state::SharedValues, depth: usize, fuel: &mut usize,
    ) -> Option<Interval> {
        if depth > 0 && *fuel > 0 {
            *fuel -= 1;
            if let Value::Dynamic { id, types: Types::INT } = value {
                let result = match arena.nodes.get(id.0 as usize)? {
                    Expr::Apply { op: op @ (PureOp::Add | PureOp::Subtract | PureOp::Multiply), args } => {
                        let left = bounds(m, arena, &args[0], assumptions, depth - 1, fuel)?;
                        let right = bounds(m, arena, &args[1], assumptions, depth - 1, fuel)?;
                        arithmetic_bounds(*op, left, right)?
                    }
                    // A local join can fold a guarded update into a select
                    // before the loop sees the backedge. Restore the guard
                    // only while bounding that arm, then take the union.
                    Expr::Select { test, yes, no } if expr::types(yes) == Some(Types::INT)
                        && expr::types(no) == Some(Types::INT) => {
                        let mut branch = assumptions.clone();
                        branch.insert((**test).clone(), Value::Bool(true));
                        let (a, b) = bounds(m, arena, yes, &branch, depth - 1, fuel)?;
                        branch.insert((**test).clone(), Value::Bool(false));
                        let (c, d) = bounds(m, arena, no, &branch, depth - 1, fuel)?;
                        (a.min(c), b.max(d))
                    }
                    _ => arena.integer_interval(value, 64)?,
                };
                return Some(narrow_under(m, arena, value, result, assumptions));
            }
        }
        Some(narrow_under(m, arena, value, arena.integer_interval(value, 64)?, assumptions))
    }
    let range = bounds(m, &m.expressions.borrow(), value, &m.state.assumptions, 16, &mut 128)?;
    int61(range).then_some((range.0 as i64, range.1 as i64))
}

pub(crate) fn compare_on_path(m: &Machine, op: PureOp, left: &Value, right: &Value) -> Option<bool> {
    if m.state.assumptions.is_empty() {
        return None;
    }
    let arena = m.expressions.borrow();
    compare(op, state_interval(m, &arena, left)?, state_interval(m, &arena, right)?)
}

fn narrow(m: &Machine, arena: &Expressions, value: &Value, interval: Interval) -> Interval {
    narrow_under(m, arena, value, interval, &m.state.assumptions)
}

fn narrow_under(
    m: &Machine, arena: &Expressions, value: &Value, interval: Interval,
    assumptions: &crate::state::SharedValues,
) -> Interval {
    let Value::Dynamic { id: value, .. } = value else { return interval };
    let (mut low, mut high) = interval;
    for (test, outcome) in assumptions.iter() {
        let (Value::Dynamic { id, .. }, Value::Bool(truth)) = (test, outcome) else { continue };
        let Some(Expr::Apply { op, args }) = arena.nodes.get(id.0 as usize) else { continue };
        let (op, other) = match args.as_slice() {
            [Value::Dynamic { id, .. }, other] if id == value => (*op, other),
            [other, Value::Dynamic { id, .. }] if id == value => {
                (match op {
                    PureOp::Less => PureOp::Greater,
                    PureOp::LessEqual => PureOp::GreaterEqual,
                    PureOp::Greater => PureOp::Less,
                    PureOp::GreaterEqual => PureOp::LessEqual,
                    op => *op,
                }, other)
            }
            _ => continue,
        };
        // A loop bound such as i < path.bytesize is dynamic, but its
        // range is independent of this edge. Do not recursively assume
        // comparisons about the other operand when deriving its bounds.
        let (min, max) = match other {
            Value::Integer(n) => {
                let Some(n) = n.to_i128() else { continue };
                (n, n)
            }
            Value::Dynamic { types: Types::INT, .. } if m.source_loop.is_some() => {
                let Some(bounds) = arena.integer_interval(other, 64) else { continue };
                bounds
            }
            _ => continue,
        };
        match (op, truth) {
            (PureOp::Less, true) | (PureOp::GreaterEqual, false) =>
                high = high.min(max.saturating_sub(1)),
            (PureOp::LessEqual, true) | (PureOp::Greater, false) => high = high.min(max),
            (PureOp::Greater, true) | (PureOp::LessEqual, false) =>
                low = low.max(min.saturating_add(1)),
            (PureOp::GreaterEqual, true) | (PureOp::Less, false) => low = low.max(min),
            (PureOp::Equal, true) => {
                low = low.max(min);
                high = high.min(max);
            }
            _ => {}
        }
    }
    if low <= high { (low, high) } else { interval }
}

fn compare(op: PureOp, a: Interval, b: Interval) -> Option<bool> {
    let (yes, no) = match op {
        PureOp::Equal => (a.0 == a.1 && a == b, a.1 < b.0 || b.1 < a.0),
        PureOp::Less => (a.1 < b.0, a.0 >= b.1),
        PureOp::LessEqual => (a.1 <= b.0, a.0 > b.1),
        PureOp::Greater => (a.0 > b.1, a.1 <= b.0),
        PureOp::GreaterEqual => (a.0 >= b.1, a.1 < b.0),
        _ => return None,
    };
    if yes { Some(true) } else { no.then_some(false) }
}

fn verify_operation(m: &mut Machine, name: &str, implicit: bool) -> Result<(), Failure> {
    verify(m, "Integer", name, implicit)?;
    for selector in match name {
        "abs" => &["<", "-@"][..],
        "div" => &["/", "floor"][..],
        _ => &[],
    } {
        verify(m, "Integer", selector, false)?;
    }
    Ok(())
}

pub(crate) fn range_error() -> Value {
    error("RangeError", "integer outside int61 range")
}

fn error(class: &str, text: &str) -> Value {
    Value::Error {
        class: class.into(),
        message: Box::new(Value::text(text)),
        identity: Box::new(Value::Nil),
        backtrace: Box::new(Value::Nil),
        cause: Box::new(Value::Nil),
        cause_explicit: false,
    }
}

pub(crate) struct MappedIntegerSum {
    pub(crate) item: (i64, i64),
    pub(crate) total: (i64, i64),
}

impl Expressions {
    pub(crate) fn binding_integer_domain(&self, value: &Value) -> Option<IntegerDomain> {
        let present;
        let value = if let Value::Dynamic { id, types } = value {
            if !types.contains(Types::INT) || !types.subset(Types::INT.union(Types::NIL)) {
                return None;
            }
            present = Value::Dynamic { id: *id, types: Types::INT };
            &present
        } else {
            value
        };
        let (low, high) = self.integer_interval(value, 64)?;
        if !int61((low, high)) {
            return None;
        }
        if low == high {
            return Some(IntegerDomain::singleton(low as i64));
        }
        Some(self.finite_integer_choices(value, &mut 16)
            .unwrap_or(IntegerDomain::Range(low as i64, high as i64)))
    }

    fn finite_integer_choices(&self, value: &Value, fuel: &mut usize) -> Option<IntegerDomain> {
        *fuel = fuel.checked_sub(1)?;
        if let Value::Integer(value) = value {
            let value = value.to_i64()?;
            return Some(IntegerDomain::singleton(value));
        }
        let Value::Dynamic { id, types } = value else {
            return None;
        };
        if *types != Types::INT && *types != Types::INT.union(Types::NIL) {
            return None;
        }
        match self.nodes.get(id.0 as usize)? {
            Expr::Apply { op: PureOp::KnownIntegers(values), .. } => {
                Some(IntegerDomain::Finite(*values))
            }
            Expr::Apply { op: PureOp::BoundedInteger { low, high }, .. } if low == high =>
                Some(IntegerDomain::singleton(*low)),
            Expr::Snapshot { value, .. } => self.finite_integer_choices(value, fuel),
            Expr::Select { yes, no, .. } => {
                let (left, right) = if *yes == Value::Nil { (no, yes) } else { (yes, no) };
                let domain = self.finite_integer_choices(left, fuel)?;
                if *right == Value::Nil {
                    Some(domain)
                } else {
                    Some(domain.union(self.finite_integer_choices(right, fuel)?))
                }
            }
            _ => None,
        }
    }

    /// Bound every partial sum, including intermediate writes within a single
    /// iteration. Only follow additive chains rooted at the accumulator.
    fn fold_delta(
        &self, accumulator: ExprId, body: &Value, steps: &mut Vec<ExprId>,
    ) -> Option<Interval> {
        fn delta(
            arena: &Expressions, value: &Value, accumulator: ExprId,
            steps: &mut Vec<ExprId>, budget: &mut usize,
        ) -> Option<Interval> {
            *budget = budget.checked_sub(1)?;
            let Value::Dynamic { id, types: Types::INT } = value else { return None };
            if *id == accumulator {
                return Some((0, 0));
            }
            let range = match &arena.nodes[id.0 as usize] {
                Expr::Apply { op: op @ (PureOp::Add | PureOp::Subtract), args } => {
                    let a = delta(arena, &args[0], accumulator, steps, budget)?;
                    let b = arena.integer_interval(&args[1], 64)?;
                    let (lo, hi) = arithmetic_bounds(*op, a, b)?;
                    (a.0.min(lo), a.1.max(hi))
                }
                Expr::Select { yes, no, .. } => {
                    let a = delta(arena, yes, accumulator, steps, budget)?;
                    let b = delta(arena, no, accumulator, steps, budget)?;
                    (a.0.min(b.0), a.1.max(b.1))
                }
                _ => return None,
            };
            steps.push(*id);
            Some(range)
        }

        delta(self, body, accumulator, steps, &mut 64)
    }

    // Any exit can feed another iteration. An assignment independent of
    // the accumulator establishes another possible starting interval.
    pub(crate) fn ordered_integer(
        &self, initial: &Value, accumulator: ExprId, outputs: &[Value],
    ) -> Option<PureOp> {
        let (mut a, mut b) = self.integer_interval(initial, 64)?;
        let (mut lo, mut hi) = (0, 0);
        for output in outputs {
            if let Some((l, h)) = self.fold_delta(accumulator, output, &mut vec![]) {
                lo = lo.min(l);
                hi = hi.max(h);
            } else {
                let (l, h) = self.integer_interval(output, 64)?;
                a = a.min(l);
                b = b.max(h);
            }
        }
        Self::fold_range((a, b), (lo, hi))
    }

    fn fold_range((a, b): Interval, (lo, hi): Interval) -> Option<PureOp> {
        // Each dense array item occupies at least one byte.
        let low = a.checked_add(lo.checked_mul(MEMORY_LIMIT)?)?;
        let high = b.checked_add(hi.checked_mul(MEMORY_LIMIT)?)?;
        if !int61((low, high)) {
            return None;
        }
        Some(PureOp::BoundedInteger { low: low as i64, high: high as i64 })
    }

    pub(crate) fn bounded_fold(
        &mut self, initial: &Value, accumulator: ExprId, body: &Value,
    ) -> Option<(Value, PureOp)> {
        let mut steps = vec![];
        let bound = Self::fold_range(self.integer_interval(initial, 64)?,
            self.fold_delta(accumulator, body, &mut steps)?)?;
        let carried = Value::Dynamic { id: accumulator, types: Types::INT };
        let mut rewritten = HashMap::from([(carried.clone(), self.apply(bound, vec![carried], Types::INT))]);
        for id in steps {
            let next = match self.nodes[id.0 as usize].clone() {
                Expr::Apply { op, mut args } => {
                    args[0] = rewritten[&args[0]].clone();
                    self.apply(op, args, Types::INT)
                }
                Expr::Select { test, yes, no } =>
                    self.select((*test).clone(), rewritten[&yes].clone(), rewritten[&no].clone()).ok()?,
                _ => unreachable!(),
            };
            rewritten.insert(Value::Dynamic { id, types: Types::INT }, next);
        }
        Some((rewritten.remove(body)?, bound))
    }

    // A materialized map retains the item proof through snapshots. A
    // change of contents (including shared storage) stops the search.
    pub(crate) fn mapped_integer_item_bounds(&self, array: &Value) -> Option<(i64, i64)> {
        let mut mapped = array;
        let body = loop {
            let Value::Dynamic { id, .. } = mapped else { return None };
            match self.nodes.get(id.0 as usize)? {
                Expr::Snapshot { value, .. } => mapped = value,
                Expr::ScanOutput { scan, part: crate::expr::ScanPart::Column { .. } } => {
                    let id = self.scan_source(scan)?;
                    let Expr::Scan { bounds, .. } = &self.nodes[id.0 as usize] else { return None };
                    return *bounds;
                }
                Expr::Iterate { mode: crate::expr::Iteration::Map, body, .. } => break body,
                _ => return None,
            }
        };
        let (lo, hi) = self.integer_interval(body, 64)?;
        int61((lo, hi)).then_some((lo as i64, hi as i64))
    }

    pub(crate) fn mapped_integer_sum_bounds(&self, array: &Value, initial: &Value) -> Option<MappedIntegerSum> {
        let (start_low, start_high) = self.integer_interval(initial, 64)?;
        if !int61((start_low, start_high)) {
            return None;
        }
        // Each Array item occupies memory. The byte cap is a conservative
        // upper bound on the item count, including repeated String references.
        let item = self.mapped_integer_item_bounds(array)?;
        let (lo, hi) = (i128::from(item.0), i128::from(item.1));
        let low = start_low.checked_add(lo.min(0).checked_mul(MEMORY_LIMIT)?)?;
        let high = start_high.checked_add(hi.max(0).checked_mul(MEMORY_LIMIT)?)?;
        int61((low, high)).then_some(MappedIntegerSum {
            item,
            total: (low as i64, high as i64),
        })
    }

    pub(crate) fn compare_integers(&self, op: PureOp, left: &Value, right: &Value) -> Option<bool> {
        let arms = |value: &Value| {
            let Value::Dynamic { id, types: Types::INT } = value else { return None };
            let Expr::Select { yes, no, .. } = self.nodes.get(id.0 as usize)? else { return None };
            Some([yes, no])
        };
        let mut cache = HashMap::new();
        let a = self.interval(left, 64, &mut cache)?;
        let b = self.interval(right, 64, &mut cache)?;
        if let Some(truth) = compare(op, a, b) {
            return Some(truth);
        }
        if op == PureOp::Equal {
            for (value, needle) in [(left, b), (right, a)] {
                if needle.0 == needle.1 {
                    if let Some(IntegerDomain::Finite(values)) = self.finite_integer_choices(value, &mut 16) {
                        if values.iter().all(|&value| i128::from(value) != needle.0) {
                            return Some(false);
                        }
                    }
                }
            }
        }
        let mut pending = if let Some(choices) = arms(left) {
            choices.map(|choice| (choice, right)).to_vec()
        } else {
            arms(right)?.map(|choice| (left, choice)).to_vec()
        };
        let mut result = None;
        // Keep the existing fast interval proof and bound the extra work for
        // disjoint alternatives. Independent choices use the cross product.
        for _ in 0..16 {
            let Some((left, right)) = pending.pop() else { return result };
            let a = self.interval(left, 64, &mut cache)?;
            let b = self.interval(right, 64, &mut cache)?;
            if let Some(truth) = compare(op, a, b) {
                if result.is_some_and(|prior| prior != truth) {
                    return None;
                }
                result = Some(truth);
            } else if let Some(choices) = arms(left) {
                pending.extend(choices.map(|choice| (choice, right)));
            } else if let Some(choices) = arms(right) {
                pending.extend(choices.map(|choice| (left, choice)));
            } else {
                return None;
            }
        }
        pending.is_empty().then_some(result).flatten()
    }

    /// Use an enclosing choice to simplify a second comparison of its value.
    pub(crate) fn integer_branch_implication(&self, test: &Value, taken: bool, nested: &Value) -> Option<bool> {
        fn comparison<'a>(arena: &'a Expressions, test: &Value) -> Option<(PureOp, &'a Value, i128)> {
            let Value::Dynamic { id, .. } = test else { return None };
            let Expr::Apply { op, args } = arena.nodes.get(id.0 as usize)? else { return None };
            let [value, bound @ Value::Integer(_)] = args.as_slice() else { return None };
            if expr::types(value) != Some(Types::INT) {
                return None;
            }
            Some((*op, value, i128::from(bound.small().ok()?)))
        }
        let (op, value, bound) = comparison(self, test)?;
        let (other, subject, limit) = comparison(self, nested)?;
        if subject != value {
            return None;
        }
        let interval = match (op, taken) {
            (PureOp::Less, true) | (PureOp::GreaterEqual, false) => (i128::MIN, bound - 1),
            (PureOp::LessEqual, true) | (PureOp::Greater, false) => (i128::MIN, bound),
            (PureOp::Less, false) | (PureOp::GreaterEqual, true) => (bound, i128::MAX),
            (PureOp::LessEqual, false) | (PureOp::Greater, true) => (bound + 1, i128::MAX),
            _ => return None,
        };
        compare(other, interval, (limit, limit))
    }

    // A conditional value can use the exact operand on the equality
    // edge. The interval cache is local to that edge, even when the same
    // expression is also live in the caller or the other arm.
    pub(crate) fn integer_on_equality(&self, test: &Value, value: &Value) -> Option<Value> {
        let Value::Dynamic { id, types: Types::BOOL } = test else { return None };
        if !matches!(value, Value::Dynamic { types: Types::INT, .. }) { return None; }
        let Expr::Apply { op: PureOp::Equal, args } = self.nodes.get(id.0 as usize)? else { return None };
        let (id, n) = match args.as_slice() {
            [Value::Dynamic { id, .. }, Value::Integer(n)] |
            [Value::Integer(n), Value::Dynamic { id, .. }] => (*id, n.to_i128()?),
            _ => return None,
        };
        // Equal erases type tags. interval only consults this entry for
        // integer uses of the same expression ID.
        let (lo, hi) = self.interval(value, 16, &mut HashMap::from([(id, (n, n))]))?;
        (lo == hi && (MINIMUM..=MAXIMUM).contains(&lo)).then(|| Value::int(lo as i64))
    }

    pub(crate) fn integer_interval(&self, value: &Value, limit: usize) -> Option<Interval> {
        self.interval(value, limit, &mut HashMap::new())
    }

    fn interval(
        &self,
        value: &Value,
        depth: usize,
        cache: &mut HashMap<ExprId, Interval>,
    ) -> Option<Interval> {
        if let Value::Integer(n) = value {
            return n.to_i128().map(|n| (n, n));
        }
        let Value::Dynamic { id, types } = value else {
            return None;
        };
        if *types != crate::expr::Types::INT || depth == 0 {
            return None;
        }
        if let Some(interval) = cache.get(id) {
            return Some(*interval);
        }
        let interval = self.expression_interval(value, *id, depth, cache)?;
        cache.insert(*id, interval);
        Some(interval)
    }

    fn expression_interval(
        &self,
        value: &Value,
        id: ExprId,
        depth: usize,
        cache: &mut HashMap<ExprId, Interval>,
    ) -> Option<Interval> {
        if let Some(Scalar::Integer { min, max, .. }) = self.wire_shape(value) {
            return Some((*min as i128, *max as i128));
        }
        let mut bounds = |value| self.interval(value, depth - 1, cache);
        match self.nodes.get(id.0 as usize)? {
            Expr::RegionValue { integer_bounds: Some((low, high)), .. } => {
                Some((*low as i128, *high as i128))
            }
            // A snapshot holds the original value. When the snapshot has
            // been refined to Integer, its optional source is Integer on
            // this path too.
            Expr::Snapshot { value: Value::Dynamic { id, types }, .. }
                if *types == Types::INT.union(Types::NIL) =>
            {
                bounds(&Value::Dynamic { id: *id, types: Types::INT })
            }
            Expr::Snapshot { value, .. } => bounds(value),
            Expr::HashReadSlot { .. } if self.heap_regions(value).is_some() => {
                Some((MINIMUM, MAXIMUM))
            }
            Expr::ScanOutput { scan, part: crate::expr::ScanPart::Last | crate::expr::ScanPart::At(_) } => {
                let id = self.scan_source(scan)?;
                let Expr::Scan { bounds: Some((low, high)), .. } = self.nodes.get(id.0 as usize)? else { return None };
                Some((*low as i128, *high as i128))
            }
            Expr::Iterate { mode: expr::Iteration::FindPosition { .. }, .. }
            | Expr::IterationIndex { .. } => Some((0, MEMORY_LIMIT - 1)),
            Expr::EachCursor { indexed: false, .. } => Some((0, 1_048_576)),
            Expr::EachCursor { indexed: true, .. } | Expr::ScannerCount { .. } => Some((0, u32::MAX as i128)),
            Expr::StringOrdinal { .. } => Some((0, 0x1f_ffff)),
            Expr::FiniteMatch { spans: false, .. } | Expr::AsciiStringOp { to: None, .. }
            | Expr::CharClassIndex { .. } | Expr::StringIndex { .. } | Expr::StringSearch { .. } => {
                Some((0, MEMORY_LIMIT))
            }
            Expr::Select { yes, no, .. } => {
                let mut bounds = |value: &Value| match value {
                    Value::Dynamic { id, types } if *types == Types::INT.union(Types::NIL) => self
                        .interval(
                            &Value::Dynamic {
                                id: *id,
                                types: Types::INT,
                            },
                            depth - 1,
                            cache,
                        ),
                    _ => self.interval(value, depth - 1, cache),
                };
                if *yes == Value::Nil || *no == Value::Nil {
                    return bounds(if *yes == Value::Nil { no } else { yes });
                }
                let (a, b) = (bounds(yes)?, bounds(no)?);
                Some((a.0.min(b.0), a.1.max(b.1)))
            }
            Expr::Apply {
                op: PureOp::ArrayAt,
                args,
            } => {
                let Value::Dynamic { id, .. } = &args[0] else {
                    return None;
                };
                if let Expr::Apply { op: PureOp::UnpackIntegers { width, signed, .. }, .. } =
                    self.nodes.get(id.0 as usize)?
                {
                    if matches!(width, 1 | 2 | 4) {
                        let limit = 1i128 << (8 * *width - u8::from(*signed));
                        return Some((if *signed { -limit } else { 0 }, limit - 1));
                    }
                }
                if matches!(self.nodes.get(id.0 as usize)?, Expr::ScanOutput { .. }) {
                    let (low, high) = self.mapped_integer_item_bounds(&args[0])?;
                    return Some((low as i128, high as i128));
                }
                let Expr::ArrayLiteral { items } = self.nodes.get(id.0 as usize)? else {
                    return None;
                };
                let mut present = items.iter().filter(|item| **item != Value::Nil);
                let (mut low, mut high) = bounds(present.next()?)?;
                for item in present {
                    let (min, max) = bounds(item)?;
                    low = low.min(min);
                    high = high.max(max);
                }
                Some((low, high))
            }
            Expr::Apply {
                op: PureOp::ByteSize,
                args,
            } => {
                if crate::expr::types(&args[0]) == Some(Types::ARRAY) {
                    if self.is_span_list(&args[0]) {
                        return Some((1, MEMORY_LIMIT));
                    }
                    if self.is_span_pair(&args[0]) {
                        return Some((2, 2));
                    }
                }
                if let Some(bytes) = self.literal_bytes(&args[0]) {
                    let len = bytes.len() as i128;
                    return Some((len, len));
                }
                Some((0, byte_maximum(self, &args[0])))
            }
            Expr::Apply { op: PureOp::CharacterLength, args } =>
                Some((0, byte_maximum(self, &args[0]))),
            Expr::Apply {
                op: PureOp::LineEnd,
                ..
            } => Some((0, MEMORY_LIMIT)),
            Expr::Apply {
                op: PureOp::StringHash | PureOp::IntegerHash
                    | PureOp::CollectionHashMix { .. } | PureOp::ScalarArrayHash { .. },
                ..
            } => Some((0, i128::from(u32::MAX))),
            Expr::Apply { op: PureOp::RangeHash { exclusive }, args } => {
                let ((left_min, left_max), (right_min, right_max)) =
                    (bounds(&args[0])?, bounds(&args[1])?);
                if left_min.min(right_min) < 0 {
                    return None;
                }
                let maximum = u128::try_from(left_max.max(right_max)).ok()?;
                let mask = u128::MAX.checked_shr(maximum.leading_zeros()).unwrap_or(0);
                Some((0, i128::try_from(mask).ok()?.checked_add(i128::from(*exclusive))?))
            }
            Expr::Apply {
                op: PureOp::GetByte | PureOp::Octet,
                ..
            } => Some((0, 255)),
            Expr::Apply {
                op: PureOp::CaseCmp | PureOp::StringOrder,
                ..
            } => Some((-1, 1)),
            Expr::Apply {
                op: PureOp::BoundedInteger { low, high },
                ..
            } => Some((*low as i128, *high as i128)),
            Expr::Apply { op: PureOp::KnownIntegers(values), .. } =>
                Some((i128::from(values[0]), i128::from(values[values.len() - 1]))),
            Expr::Apply { op, args }
                if matches!(
                    op,
                    PureOp::Add
                        | PureOp::Subtract
                        | PureOp::Multiply
                        | PureOp::Divide
                        | PureOp::Modulo
                        | PureOp::BitXor
                        | PureOp::Absolute
                ) =>
            {
                let [left, right] = args.as_slice() else {
                    return None;
                };
                arithmetic_bounds(*op, bounds(left)?, bounds(right)?)
            }
            _ => None,
        }
    }
}

fn byte_maximum(arena: &Expressions, value: &Value) -> i128 {
    crate::numeric::byte_width(arena, value).map_or(MEMORY_LIMIT, i128::from)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn loop_select_bounds_use_guards_only_on_their_own_edge() {
        let world = crate::world::World::new(serde_json::json!({
            "objects": [], "ireps": [], "classes": {}, "methods": {},
        })).unwrap();
        let m = Machine::new(world).unwrap();
        let (x, guarded, unguarded) = {
            let mut arena = m.expressions.borrow_mut();
            let input = arena.fresh(Expr::Parameter {
                encoding: None, valid: false, pair: None, private_pair: false,
            }, Types::INT);
            let x = arena.apply(PureOp::BoundedInteger { low: 0, high: 20 }, vec![input], Types::INT);
            let test = arena.apply(PureOp::Less, vec![x.clone(), Value::int(10)], Types::BOOL);
            let next = arena.apply(PureOp::Add, vec![x.clone(), Value::int(1)], Types::INT);
            let guarded = arena.select(test.clone(), next.clone(), x.clone()).unwrap();
            let unguarded = arena.select(test, x.clone(), next).unwrap();
            (x, guarded, unguarded)
        };
        assert_eq!(loop_interval(&m, &guarded), Some((1, 20)));
        assert_eq!(loop_interval(&m, &unguarded), Some((0, 21)));
        assert_eq!(loop_interval(&m, &x), Some((0, 20)));
    }

    #[test]
    fn equality_folds_only_dependent_integer_payloads() {
        let mut arena = Expressions::default();
        let input = Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false };
        let x = arena.fresh(input.clone(), Types::INT);
        let y = arena.fresh(input, Types::INT);
        let test = arena.apply(PureOp::Equal, vec![x.clone(), Value::int(3)], Types::BOOL);
        let product = arena.apply(PureOp::Multiply, vec![Value::int(7), x], Types::INT);
        assert_eq!(arena.integer_on_equality(&test, &product), Some(Value::int(21)));
        assert_eq!(arena.integer_on_equality(&test, &y), None);
        assert_eq!(arena.integer_interval(&product, 16), None);
    }

    #[test]
    fn fold_bounds_include_intermediate_writes_and_reject_unbounded_steps() {
        let mut arena = Expressions::default();
        let x = arena.fresh(Expr::Parameter {
            encoding: None, valid: false, pair: None, private_pair: false,
        }, Types::INT);
        let Value::Dynamic { id, .. } = x else { unreachable!() };
        let increment = arena.apply(PureOp::Add, vec![x.clone(), Value::int(2)], Types::INT);
        let body = arena.apply(PureOp::Subtract, vec![increment, Value::int(3)], Types::INT);
        let (_, op) = arena.bounded_fold(&Value::int(7), id, &body).unwrap();
        assert_eq!(op, PureOp::BoundedInteger {
            // The proof conservatively counts every decrement and increment separately.
            low: (7 - 3 * MEMORY_LIMIT) as i64, high: (7 + 2 * MEMORY_LIMIT) as i64,
        });
        assert!(arena.bounded_fold(&Value::int(MAXIMUM as i64), id, &body).is_none());
        assert!(arena.bounded_fold(&Value::int(MINIMUM as i64), id, &body).is_none());
        let double = arena.apply(PureOp::Add, vec![x.clone(), x], Types::INT);
        assert!(arena.bounded_fold(&Value::int(7), id, &double).is_none());
    }

    #[test]
    fn ordered_updates_bound_every_exit_including_resets() {
        let mut arena = Expressions::default();
        let x = arena.fresh(Expr::Parameter {
            encoding: None, valid: false, pair: None, private_pair: false,
        }, Types::INT);
        let Value::Dynamic { id, .. } = x else { unreachable!() };
        let add = arena.apply(PureOp::Add, vec![x.clone(), Value::int(2)], Types::INT);
        let sub = arena.apply(PureOp::Subtract, vec![x, Value::int(3)], Types::INT);
        let outputs = [add.clone(), sub, Value::int(25)];
        assert_eq!(arena.ordered_integer(&Value::int(7), id, &outputs), Some(PureOp::BoundedInteger {
            low: (7 - 3 * MEMORY_LIMIT) as i64, high: (25 + 2 * MEMORY_LIMIT) as i64,
        }));
        assert!(arena.ordered_integer(&Value::int(7), id, &[add, Value::int(MAXIMUM as i64)]).is_none());
    }

    #[test]
    fn full_match_is_present_and_optional_capture_stays_nullable() {
        let mut arena = Expressions::default();
        let spans = arena.fresh(Expr::SpanPairs {
            value: Value::Nil, captureless: false, capture_origin: None, capture_alphabets: None,
        }, Types::ARRAY);
        let size = arena.apply(PureOp::ByteSize, vec![spans.clone()], Types::INT);
        assert_eq!(arena.compare_integers(PureOp::GreaterEqual, &Value::int(0), &size), Some(false));
        assert_eq!(arena.span_element(&spans, &Value::int(0)), Some(Types::ARRAY));
        assert_eq!(arena.span_element(&spans, &Value::int(1)), None);
        let whole = arena.apply(PureOp::ArrayAt, vec![spans, Value::int(0)], Types::ARRAY);
        let offset = arena.apply(PureOp::ArrayAt, vec![whole.clone(), Value::int(1)], Types::INT);
        assert_eq!(arena.integer_interval(&offset, 64), Some((0, i128::from(u32::MAX))));
        assert_eq!(arena.span_element(&whole, &Value::int(2)), None);
    }

    #[test]
    fn integer_choices_widen_to_an_interval_after_the_distinct_value_limit() {
        let mut domain = IntegerDomain::singleton(200);
        for value in 201..206 {
            domain = domain.union(IntegerDomain::singleton(value));
        }
        assert_eq!(domain, IntegerDomain::Finite([200, 201, 202, 203, 204, 205]));
        assert_eq!(domain.union(IntegerDomain::singleton(201)), domain);
        assert_eq!(domain.union(IntegerDomain::singleton(500)), IntegerDomain::Range(200, 500));
    }

    #[test]
    fn compares_disjoint_integer_choices_without_filling_the_gap() {
        let mut arena = Expressions::default();
        let test = arena.intern(Expr::Field(b"x".to_vec()), Types::OPTIONAL_BYTES);
        let status = arena.select(test, Value::int(200), Value::int(500)).unwrap();
        assert_eq!(arena.integer_interval(&status, 64), Some((200, 500)));
        assert_eq!(arena.compare_integers(PureOp::Equal, &status, &Value::int(204)), Some(false));
        assert_eq!(arena.compare_integers(PureOp::Equal, &status, &Value::int(200)), None);
        assert_eq!(arena.compare_integers(PureOp::Less, &Value::int(199), &status), Some(true));
    }

    #[test]
    fn folds_an_inner_comparison_using_its_enclosing_choice() {
        let mut arena = Expressions::default();
        let value = arena.intern(Expr::Field(b"status".to_vec()), Types::INT);
        let other = arena.intern(Expr::Field(b"other".to_vec()), Types::INT);
        let below = arena.apply(PureOp::Less, vec![value.clone(), Value::int(100)], Types::BOOL);
        let at_least = arena.apply(PureOp::GreaterEqual, vec![value, Value::int(100)], Types::BOOL);
        let unrelated = arena.apply(PureOp::GreaterEqual, vec![other, Value::int(100)], Types::BOOL);
        assert_eq!(arena.integer_branch_implication(&below, true, &at_least), Some(false));
        assert_eq!(arena.integer_branch_implication(&below, false, &at_least), Some(true));
        assert_eq!(arena.integer_branch_implication(&below, true, &unrelated), None);
        assert_eq!(arena.select(below, at_least, Value::Bool(false)).unwrap(), Value::Bool(false));
    }

    #[test]
    fn a_non_nil_snapshot_keeps_the_source_integer_bounds() {
        let mut arena = Expressions::default();
        let optional_integer = Types::INT.union(Types::NIL);
        let index = arena.fresh(
            Expr::StringIndex { value: Value::text("x["), needle: Value::text("["), start: 1, offset: None },
            optional_integer,
        );
        let Value::Dynamic { id, .. } = arena.fresh(
            Expr::Snapshot { event: 7, value: index, frozen: false, ascii: false }, optional_integer,
        ) else { unreachable!() };
        assert_eq!(arena.integer_interval(&Value::Dynamic { id, types: optional_integer }, 64), None);
        assert_eq!(arena.integer_interval(&Value::Dynamic { id, types: Types::INT }, 64), Some((0, MEMORY_LIMIT)));
    }
}
