//! Partition a forward control graph by returned Ruby object shape. Each group
//! shares its continuation and selects only fields that differ across its exits.
use super::*;

pub(super) struct Group {
    pub shape: collection::Shape,
    pub exits: Vec<(NodeId, Vec<Value>)>,
}

pub(super) fn immediate(value: &Value) -> bool {
    matches!(value, Value::Nil | Value::Bool(_) | Value::Integer(_))
}

impl Region<'_> {
    pub(super) fn partition_fields(&self, plan: &Plan, entry: NodeId) -> Option<Vec<(Vec<NodeId>, Vec<Value>)>> {
        if self.other_shapes.is_empty() || self.return_shape.is_none() || !self.exits.is_empty() {
            return None;
        }
        let start = entry.0 as usize;
        let nodes = &plan.nodes[start..];
        let mut terminals = std::collections::BTreeMap::new();
        let groups = self.other_shapes.len() + 1;
        for (id, row) in &self.normal_exits {
            let values = row.iter().map(|v| (v.cell.is_none() && immediate(&v.value)).then(|| v.value.clone()))
                .collect::<Option<Vec<_>>>()?;
            terminals.insert(*id, (0, values));
        }
        for (index, group) in self.other_shapes.iter().enumerate() {
            for (id, row) in &group.exits {
                if !row.iter().all(immediate) { return None; }
                terminals.insert(*id, (index + 1, row.clone()));
            }
        }
        if terminals.len() <= groups { return None; }

        // Children precede their parents in this traversal. Reject backedges,
        // effects and mutable tests: a selected field may be evaluated later.
        type Rows = std::collections::BTreeMap<usize, Vec<Value>>;
        let mut cache = vec![Rows::new(); nodes.len()];
        let mut slots = vec![Vec::new(); groups];
        let mut arena = self.caller.expressions.borrow_mut();
        for (offset, node) in nodes.iter().enumerate().rev() {
            let absolute = start + offset;
            let id = NodeId(absolute as u32);
            let successor = |id: NodeId| {
                let i = id.0 as usize;
                (i > absolute && i < plan.nodes.len()).then(|| i - start)
            };
            let rows = match node {
                Node::RegionReturn(_) => {
                    let (group, values) = terminals.remove(&id)?;
                    Rows::from([(group, values)])
                }
                Node::Jump(next) => cache[successor(*next)?].clone(),
                Node::Branch { test, yes, no } if crate::expr::stable_request_test(&arena, test) => {
                    let mut rows = cache[successor(*yes)?].clone();
                    for (group, no_row) in &cache[successor(*no)?] {
                        if let Some(yes_row) = rows.get_mut(group) {
                            if yes_row.len() != no_row.len() { return None; }
                            for (y, n) in yes_row.iter_mut().zip(no_row) {
                                if y != n { *y = arena.select(test.clone(), y.clone(), n.clone()).ok()?; }
                            }
                        } else {
                            rows.insert(*group, no_row.clone());
                        }
                    }
                    rows
                }
                _ => return None,
            };
            // A subtree with just one possible shape can jump directly to
            // that shape's continuation. Its fields carry any remaining tests.
            if rows.len() == 1 {
                slots[*rows.first_key_value()?.0].push(id);
            }
            cache[offset] = rows;
        }
        let mut root = std::mem::take(cache.first_mut()?);
        if !terminals.is_empty() || root.len() != groups { return None; }
        slots.into_iter().enumerate().map(|(group, ids)| Some((ids, root.remove(&group)?))).collect()
    }
}

// Keep the original CFG for predicates and effects that cannot be replayed.
// Only a normal return edge writes the values consumed by its shape's successor.
pub(super) type Exits = Vec<(NodeId, Vec<Value>)>;

impl Region<'_> {
    pub(super) fn edge_partitions(&self) -> Option<Vec<Exits>> {
        if self.other_shapes.is_empty() || self.return_shape.is_none() { return None; }
        let first = self.normal_exits.iter().map(|(node, values)| {
            Some((*node, values.iter().map(|v| v.cell.is_none().then(|| v.value.clone())).collect::<Option<Vec<_>>>()?))
        }).collect::<Option<Exits>>()?;
        let groups: Vec<_> = std::iter::once(first).chain(self.other_shapes.iter().map(|g| g.exits.clone())).collect();
        if groups.iter().all(|g| g.len() == 1) { return None; }
        let arena = self.caller.expressions.borrow();
        for exits in &groups {
            let width = exits.first()?.1.len();
            if exits.iter().any(|(_, row)| row.len() != width) || width > usize::from(u8::MAX) + 1 { return None; }
            for index in 0..width {
                let mut types = Types(0);
                for (_, row) in exits {
                    let value = &row[index];
                    let ty = expr::types(value)?;
                    if ty == Types::INT { arena.integer_interval(value, 64)?; }
                    types = types.union(ty);
                }
                if !types.subset(Types::NIL.union(Types::BOOL)) && !types.subset(Types::NIL.union(Types::INT)) { return None; }
            }
        }
        Some(groups)
    }
}

