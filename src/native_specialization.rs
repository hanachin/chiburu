//! Specialize residual native guards with immutable call-site values.
use crate::{
    expr::{self, Expr, Expressions, PureOp, Types},
    ids::ExprId,
    plan::{EachNode, Node, Plan},
    runtime_hashes::Action,
    value::Value,
};
use std::collections::BTreeMap;

pub(crate) type Guards = BTreeMap<usize, bool>;

#[derive(Default)]
pub(crate) struct Specializations {
    uniform: BTreeMap<usize, BTreeMap<ExprId, i64>>,
    by_event: BTreeMap<u32, (usize, usize)>,
    pub(crate) by_function: BTreeMap<usize, Vec<Guards>>,
}

impl Specializations {
    pub(crate) fn for_plan(plan: &Plan) -> Self {
        let specialize = std::env::var("CHIBURU_NATIVE_CALL_SPECIALIZATION").as_deref() == Ok("1");
        if !specialize && !plan.native_functions.iter().any(|f| f.projected_object_inputs()) {
            return Self::default();
        }
        let arena = plan.expressions.borrow();
        let mut result = Self::default();
        let mut events = BTreeMap::new();
        let mut visit = |action: &Action| {
            let Action::NativeCall { function, event, args, trace, .. } = action else { return };
            let function = &plan.native_functions[*function];
            if function.projected_object_inputs() {
                // Intersect across *all* incoming edges, including calls from
                // other outlined bodies. A later disagreement is permanent.
                let constants = if args.len() + 1 == function.parameters.len() {
                    function.parameters.iter().copied().zip(args).filter_map(|(p, arg)|
                        if let Value::Integer(_) = arg { Some((p, arg.small().ok()?)) } else { None }
                    ).collect::<BTreeMap<_, _>>()
                } else { BTreeMap::new() };
                result.uniform.entry(function.id).and_modify(|old|
                    old.retain(|p, n| constants.get(p) == Some(n))).or_insert(constants);
            }
            if !specialize { return; }
            let candidate = function.body.as_ref().filter(|body| body.nodes.len() <= 256)
                .and_then(|body| {
                    let guards = guards(&arena, body, &function.parameters, args, trace);
                    (!guards.is_empty()).then_some((function.id, guards))
                });
            events.entry(*event).and_modify(|saved| {
                if *saved != candidate { *saved = None; }
            }).or_insert(candidate);
        };
        for node in plan.nodes.iter().chain(plan.native_functions.iter()
            .filter_map(|f| f.body.as_ref()).flat_map(|body| &body.nodes))
        {
            match node {
                Node::IteratorHash { action, .. } => visit(action),
                Node::ArrayEach { iteration, .. } => iteration.walk_nodes(&mut |node| {
                    if let EachNode::Hash { action, .. } = node { visit(action); }
                }),
                _ => {}
            }
        }
        let mut groups = BTreeMap::<usize, BTreeMap<Guards, Vec<u32>>>::new();
        for (event, candidate) in events {
            if let Some((function, guards)) = candidate {
                groups.entry(function).or_default().entry(guards).or_default().push(event);
            }
        }
        result.uniform.retain(|_, constants| !constants.is_empty());
        for (function, groups) in groups {
            let mut groups: Vec<_> = groups.into_iter().collect();
            // Bound code growth, preferring guard sets shared by more calls.
            groups.sort_by_key(|(guards, sites)| (std::cmp::Reverse(sites.len()), std::cmp::Reverse(guards.len())));
            let variants = result.by_function.entry(function).or_default();
            for (index, (guards, sites)) in groups.into_iter().take(3).enumerate() {
                result.by_event.extend(sites.into_iter().map(|event| (event, (function, index))));
                variants.push(guards);
            }
        }
        result
    }

    // A wide input contract is useful during the solve. Once all callers
    // are known, a projected return may still reduce to a single integer.
    pub(crate) fn integer_return(&self, arena: &Expressions, function: usize, value: &Value) -> Option<Value> {
        let inputs = self.uniform.get(&function)?;
        if expr::types(value) != Some(Types::INT) { return None; }
        let n = integer(arena, inputs, value, &mut 48)?;
        Some(Value::int(n))
    }

    pub(crate) fn target(&self, function: usize, event: u32) -> Option<usize> {
        let &(owner, variant) = self.by_event.get(&event)?;
        (function == owner).then_some(variant)
    }

    pub(crate) fn sites(&self) -> usize { self.by_event.len() }
}

fn integer(arena: &Expressions, inputs: &BTreeMap<ExprId, i64>, value: &Value, fuel: &mut usize) -> Option<i64> {
    *fuel = fuel.checked_sub(1)?;
    let Value::Dynamic { id, .. } = value else { return value.small().ok(); };
    if let Some(n) = inputs.get(id) { return Some(*n); }
    let Expr::Apply { op, args } = arena.nodes.get(id.0 as usize)? else { return None };
    let mut eval = |arg| integer(arena, inputs, arg, fuel);
    let n = match (op, args.as_slice()) {
        (PureOp::BoundedInteger { .. } | PureOp::KnownIntegers(_), [arg]) => eval(arg)?,
        (PureOp::Add, [a, b]) => eval(a)?.checked_add(eval(b)?)?,
        (PureOp::Subtract, [a, b]) => eval(a)?.checked_sub(eval(b)?)?,
        _ => return None,
    };
    (crate::integer_limits::MINIMUM..=crate::integer_limits::MAXIMUM).contains(&i128::from(n)).then_some(n)
}

