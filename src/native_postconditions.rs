//! Must-write facts for normal returns of a stable native body.
use crate::{
    expr::{self, Expr, Expressions, Types},
    ids::ExprId,
    plan::{Node, Plan},
    residual_cfg::normal_returns,
    runtime_hashes::Action,
    value::Value,
};
use serde::Serialize;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(crate) enum Key {
    Nil,
    Bytes(Vec<u8>),
    Utf8(Vec<u8>),
}

impl Key {
    pub(crate) fn from_value(arena: &Expressions, value: &Value) -> Option<Self> {
        if *value == Value::Nil {
            return Some(Self::Nil);
        }
        if let Some(bytes) = arena.literal_bytes(value).filter(|bytes| bytes.is_ascii()) {
            return Some(Self::Bytes(bytes));
        }
        let (bytes, mode) = arena.literal_content(value)?;
        if bytes.is_ascii() {
            Some(Self::Bytes(bytes))
        } else if mode == expr::Encoding::Utf8 && std::str::from_utf8(&bytes).is_ok() {
            Some(Self::Utf8(bytes))
        } else {
            None
        }
    }

    /// Possible Ruby Hash keys of an ordered expression. A budget limits
    /// nested table lookups and choices. An unknown arm loses the proof.
    pub(crate) fn candidates(arena: &Expressions, value: &Value) -> Option<BTreeSet<Self>> {
        fn visit(arena: &Expressions, value: &Value, budget: &mut usize) -> Option<BTreeSet<Key>> {
            *budget = budget.checked_sub(1)?;
            if let Some(key) = Key::from_value(arena, value) {
                return Some(BTreeSet::from([key]));
            }
            let Value::Dynamic { id, types } = value else { return None };
            if arena.mutable_string_content(value) { return None; }
            let mut result = match arena.nodes.get(id.0 as usize)? {
                Expr::Snapshot { value, .. } | Expr::Copy { value } => visit(arena, value, budget)?,
                Expr::Apply { op: expr::PureOp::ArrayAt, .. } => {
                    let pair = arena.hash_pair_origin(value, 0)?;
                    let Expr::HashPairParameter { ascii_keys, .. } = &arena.nodes[pair.0 as usize] else { return None };
                    ascii_keys.as_ref()?.iter().cloned().map(Key::Bytes).collect()
                }
                Expr::Apply { op: op @ (expr::PureOp::Downcase | expr::PureOp::Upcase |
                    expr::PureOp::UnicodeCase { .. } | expr::PureOp::CapitalizeAscii | expr::PureOp::SwapcaseAscii), args } => {
                    let [source] = args.as_slice() else { return None };
                    visit(arena, source, budget)?.into_iter().map(|key| {
                        let Key::Bytes(mut bytes) = key else { return None };
                        crate::string_transforms::map_ascii_case(op, &mut bytes)?;
                        Some(Key::Bytes(bytes))
                    }).collect::<Option<_>>()?
                }
                Expr::FiniteStringLookup { key, entries, .. } => {
                    visit(arena, key, budget)?.into_iter().map(|key| {
                        let Key::Bytes(bytes) = key else { return Some(Key::Nil) };
                        match entries.iter().find(|(candidate, _)| candidate == &bytes) {
                            Some((_, v)) => Key::from_value(arena, v),
                            None => Some(Key::Nil),
                        }
                    }).collect::<Option<_>>()?
                }
                Expr::Select { yes, no, .. } => {
                    let mut keys = visit(arena, yes, budget)?;
                    keys.extend(visit(arena, no, budget)?);
                    keys
                }
                _ => return None,
            };
            if !types.contains(Types::NIL) { result.remove(&Key::Nil); }
            (result.len() <= crate::hash_read_facts::Facts::KEY_LIMIT).then_some(result)
        }
        visit(arena, value, &mut 64)
    }

}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Writes(BTreeMap<(usize, Key), Types>);

impl Writes {
    fn intersect(&mut self, other: &Self) {
        self.0.retain(|key, types| {
            let Some(other) = other.0.get(key) else { return false };
            *types = types.union(*other);
            true
        });
    }

    fn action(&mut self, action: &Action, arena: &Expressions, parameters: &[ExprId]) {
        match action {
            Action::Write { hash, pair, .. } => {
                let Value::Dynamic { id, .. } = pair else { self.0.clear(); return };
                let Some(Expr::ArrayLiteral { items }) = arena.nodes.get(id.0 as usize) else {
                    self.0.clear();
                    return;
                };
                let [key, value] = items.as_slice() else { self.0.clear(); return };
                let Some(key) = Key::from_value(arena, key) else { self.0.clear(); return };
                // Different formals can refer to the same table.
                self.0.retain(|(_, earlier), _| *earlier != key);
                let Value::Dynamic { id, .. } = hash else { return };
                if let (Some(slot), Some(types)) = (
                    parameters.iter().position(|formal| formal == id),
                    expr::types(value).filter(|types| *types != Types(0)),
                ) {
                    self.0.insert((slot, key), types);
                }
            }
            Action::NativeCall { .. } | Action::Delete { .. } | Action::ShiftHash { .. } | Action::Clear { .. }
            | Action::WriteBinding { .. } | Action::DeleteBinding { .. }
            | Action::Merge { .. } | Action::ClearArray { .. } | Action::ConcatArray { .. } | Action::PushArray { .. } | Action::PopArray { .. } | Action::ShiftArray { .. }
            | Action::EditArray { .. } => self.0.clear(),
            _ => {}
        }
    }

