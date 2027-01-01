//! Sink the branch-specific uses past a fresh Hash promotion demanded on both edges.
use crate::{
    expr::{self, Expr, Expressions, Types},
    ids::{ExprId, NodeId},
    plan::{Node, Plan},
    residual_cfg::Graph,
    runtime_hashes::{Action, Allocation, MergeInput},
    value::Value,
};
use std::rc::Rc;

struct Arm {
    next: NodeId,
    event: u32,
    hash: Value,
    entries: Vec<Value>,
}

fn arm(plan: &Plan, id: NodeId) -> Option<Arm> {
    let Node::IteratorHash { action, next } = plan.get(id) else { return None };
    let Action::Merge { hash, inputs, allocations, replace: false } = action.as_ref() else { return None };
    let [Allocation::Hash { event, types: Types::HASH, pairs, frozen: false }] = allocations.as_slice()
        else { return None };
    let Value::Dynamic { id, types: Types::HASH } = hash else { return None };
    let arena = plan.expressions.borrow();
    if !pairs.is_empty() || id.0 != *event || !matches!(
        arena.nodes.get(*event as usize), Some(Expr::CollectionSlot { event: producer, .. }) if producer == event
    ) { return None; }
    let entries = inputs.iter().map(|input| match input {
        MergeInput::StoredEntries(value) => Some(value.clone()),
        _ => None,
    }).collect::<Option<Vec<_>>>()?;
    Some(Arm { next: *next, hash: hash.clone(), event: *event, entries })
}

// The temporary entry arrays belong only to the compiler. Their items are the
// actual Ruby references and must never be merged on the basis of equal bytes.
fn entries(arena: &mut Expressions, test: &Value, left: Value, right: Value) -> Value {
    if left == right { return left; }
    let literal = |value: &Value| match value {
        Value::Dynamic { id, .. } => match &arena.nodes[id.0 as usize] {
            Expr::ArrayLiteral { items } => Some(items),
            _ => None,
        },
        _ => None,
    };
    if let (Some(a), Some(b)) = (literal(&left), literal(&right)) {
        if a == b { return left; }
        if a.len() == b.len() {
            let mut differences = a.iter().zip(b).enumerate().filter(|(_, (x, y))| x != y);
            if let Some((index, (x, y))) = differences.next() {
                if differences.next().is_none() {
                    let (mut items, x, y) = (a.clone(), x.clone(), y.clone());
                    items[index] = arena.select(test.clone(), x, y).expect("represented Hash entries");
                    return arena.fresh(Expr::ArrayLiteral { items }, Types::ARRAY);
                }
            }
        }
    }
    arena.select(test.clone(), left, right).expect("represented Hash entry arrays")
}

pub(crate) fn share(plan: &mut Plan) -> Result<(), String> {
    if !plan.nodes.iter().any(|node| matches!(node, Node::IteratorHash { action, .. }
        if matches!(action.as_ref(), Action::Merge { inputs, .. }
            if inputs.iter().any(|input| matches!(input, MergeInput::StoredEntries(_)))))) {
        return Ok(());
    }
    let graph = Graph::new(plan)?;
    let mut incoming = vec![0usize; graph.edges.len()];
    incoming[graph.root] += 1;
    for edge in graph.edges.iter().flat_map(|edges| edges.ordered()) { incoming[edge] += 1; }
    for id in 0..plan.nodes.len() {
        let Node::Branch { test, yes, no } = plan.nodes[id].clone() else { continue };
        if yes == no || incoming[yes.0 as usize] != 1 || incoming[no.0 as usize] != 1
            || expr::types(&test) != Some(Types::BOOL) { continue; }
        let (Some(a), Some(b)) = (arm(plan, yes), arm(plan, no)) else { continue };
        let first = yes.min(no);
        let second = yes.max(no);
        if a.event == b.event || a.entries.len() != b.entries.len()
            || id >= first.0 as usize || second >= a.next.min(b.next) { continue; }

        let mut arena = plan.expressions.borrow_mut();
        let guard = arena.nodes.len() as u32;
        let saved = arena.fresh(Expr::Snapshot { event: guard, value: test.clone(), frozen: false, ascii: false }, Types::BOOL);
        let inputs = a.entries.into_iter().zip(b.entries)
            .map(|(x, y)| MergeInput::StoredEntries(entries(&mut arena, &saved, x, y))).collect();
        // Each path formerly defined its own fresh event. Both read the
        // common allocation now, including reads through pre-existing aliases.
        let Expr::CollectionSlot { event, .. } = &mut arena.nodes[b.event as usize] else { unreachable!() };
        *event = a.event;
        drop(arena);
        plan.nodes[id] = Node::IteratorHash { action: Rc::new(Action::Snapshot { event: guard, value: test }), next: first };
        plan.nodes[first.0 as usize] = Node::IteratorHash { action: Rc::new(Action::Merge {
            replace: false,
            hash: a.hash, inputs, allocations: vec![Allocation::Hash {
                event: a.event, pairs: vec![], types: Types::HASH, frozen: false,
            }],
        }), next: second };
        plan.nodes[second.0 as usize] = Node::Branch { test: saved, yes: a.next, no: b.next };
        plan.hash_promotion_guards.insert(ExprId(guard));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_additional_edge_to_an_arm_preserves_its_local_allocation() {
        let mut plan = Plan::default();
        let (condition, item, hashes) = {
            let mut arena = plan.expressions.borrow_mut();
            let condition = arena.fresh(Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, Types::BOOL);
            let item = arena.fresh(Expr::ArrayLiteral { items: vec![Value::Nil, Value::text("x")] }, Types::ARRAY);
            let hashes = [0, 1].map(|_| {
                let event = arena.nodes.len() as u32;
                let value = arena.fresh(Expr::CollectionSlot { event, values: Some(Types::BYTES) }, Types::HASH);
                (event, value)
            });
            (condition, item, hashes)
        };
        let outer = plan.push(Node::Branch { test: condition.clone(), yes: NodeId(1), no: NodeId(2) });
        plan.root = Some(outer);
        plan.push(Node::Branch { test: condition, yes: NodeId(2), no: NodeId(3) });
        for (event, hash) in hashes {
            let action = Action::Merge {
                replace: false,
                hash, inputs: vec![MergeInput::StoredEntries(item.clone())],
                allocations: vec![Allocation::Hash { event, types: Types::HASH, pairs: vec![], frozen: false }],
            };
            plan.push(Node::IteratorHash { action: action.into(), next: NodeId(4) });
        }
        plan.push(Node::Response);
        let length = plan.expressions.borrow().nodes.len();
        share(&mut plan).unwrap();
        assert!(plan.hash_promotion_guards.is_empty());
        assert_eq!(plan.expressions.borrow().nodes.len(), length);
        assert!(matches!(plan.get(NodeId(1)), Node::Branch { .. }));
    }
}
