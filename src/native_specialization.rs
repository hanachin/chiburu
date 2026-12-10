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
    by_event: BTreeMap<u32, (usize, usize)>,
    pub(crate) by_function: BTreeMap<usize, Vec<Guards>>,
}

impl Specializations {
    pub(crate) fn for_plan(plan: &Plan) -> Self {
        if std::env::var("CHIBURU_NATIVE_CALL_SPECIALIZATION").as_deref() != Ok("1") {
            return Self::default();
        }
        let arena = plan.expressions.borrow();
        let mut events = BTreeMap::new();
        let mut visit = |action: &Action| {
            let Action::NativeCall { function, event, args, trace, .. } = action else { return };
            let function = &plan.native_functions[*function];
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
        let mut result = Self::default();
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

    pub(crate) fn target(&self, function: usize, event: u32) -> Option<usize> {
        let &(owner, variant) = self.by_event.get(&event)?;
        (function == owner).then_some(variant)
    }

    pub(crate) fn sites(&self) -> usize { self.by_event.len() }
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
