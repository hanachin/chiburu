//! Partition exception arguments by call rows from earlier analysis passes.
//! A direct argument can join other contexts returning the same constant.
//! The combined body is always proved again. Learning never schedules a pass.
use super::{Kind, Registry};
use crate::{
    exception_union::ArgumentCase, machine::Machine, native_arguments::Shape, value::Value,
};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Debug, PartialEq, Eq)]
struct Group {
    index: usize,
    // None denotes a private one-element tuple.
    constant: Option<Value>,
    other: Vec<Kind>,
    cases: BTreeSet<ArgumentCase>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Partitions(Vec<Group>);

pub(crate) type Table = BTreeMap<u64, Partitions>;

fn rows(shape: &Shape) -> Option<Vec<ArgumentCase>> {
    if shape.depends_on_caller() { return None; }
    match shape {
        Shape::Alternatives(cases) if (1..=16).contains(&cases.len()) => Some(cases.clone()),
        _ => Some(vec![ArgumentCase::from_concrete(shape, 0)?]),
    }
}

fn column(kinds: &[Kind]) -> Option<(usize, &crate::native_arguments::Argument)> {
    let mut errors = kinds.iter().enumerate().filter(|(_, k)| matches!(k, Kind::ExceptionArray(_) | Kind::Exception(_)));
    let (index, Kind::ExceptionArray(argument) | Kind::Exception(argument)) = errors.next()? else { return None };
    (errors.next().is_none() && argument.alias == 0).then_some((index, argument))
}

impl Group {
    fn matches(&self, kinds: &[Kind], index: usize) -> bool {
        self.index == index && self.constant.is_none() == matches!(kinds[index], Kind::ExceptionArray(_))
            && kinds[..index].iter().chain(&kinds[index+1..]).eq(&self.other)
    }
}

/// Only a finite decision on the exception input itself can be skipped.
/// Reject backedges, other selectors, effects and non-local exits.
pub(super) fn constant_exit(f: &super::Function) -> Option<&Value> {
    use crate::{expr::Expr, machine::Completion, plan::Node};
    let value = f.summary.constant.as_ref()?;
    let body = f.body.as_ref()?;
    let root = body.root?.0 as usize;
    let returns = |exit: &crate::plan::Exit| exit.effects.is_empty()
        && matches!(&exit.completion, Completion::Return(v) if v == value);
    if let Node::Exit(exit) = body.nodes.get(root)? {
        return returns(exit).then_some(value);
    }
    let (index, _) = column(&f.kinds[..f.source_arity])?;
    let input = crate::exception_union::Alternatives::exception(&f.arguments[index])?;
    let arena = body.expressions.borrow();
    let mut proved = vec![false; body.nodes.len()];
    for (pc, node) in body.nodes.iter().enumerate().rev() {
        proved[pc] = match node {
            Node::Exit(exit) => returns(exit),
            Node::Jump(to) => proved[to.0 as usize],
            Node::Branch { test: Value::Dynamic { id, .. }, yes, no } =>
                matches!(&arena.nodes[id.0 as usize], Expr::NativeErrorIn { status, .. } if status == input.status)
                    && proved[yes.0 as usize] && proved[no.0 as usize],
            _ => false,
        };
    }
    proved[root].then_some(value)
}

pub(crate) fn observe(table: &mut Table, registry: &Registry, direct: bool) {
    for f in &registry.functions {
        if !f.learned_environment || f.projection.is_none() || f.body.is_none() { continue; }
        let kinds = &f.kinds[..f.source_arity];
        let Some((index, argument)) = column(kinds) else { continue };
        let constant = if matches!(kinds[index], Kind::ExceptionArray(_)) {
            None
        } else {
            if !direct { continue; }
            let Some(constant) = constant_exit(f) else { continue };
            Some(constant.clone())
        };
        let Some(cases) = rows(&argument.shape) else { continue };
        let groups = &mut table.entry(f.rid).or_default().0;
        let at = groups.iter().position(|g| g.constant == constant && g.matches(kinds, index)).unwrap_or_else(|| {
            let mut other = kinds.to_vec();
            other.remove(index);
            groups.push(Group { index, constant, other, cases: BTreeSet::new() });
            groups.len() - 1
        });
        let group = &mut groups[at];
        for case in cases {
            // Choose a deterministic subset when a group exceeds the
            // selector budget, independent of the order of callers.
            group.cases.insert(case.with_code(0));
            if group.cases.len() > 16 { group.cases.pop_last(); }
        }
    }
}

/// Relation between one caller's status codes and the callee's formal rows.
/// It lives only for this invocation, never in a cached body.
pub(super) struct Binding {
    pub(super) tags: BTreeSet<u32>,
    source: Option<Value>,
    map: Vec<(u32, u32)>,
}

impl Binding {
    pub(super) fn recover(&self, outputs: Vec<(u32, Value)>) -> Option<Value> {
        let source = self.source.clone()?;
        let mut cases = Vec::new();
        for (tag, value) in outputs {
            for &(code, row) in &self.map {
                if tag == row { cases.push((code, value.clone())); }
            }
        }
        (!cases.is_empty()).then(|| crate::exception_union::Alternatives::indexed_errors(source, cases))
    }
}

impl Partitions {
    pub(super) fn bind(
        &self, m: &Machine, kinds: &mut [Kind], statuses: &mut Vec<Value>,
    ) -> Option<Binding> {
        let (index, argument) = column(kinds)?;
        let cases = rows(&argument.shape)?;
        let group = self.0.iter().filter(|g| g.cases.len() >= 2 && g.matches(kinds, index)
            && cases.iter().all(|c| g.cases.contains(&c.with_code(0))))
            .min_by_key(|g| (g.cases.len(), &g.cases))?;
        // The incoming status belongs to the caller. Keep its exact
        // subset when mapping it to this body's dense local numbering.
        let map = cases.iter().map(|case| {
            let shape = case.with_code(0);
            group.cases.iter().position(|item| *item == shape)
                .map(|slot| (case.code(), slot as u32 + 1))
        }).collect::<Option<Vec<_>>>()?;
        let mut tag = Value::int(i64::from(map.last()?.1));
        if let Some(slot) = argument.status {
            if slot != 0 || statuses.len() != 1 { return None; }
            let status = &statuses[slot];
            if map.iter().all(|(code, value)| value == code) {
                tag = status.clone();
            } else {
                let mut arena = m.expressions.borrow_mut();
                for (code, value) in map.iter().rev().skip(1) {
                    let test = arena.intern(crate::expr::Expr::NativeErrorIn {
                        status: status.clone(), accepted: vec![*code],
                    }, crate::expr::Types::BOOL);
                    tag = arena.select(test, Value::int(i64::from(*value)), tag).ok()?;
                }
            }
        } else if !statuses.is_empty() { return None; }
        let source = statuses.pop();
        statuses.push(tag);
        let (Kind::ExceptionArray(input) | Kind::Exception(input)) = &mut kinds[index] else { unreachable!() };
        input.status = Some(0);
        input.shape = Shape::Alternatives(group.cases.iter().enumerate()
            .map(|(i, c)| c.with_code(i as u32 + 1)).collect());
        Some(Binding { tags: map.iter().map(|&(_, target)| target).collect(), source, map })
    }
}

/// Map a normal result back to the input rows that can produce it. A branch
/// tests a particular formal, never just a numerically equal status on another
/// call. Unknown tests leave both edges open.
#[derive(Clone, Debug)]
pub(super) struct Returns {
    pub(super) rows: Vec<(u32, u16)>,
}

impl Returns {
    pub(super) fn narrow(&self, actual: &BTreeSet<u32>, fallback: u16) -> u16 {
        let mut result = 0;
        for tag in actual {
            let Some((_, ty)) = self.rows.iter().find(|(code, _)| code == tag) else { return fallback };
            result |= ty;
        }
        if result == 0 || result & !fallback != 0 { fallback } else { result }
    }