pub(super) fn wire_edges(plan: &mut Plan, arena: &mut Expressions, exits: Exits, next: NodeId) -> Vec<Value> {
    let first = &exits[0].1;
    let event = arena.nodes.len() as u32;
    // Two constant tuples need one incoming Boolean. Keeping the tuple
    // alternatives in the IR lets integer operations fold before Wasm emission.
    if first.iter().all(immediate) {
        if let Some((_, second)) = exits.iter().find(|(_, row)| row != first) {
            if second.iter().all(immediate) && exits.iter().all(|(_, row)| row == first || row == second) {
                let test = arena.fresh(Expr::HandlerValue {
                    event, field: 0, encoding: None, modes: None, element: None,
                    non_ascii: None, joined_string: false, shared_heap_read: false,
                }, Types::BOOL);
                if let Value::Dynamic { id, .. } = &test { arena.return_choices.insert(*id); }
                let row = first.iter().zip(second).map(|(yes, no)|
                    arena.select(test.clone(), yes.clone(), no.clone()).expect("validated scalar return fields")
                ).collect();
                for (edge, incoming) in &exits {
                    plan.nodes[edge.0 as usize] = Node::IteratorHash {
                        action: crate::runtime_hashes::Action::HandlerValues {
                            event, values: vec![Value::Bool(incoming == first)],
                        }.into(), next,
                    };
                }
                return row;
            }
        }
    }
    let mut wires: Vec<Vec<Value>> = Vec::new();
    let mut values = Vec::with_capacity(first.len());
    let mut reads: Vec<Value> = Vec::new();
    for (i, initial) in first.iter().enumerate() {
        let incoming: Vec<_> = exits.iter().map(|(_, row)| row[i].clone()).collect();
        // Constants have no observation time. Take every dynamic value on its own edge.
        if immediate(initial) && incoming.iter().all(|v| v == initial) {
            values.push(initial.clone());
            continue;
        }
        if let Some(field) = wires.iter().position(|column| *column == incoming) {
            values.push(reads[field].clone());
            continue;
        }
        let types = incoming.iter().fold(Types(0), |t, v| t.union(expr::types(v).unwrap()));
        let raw = arena.fresh(Expr::HandlerValue {
            event, field: wires.len() as u8, encoding: None, modes: None, element: None,
            non_ascii: None, joined_string: false, shared_heap_read: false,
        }, types);
        let range = incoming.iter().filter_map(|v| arena.integer_interval(v, 64))
            .reduce(|(a, b), (c, d)| (a.min(c), b.max(d)))
            .and_then(|(low, high)| Some((i64::try_from(low).ok()?, i64::try_from(high).ok()?)));
        values.push(if let Some((low, high)) = range {
            arena.apply(PureOp::BoundedInteger { low, high }, vec![raw], types)
        } else { raw });
        reads.push(values.last().unwrap().clone());
        wires.push(incoming);
    }
    for (index, (slot, _)) in exits.into_iter().enumerate() {
        plan.nodes[slot.0 as usize] = if wires.is_empty() { Node::Jump(next) } else {
            Node::IteratorHash {
                action: crate::runtime_hashes::Action::HandlerValues {
                    event, values: wires.iter().map(|column| column[index].clone()).collect(),
                }.into(), next,
            }
        };
    }
    values
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn three_arcs_preserve_integer_bounds_and_shared_columns() {
        let mut plan = Plan::default();
        let mut arena = Expressions::default();
        let arms: Vec<_> = (1..=3).map(|n| {
            (plan.push(Node::RegionReturn(Value::Nil)), vec![Value::int(n), Value::int(n), Value::Bool(false)])
        }).collect();
        let next = plan.push(Node::Response);
        let result = wire_edges(&mut plan, &mut arena, arms.clone(), next);
        assert_eq!(result[0], result[1]);
        assert_eq!(arena.integer_interval(&result[0], 64), Some((1, 3)));
        assert_eq!(result[2], Value::Bool(false));
        for (id, row) in arms {
            let Node::IteratorHash { action, next: target } = plan.get(id) else { panic!("expected an edge write"); };
            assert_eq!(*target, next);
            assert!(matches!(action.as_ref(), crate::runtime_hashes::Action::HandlerValues { values, .. } if values == &row[..1]));
        }
    }
}