fn guards(arena: &Expressions, body: &Plan, formals: &[ExprId], args: &[Value], trace: &Value) -> Guards {
    if args.len() + 1 != formals.len() {
        return Guards::new();
    }
    let inputs: BTreeMap<_, _> = formals.iter().copied().zip(args.iter().chain([trace])).collect();
    body.nodes.iter().enumerate().filter_map(|(id, node)| {
        let Node::Branch { test, .. } = node else { return None };
        let Value::Dynamic { .. } = test else { return None };
        let value = evaluate(arena, &inputs, test, &mut 48)?;
        value.truth_known().map(|truth| (id, truth))
    }).collect()
}

fn scalar(value: &Value) -> Option<Value> {
    match value {
        Value::Nil | Value::Bool(_) | Value::Integer(_) => Some(value.clone()),
        _ => None,
    }
}

fn evaluate(arena: &Expressions, inputs: &BTreeMap<ExprId, &Value>, value: &Value, fuel: &mut usize) -> Option<Value> {
    *fuel = fuel.checked_sub(1)?;
    let Value::Dynamic { id, .. } = value else { return scalar(value) };
    if let Some(actual) = inputs.get(id) {
        return scalar(actual).or_else(|| {
            if expr::types(actual) != Some(Types::INT) { return None; }
            let (low, high) = arena.integer_interval(actual, 32)?;
            if low != high { return None; }
            i64::try_from(low).ok().map(Value::int)
        });
    }
    let mut eval = |value| evaluate(arena, inputs, value, fuel);
    Some(match arena.nodes.get(id.0 as usize)? {
        Expr::Select { test, yes, no } => {
            let picked = if eval(test)?.truth_known()? { yes } else { no };
            eval(picked)?
        }
        Expr::Apply { op: PureOp::BoundedInteger { .. } | PureOp::KnownIntegers(_), args }
            if args.len() == 1 => eval(&args[0])?,
        Expr::Apply { op, args } => Value::Bool(match (op, args.as_slice()) {
            (PureOp::Truth, [arg]) => eval(arg)?.truth_known()?,
            (PureOp::Not, [arg]) => !eval(arg)?.truth_known()?,
            (PureOp::IsNil, [arg]) => eval(arg)? == Value::Nil,
            (PureOp::Equal | PureOp::CaseEqual, [left, right]) => eval(left)? == eval(right)?,
            (PureOp::ArrayInclude, [array, arg]) => {
                let Value::Integer(arg) = eval(arg)? else { return None };
                let Value::Dynamic { id, .. } = array else { return None };
                let Expr::ArrayLiteral { items } = arena.nodes.get(id.0 as usize)? else { return None };
                if items.len() > 16 || !items.iter().all(|item| matches!(item, Value::Integer(_))) {
                    return None;
                }
                items.contains(&Value::Integer(arg))
            }
            (op, [left, right]) => {
                let (Value::Integer(left), Value::Integer(right)) = (eval(left)?, eval(right)?) else { return None };
                match op {
                    PureOp::Less => left < right,
                    PureOp::LessEqual => left <= right,
                    PureOp::Greater => left > right,
                    PureOp::GreaterEqual => left >= right,
                    _ => return None,
                }
            }
            _ => return None,
        }),
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ids::NodeId;

    #[test]
    fn projected_integer_returns_need_every_operand_and_a_representable_result() {
        let mut arena = Expressions::default();
        let mut param = || arena.fresh(Expr::Parameter {
            encoding: None, valid: false, pair: None, private_pair: false,
        }, Types::INT);
        let (a, b) = (param(), param());
        let (Value::Dynamic { id: x, .. }, Value::Dynamic { id: y, .. }) = (&a, &b) else { unreachable!() };
        let sum = arena.intern(Expr::Apply {
            op: PureOp::Add, args: vec![a.clone(), b.clone()],
        }, Types::INT);
        let mut calls = Specializations::default();
        calls.uniform.insert(0, BTreeMap::from([(*x, 21)]));
        assert_eq!(calls.integer_return(&arena, 0, &sum), None);
        calls.uniform.get_mut(&0).unwrap().insert(*y, -9);
        assert_eq!(calls.integer_return(&arena, 0, &sum), Some(Value::int(12)));
        calls.uniform.get_mut(&0).unwrap().insert(*y, crate::integer_limits::MAXIMUM as i64);
        assert_eq!(calls.integer_return(&arena, 0, &sum), None);
    }

    #[test]
    fn two_callers_choose_different_arms_of_the_same_analyzed_plan() {
        let mut arena = Expressions::default();
        let argument = arena.fresh(Expr::Parameter {
            encoding: None, valid: false, pair: None, private_pair: false,
        }, Types::INT);
        let Value::Dynamic { id: formal, .. } = argument else { unreachable!() };
        let bounded = arena.intern(Expr::Apply {
            op: PureOp::BoundedInteger { low: 100, high: 599 }, args: vec![argument],
        }, Types::INT);
        let test = arena.intern(Expr::Apply {
            op: PureOp::Less, args: vec![bounded, Value::int(200)],
        }, Types::BOOL);
        let body = Plan {
            nodes: vec![Node::Branch { test, yes: NodeId(1), no: NodeId(2) }],
            ..Default::default()
        };
        let unknown = arena.fresh(Expr::Field(b"STATUS".to_vec()), Types::INT);
        let formals = [formal, ExprId(400)];
        for (arg, outcome) in [
            (Value::int(101), Some(true)), (Value::int(200), Some(false)), (unknown, None),
        ] {
            assert_eq!(guards(&arena, &body, &formals, &[arg], &Value::Nil).get(&0).copied(), outcome);
        }
    }
}