    pub(super) fn analyze(f: &super::Function, plan: &crate::plan::Plan) -> Option<Self> {
        use crate::expr::Types;
        let (index, argument) = column(&f.kinds[..f.source_arity])?;
        let scalars = Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT);
        if f.summary.types.count_ones() < 2 || !Types(f.summary.types).subset(scalars) { return None; }
        let Shape::Alternatives(cases) = &argument.shape else { return None };
        if cases.len() > 16 { return None; }
        let input = crate::exception_union::Alternatives::exception(&f.arguments[index])?;
        let rows: Vec<_> = cases.iter().map(|case| case.code()).collect();
        let types = Self::backwards(plan, input.status, &rows, f.summary.types)?;
        if types.iter().all(|&ty| ty == f.summary.types || ty == 0) { return None; }
        Some(Self { rows: rows.into_iter().zip(types).collect() })
    }

    fn backwards(
        plan: &crate::plan::Plan, status: &Value, rows: &[u32], all: u16,
    ) -> Option<Vec<u16>> {
        use crate::{expr::{self, Expr}, machine::Completion, plan::Node};
        if rows.len() > 16 { return None; }
        let root = plan.root?.0 as usize;
        let arena = plan.expressions.borrow();
        let accepted = |test: &Value| {
            let Value::Dynamic { id, .. } = test else { return None };
            let Expr::NativeErrorIn { status: source, accepted } = &arena.nodes[id.0 as usize] else { return None };
            (source == status).then_some(accepted)
        };
        let mut parents = vec![Vec::new(); plan.nodes.len()];
        let mut facts = vec![[0u16; 16]; plan.nodes.len()];
        let mut work = Vec::new();
        for (node, op) in plan.nodes.iter().enumerate() {
            match op {
                Node::Exit(exit) => if let Completion::Return(value) = &exit.completion {
                    let choice = match value {
                        Value::Dynamic { id, .. } => match &arena.nodes[id.0 as usize] {
                            Expr::Select { test, yes, no } => accepted(test).map(|set| (set, yes, no)),
                            _ => None,
                        },
                        _ => None,
                    };
                    for (i, tag) in rows.iter().enumerate() {
                        let output = choice.map_or(value, |(set, yes, no)| if set.contains(tag) { yes } else { no });
                        facts[node][i] = expr::types(output)?.0;
                    }
                    work.push(node);
                },
                Node::Jump(next) | Node::IteratorHash { next, .. } =>
                    parents[next.0 as usize].push((node, u16::MAX)),
                Node::Branch { test, yes, no } => {
                    let mask = accepted(test).map(|set| rows.iter().enumerate().fold(0u16,
                        |bits, (i, tag)| bits | (u16::from(set.contains(tag)) << i)));
                    parents[yes.0 as usize].push((node, mask.unwrap_or(u16::MAX)));
                    parents[no.0 as usize].push((node, mask.map_or(u16::MAX, |bits| !bits)));
                }
                // Unknown continuations (including implicit loop edges) do
                // not justify restricting the published result domain.
                _ => return None,
            }
        }
        while let Some(child) = work.pop() {
            for &(parent, mask) in &parents[child] {
                let mut changed = false;
                for i in 0..rows.len() {
                    if mask & (1 << i) == 0 { continue; }
                    let next = facts[parent][i] | facts[child][i];
                    changed |= facts[parent][i] != next;
                    facts[parent][i] = next;
                }
                if changed { work.push(parent); }
            }
        }
        let result = &facts[root][..rows.len()];
        (result.iter().fold(0, |x, y| x | y) == all).then(|| result.to_vec())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        expr::{Expr, Types},
        machine::Completion,
        plan::{Exit, Node, Plan},
    };
    use std::rc::Rc;

