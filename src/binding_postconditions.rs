//! Facts about compiler-owned cells at normal returns. Cell pointers never
//! escape as Ruby values. Nested calls can modify a cell through the native ABI.
use crate::{expr::{Expr, Expressions}, ids::ExprId, plan::{EachNode, Node, Plan},
    recursive_methods::Function, runtime_hashes::Action, value::Value};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) enum Stored { Exact(Value), ErrorTag(u32) }

#[derive(Clone, Debug, Eq, PartialEq)]
enum Fact {
    Stored(Stored),
    TagMap(TagMap),
    ArgumentTag(usize),
}

/// A conditional cell tag selected from a single native status parameter.
#[derive(Clone, Debug, Eq, PartialEq)]
struct TagMap {
    parameter: usize,
    cases: Vec<(Vec<u32>, u32)>,
    fallback: u32,
}

impl TagMap {
    fn collect<'a>(arena: &'a Expressions, parameters: &[ExprId], mut value: &'a Value) -> Option<Self> {
        let expression = |value: &Value| match value {
            Value::Dynamic { id, .. } => arena.nodes.get(id.0 as usize),
            _ => None,
        };
        let positive = |value: &Value| u32::try_from(value.small().ok()?).ok().filter(|tag| *tag != 0);
        let mut parameter = None;
        let mut cases = Vec::new();
        while let Some(Expr::Select { test, yes, no }) = expression(value) {
            let Expr::NativeErrorIn { status, accepted } = expression(test)? else {
                return None;
            };
            let status = match expression(status) {
                // Native integer formals record their range without changing their value.
                Some(Expr::Apply { op: crate::expr::PureOp::BoundedInteger { .. }, args }) => args.first()?,
                _ => status,
            };
            let Value::Dynamic { id, .. } = status else { return None };
            let slot = parameters.iter().position(|formal| formal == id)?;
            if parameter.replace(slot).is_some_and(|prior| prior != slot) {
                return None;
            }
            cases.push((accepted.clone(), positive(yes)?));
            value = no;
        }
        Some(Self { parameter: parameter?, cases, fallback: positive(value)? })
    }

    fn bind(&self, args: &[Value]) -> Option<Stored> {
        let status = u32::try_from(args.get(self.parameter)?.small().ok()?).ok()?;
        let tag = self.cases.iter().find_map(|(statuses, tag)| statuses.contains(&status).then_some(*tag))
            .unwrap_or(self.fallback);
        Some(Stored::ErrorTag(tag))
    }
}

#[derive(Clone, Debug, Default)]
pub(crate) struct Summary {
    writes: BTreeSet<usize>,
    normal: BTreeMap<usize, Fact>,
}

// Find every possible cell write, including one before an exception or in a
// recursive callee. A missing body never supplies a preservation proof.
fn local_writes(body: &Plan, calls: &mut Vec<usize>) -> bool {
    let mut visit = |a: &Action| match a {
        Action::WriteBinding { .. } | Action::DeleteBinding { .. } => true,
        Action::NativeCall { function, .. } => { calls.push(*function); false }
        _ => false,
    };
    body.nodes.iter().any(|node| match node {
        Node::IteratorHash { action, .. } => visit(action),
        Node::ArrayEach { iteration, .. } => {
            let mut changed = false;
            iteration.walk_nodes(&mut |n| if let EachNode::Hash { action, .. } = n {
                changed |= visit(action);
            });
            changed
        }
        Node::Exit(e) => !e.effects.is_empty(),
        Node::LoopNext { effects, .. } => !effects.is_empty(),
        _ => false,
    })
}

pub(crate) fn may_write(functions: &[Function], root: usize) -> bool {
    let mut pending = vec![root];
    let mut seen = BTreeSet::new();
    while let Some(id) = pending.pop() {
        if !seen.insert(id) { continue; }
        let Some(body) = functions.get(id).and_then(|f| f.body.as_deref()) else { return true };
        if local_writes(body, &mut pending) { return true; }
    }
    false
}

pub(crate) fn callback_may_write(body: &Plan, functions: &[Function]) -> bool {
    let mut calls = Vec::new();
    local_writes(body, &mut calls) || calls.into_iter().any(|id| may_write(functions, id))
}

pub(crate) fn allocation(arena: &Expressions, v: &Value) -> Option<u32> {
    match v {
        Value::Dynamic { id, .. } if matches!(arena.nodes.get(id.0 as usize),
            Some(Expr::CollectionSlot { event, .. }) if *event == id.0) => Some(id.0),
        _ => None,
    }
}

pub(crate) fn separate(arena: &Expressions, left: &Value, right: &Value) -> bool {
    allocation(arena, left).zip(allocation(arena, right)).is_some_and(|(a, b)| a != b)
}