    pub(crate) fn collect(plan: &Plan, parameters: &[ExprId]) -> Self {
        if !plan.nodes.iter().any(|node| matches!(node, Node::IteratorHash { action, .. } if matches!(action.as_ref(), Action::Write { .. }))) {
            return Self::default();
        }
        let arena = plan.expressions.borrow();
        normal_returns(plan, |facts: &mut Self, node| {
            match node {
                Node::IteratorHash { action, .. } => facts.action(action, &arena, parameters),
                Node::Region { .. } | Node::ArrayEach { .. } => {
                    // A call or a runtime loop may invalidate a prior write.
                    // A loop's own writes cannot establish a fact at exit.
                    facts.0.clear();
                }
                _ => {}
            }
        }, Self::intersect)
    }

    pub(crate) fn bind(&self, arguments: &[Value]) -> Vec<(Value, Key, Types)> {
        self.0.iter().filter_map(|((slot, key), types)| {
            let value = arguments.get(*slot)?;
            let hashes = Types::HASH.union(Types::QUERY_PARAMS).union(Types::INDIFFERENT_HASH);
            expr::types(value).filter(|kind| *kind != Types(0) && kind.subset(hashes))?;
            Some((value.clone(), key.clone(), *types))
        }).collect()
    }

    pub(crate) fn report<'a>(&self, receiver: bool, classes: &'a crate::runtime_classes::RuntimeClasses) -> Vec<Fact<'a>> {
        self.0.iter().map(|((slot, key), types)| Fact {
            argument: slot.checked_sub(usize::from(receiver)),
            key_hex: match key {
                Key::Nil => None,
                Key::Bytes(bytes) | Key::Utf8(bytes) => Some(crate::value::hex(bytes)),
            },
            classes: classes.iter()
                .filter_map(|(kind, _, class)| types.contains(kind).then_some(class))
                .collect(),
        }).collect()
    }
}

#[derive(Serialize)]
pub(crate) struct Fact<'a> {
    argument: Option<usize>,
    key_hex: Option<String>,
    classes: Vec<&'a str>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::machine::Completion;
    use crate::{ids::{LoopId, NodeId}, plan::Exit, state::State};
    use std::rc::Rc;

    fn terminal(completion: Completion) -> Node {
        Node::Exit(Rc::new(Exit { completion, state: State::default(), effects: vec![] }))
    }

    fn write(plan: &Plan, hash: &Value, key: Value, value: Value, next: u32) -> Node {
        let pair = plan.expressions.borrow_mut().fresh(Expr::ArrayLiteral { items: vec![key, value] }, Types::ARRAY);
        Node::IteratorHash { action: (Action::Write {
            hash: hash.clone(), pair, current_key: None, allocations: vec![],
        }).into(), next: NodeId(next) }
    }

    fn formal(plan: &Plan) -> (ExprId, Value) {
        let value = plan.expressions.borrow_mut().fresh(Expr::HeapParameter { values: Types::OPTIONAL_BYTES }, Types::HASH);
        let Value::Dynamic { id, .. } = value else { unreachable!() };
        (id, value)
    }

    #[test]
    fn joins_normal_writes_and_discards_exception_paths() {
        let mut plan = Plan::default();
        let (id, hash) = formal(&plan);
        let key = Value::text("k");
        plan.root = Some(plan.push(Node::Branch { test: Value::Bool(false), yes: NodeId(1), no: NodeId(2) }));
        plan.push(write(&plan, &hash, key.clone(), Value::text("a"), 3));
        plan.push(write(&plan, &hash, key.clone(), Value::Nil, 4));
        plan.push(terminal(Completion::Return(Value::Nil)));
        plan.push(terminal(Completion::Return(Value::Nil)));
        let known = |plan: &Plan| Writes::collect(plan, &[id]).0.get(&(0, Key::Bytes(b"k".to_vec()))).copied();
        assert_eq!(known(&plan), Some(Types::OPTIONAL_BYTES));
        plan.nodes[4] = terminal(Completion::Raise(Value::error("RuntimeError")));
        assert_eq!(known(&plan), Some(Types::BYTES));
        plan.nodes[2] = Node::Jump(NodeId(3));
        assert_eq!(known(&plan), None);
    }

    #[test]
    fn aliases_and_loop_bypass_kill_must_facts() {
        let mut plan = Plan::default();
        let (id, hash) = formal(&plan);
        let (other_id, other) = formal(&plan);
        plan.root = Some(plan.push(write(&plan, &hash, Value::Nil, Value::text("a"), 1)));
        plan.push(write(&plan, &other, Value::text(""), Value::text("b"), 2));
        plan.push(terminal(Completion::Return(Value::Nil)));
        assert_eq!(Writes::collect(&plan, &[id, other_id]).0.len(), 2);
        plan.nodes[1] = write(&plan, &other, Value::Nil, Value::text("b"), 2);
        let writes = Writes::collect(&plan, &[id, other_id]);
        assert!(!writes.0.contains_key(&(0, Key::Nil)));
        assert!(writes.0.contains_key(&(1, Key::Nil)));
        let loop_id = LoopId(1);
        plan.nodes[0] = Node::Loop { id: loop_id, array: Value::Nil, reverse: false, body: NodeId(1), next: NodeId(2) };
        plan.nodes[1] = write(&plan, &hash, Value::Nil, Value::text("a"), 3);
        plan.push(Node::LoopNext { id: loop_id, state: Rc::new(State::default()), effects: vec![] });
        assert!(Writes::collect(&plan, &[id, other_id]).0.is_empty());
    }
}