    fn ret(value: Value) -> Node {
        Node::Exit(Rc::new(Exit {
            completion: Completion::Return(value),
            state: Default::default(),
            effects: vec![],
        }))
    }

    #[test]
    fn backwards_filters_only_the_queried_status_and_reaches_a_fixed_point() {
        let mut plan = Plan::default();
        let (input, other, test, unrelated) = {
            let mut arena = plan.expressions.borrow_mut();
            let input = arena.fresh(Expr::Field(b"a".to_vec()), Types::INT);
            let other = arena.fresh(Expr::Field(b"b".to_vec()), Types::INT);
            let mut guard = |status: &Value| arena.intern(Expr::NativeErrorIn {
                status: status.clone(), accepted: vec![4],
            }, Types::BOOL);
            let test = guard(&input);
            let unrelated = guard(&other);
            (input, other, test, unrelated)
        };
        let root = plan.push(Node::Response);
        plan.root = Some(root);
        let text = plan.push(ret(Value::text("text")));
        let nil = plan.push(ret(Value::Nil));
        let back = plan.push(Node::Branch { test: unrelated, yes: root, no: nil });
        plan.nodes[0] = Node::Branch { test, yes: text, no: back };
        assert_eq!(Returns::backwards(&plan, &input, &[4, 6], Types::OPTIONAL_BYTES.0),
            Some(vec![Types::BYTES.0, Types::NIL.0]));
        // The unrelated guard can only loop or return text on row 4.
        assert_eq!(Returns::backwards(&plan, &other, &[4, 6], Types::OPTIONAL_BYTES.0),
            Some(vec![Types::BYTES.0, Types::OPTIONAL_BYTES.0]));
        plan.nodes[0] = Node::Response;
        assert!(Returns::backwards(&plan, &input, &[4, 6], Types::OPTIONAL_BYTES.0).is_none());
    }

    #[test]
    fn recover_uses_caller_codes_including_multiple_codes_for_one_shape() {
        let machine = Machine::new(crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "objects": [], "ireps": []
        })).unwrap()).unwrap();
        let source = machine.expressions.borrow_mut().fresh(Expr::Field(b"input".to_vec()), Types::INT);
        let binding = Binding {
            source: Some(source.clone()), tags: [1, 3].into(),
            map: vec![(17, 3), (4, 1), (22, 3)],
        };
        let value = binding.recover(vec![(1, Value::Bool(true)), (3, Value::Nil)]).unwrap();
        let results = crate::exception_union::Alternatives::exception(&value).unwrap();
        assert_eq!(results.status, &source);
        let actual = results.possible(&machine).into_iter().map(|(code, v)| (code, v.clone()))
            .collect::<BTreeMap<_, _>>();
        assert_eq!(actual, [(4, Value::Bool(true)), (17, Value::Nil), (22, Value::Nil)].into());
    }

    #[test]
    fn column_preserves_exact_context_and_rejects_another_exception() {
        use crate::native_arguments::Argument;
        let error = Kind::ExceptionArray(Argument { alias: 0, status: None, shape: Shape::CallerCause });
        let kinds = [Kind::SavedArgument(7), error.clone(), Kind::SavedArgument(11)];
        let group = Group { index: 1, constant: None, other: vec![Kind::SavedArgument(7), Kind::SavedArgument(11)], cases: BTreeSet::new() };
        assert!(group.matches(&kinds, column(&kinds).unwrap().0));
        assert!(!group.matches(&[Kind::SavedArgument(7), error.clone(), Kind::SavedArgument(12)], 1));
        assert!(column(&[error.clone(), error]).is_none());
        assert!(rows(&Shape::CallerCause).is_none());
    }
}