impl Summary {
    pub(crate) fn collect(plan: &Plan, parameters: &[ExprId], functions: &[Function]) -> Self {
        let mut writes = BTreeSet::new();
        let slot = |v: &Value| match v {
            Value::Dynamic { id, .. } => parameters.iter().position(|formal| formal == id),
            _ => None,
        };
        for node in &plan.nodes {
            if let Node::IteratorHash { action, .. } = node {
                if let Action::WriteBinding { binding, .. } | Action::DeleteBinding { binding, .. } = action.as_ref() {
                    if let Some(index) = slot(binding) { writes.insert(index); }
                }
            }
        }
        if writes.is_empty() { return Self::default(); }
        let mut callees = BTreeMap::new();
        for node in &plan.nodes {
            if let Node::IteratorHash { action, .. } = node {
                if let Action::NativeCall { function, args, .. } = action.as_ref() {
                    let touched = callees.entry(*function).or_insert_with(|| {
                        crate::argument_writes::Writes::collect(functions, *function, args.len(), crate::argument_writes::Family::Cell)
                    });
                    if let Some(indices) = touched {
                        writes.extend(indices.iter().filter_map(|i| args.get(*i).and_then(slot)));
                    }
                }
            }
        }
        let arena = plan.expressions.borrow();
        let normal = crate::residual_cfg::normal_returns(plan, |facts: &mut BTreeMap<usize, Fact>, node| {
            match node {
                Node::IteratorHash { action, .. } => match action.as_ref() {
                    Action::WriteBinding { binding, value, tag, .. } => {
                        let Some(index) = slot(binding) else { facts.clear(); return };
                        facts.remove(&index);
                        let fact = match tag.as_ref().map(Value::small) {
                            Some(Ok(tag)) if tag > 0 =>
                                u32::try_from(tag).ok().map(|tag| Fact::Stored(Stored::ErrorTag(tag))),
                            None | Some(Ok(0)) if matches!(value, Value::Nil | Value::Integer(_) | Value::Bool(_)) =>
                                Some(Fact::Stored(Stored::Exact(value.clone()))),
                            Some(Err(_)) => tag.as_ref().and_then(|tag| {
                                slot(tag).map(Fact::ArgumentTag)
                                    .or_else(|| TagMap::collect(&arena, parameters, tag).map(Fact::TagMap))
                            }),
                            _ => None,
                        };
                        if let Some(fact) = fact { facts.insert(index, fact); }
                    }
                    Action::DeleteBinding { binding, .. } => if let Some(i) = slot(binding) {
                        facts.remove(&i);
                    } else { facts.clear(); },
                    Action::NativeCall { function, args, .. } => {
                        if let Some(targets) = &callees[function] {
                            for i in targets {
                                if let Some(dst) = args.get(*i).and_then(slot) { facts.remove(&dst); }
                                else { facts.clear(); break; }
                            }
                        } else { facts.clear(); }
                    }
                    _ => {}
                },
                Node::Region { .. } | Node::ArrayEach { .. } => facts.clear(),
                Node::LoopNext { effects, .. } if !effects.is_empty() => facts.clear(),
                Node::Exit(exit) if !exit.effects.is_empty() => facts.clear(),
                _ => {}
            }
        }, |a, b| a.retain(|slot, value| b.get(slot) == Some(value)));
        Self { writes, normal }
    }

    pub(crate) fn bind(&self, arena: &Expressions, args: &[Value]) -> Vec<(Value, Stored)> {
        // Different parameters may name the same cell. Trust distinctness only
        // for concrete allocations made before this call.
        self.normal.iter().filter_map(|(i, fact)| {
            let binding = args.get(*i)?;
            if self.writes.iter().filter(|other| *other != i).any(|other| {
                !args.get(*other).is_some_and(|arg| separate(arena, arg, binding))
            }) { return None; }
            let stored = match fact {
                Fact::Stored(value) => value.clone(),
                Fact::TagMap(map) => map.bind(args)?,
                Fact::ArgumentTag(slot) => {
                    let tag = u32::try_from(args.get(*slot)?.small().ok()?).ok()?;
                    if tag == 0 { return None; }
                    Stored::ErrorTag(tag)
                }
            };
            Some((binding.clone(), stored))
        }).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{expr::Types, ids::NodeId, machine::Completion, plan::Exit, state::State};
    use std::rc::Rc;

    fn cell(plan: &Plan) -> Value {
        let mut arena = plan.expressions.borrow_mut();
        let event = arena.nodes.len() as u32;
        arena.fresh(Expr::CollectionSlot { event, values: None }, Types::HASH)
    }

    fn store(pointer: &Value, value: Value, tag: Option<Value>, next: u32) -> Node {
        Node::IteratorHash { action: Action::WriteBinding {
            binding: pointer.clone(), value, tag, allocations: vec![],
        }.into(), next: NodeId(next) }
    }

    fn exit(completion: Completion) -> Node {
        Node::Exit(Rc::new(Exit { completion, effects: vec![], state: State::default() }))
    }

    #[test]
    fn a_written_error_tag_is_known_when_the_caller_knows_the_status() {
        let mut plan = Plan::default();
        let binding = cell(&plan);
        let (status, tag) = {
            let mut arena = plan.expressions.borrow_mut();
            let status = arena.fresh(
                Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false },
                Types::INT,
            );
            let bounded = arena.apply(
                crate::expr::PureOp::BoundedInteger { low: 0, high: 15 }, vec![status.clone()], Types::INT,
            );
            let test = arena.intern(Expr::NativeErrorIn { status: bounded, accepted: vec![1, 3] }, Types::BOOL);
            let tag = arena.select(test, Value::int(7), Value::int(9)).unwrap();
            (status, tag)
        };
        plan.root = Some(plan.push(store(&binding, Value::int(88), Some(tag), 1)));
        plan.push(exit(Completion::Return(Value::Nil)));
        let parameters = [&binding, &status].map(|value| match value {
            Value::Dynamic { id, .. } => *id,
            _ => unreachable!(),
        });
        let summary = Summary::collect(&plan, &parameters, &[]);
        let arena = plan.expressions.borrow();
        assert_eq!(summary.bind(&arena, &[binding.clone(), Value::int(3)]), [(binding.clone(), Stored::ErrorTag(7))]);
        assert_eq!(summary.bind(&arena, &[binding.clone(), Value::int(2)]), [(binding.clone(), Stored::ErrorTag(9))]);
        assert!(summary.bind(&arena, &[binding, status]).is_empty());
    }

    #[test]
    fn a_direct_tag_parameter_refines_only_the_callers_copy() {
        let mut plan = Plan::default();
        let binding = cell(&plan);
        let tag = plan.expressions.borrow_mut().fresh(
            Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false },
            Types::INT,
        );
        let params = [&binding, &tag].map(|v| match v {
            Value::Dynamic { id, .. } => *id,
            _ => unreachable!(),
        });
        plan.root = Some(plan.push(store(&binding, Value::int(88), Some(tag.clone()), 1)));
        plan.push(exit(Completion::Return(Value::Nil)));
        let summary = Summary::collect(&plan, &params, &[]);
        let bind = |actual| summary.bind(&plan.expressions.borrow(), &[binding.clone(), actual]);
        assert_eq!(bind(Value::int(3)), [(binding.clone(), Stored::ErrorTag(3))]);
        assert_eq!(bind(Value::int(7)), [(binding.clone(), Stored::ErrorTag(7))]);
        assert!(bind(Value::int(0)).is_empty());
        assert!(bind(tag).is_empty());
    }

    #[test]
    fn normal_stores_require_agreement_and_disjoint_actual_cells() {
        let mut plan = Plan::default();
        let a = cell(&plan);
        let b = cell(&plan);
        let args = [a.clone(), b.clone()];
        let params = args.each_ref().map(|value| match value {
            Value::Dynamic { id, .. } => *id,
            _ => unreachable!(),
        });
        plan.root = Some(plan.push(Node::Branch {
            test: Value::Bool(true), yes: NodeId(1), no: NodeId(3),
        }));
        plan.push(store(&a, Value::int(400), None, 2));
        plan.push(store(&b, Value::int(7), Some(Value::int(1)), 5));
        plan.push(store(&a, Value::int(400), None, 4));
        plan.push(exit(Completion::Raise(Value::error("ArgumentError"))));
        plan.push(exit(Completion::Return(Value::Nil)));
        let collect = |plan: &Plan, args: &[Value]| Summary::collect(plan, &params, &[])
            .bind(&plan.expressions.borrow(), args);
        assert_eq!(collect(&plan, &args), [(a.clone(), Stored::Exact(Value::int(400))), (b.clone(), Stored::ErrorTag(1))]);
        assert!(collect(&plan, &[a.clone(), a.clone()]).is_empty());
        plan.nodes[4] = exit(Completion::Return(Value::Nil));
        assert_eq!(collect(&plan, &args), [(a.clone(), Stored::Exact(Value::int(400)))]);
        plan.nodes[3] = Node::Jump(NodeId(4));
        assert!(collect(&plan, &args).is_empty());
    }
}
