//! Must-presence facts at entries to emitted control-flow blocks.
use crate::{
    expr::{self, Expr, Expressions, PureOp, Types},
    ids::ExprId,
    plan::{EachNode, Node},
    value::Value,
};
use std::collections::VecDeque;

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
struct Key {
    id: ExprId,
    stable: bool,
}

#[derive(Clone, Default)]
pub(crate) struct Facts(im_rc::HashMap<Key, bool>);

fn key<'a>(arena: &'a Expressions, mut value: &'a Value) -> Option<Key> {
    for _ in 0..64 {
        let Value::Dynamic { id, .. } = value else { return None };
        let stable = match arena.nodes.get(id.0 as usize)? {
            Expr::Field(_) | Expr::Parameter { .. } | Expr::HeapParameter { .. }
            | Expr::HashPairParameter { .. } | Expr::ArrayParameter { .. } => true,
            Expr::Encoded { value: source, .. } | Expr::KnownBytes { value: source, .. }
            | Expr::Copy { value: source } => {
                value = source;
                continue;
            }
            Expr::HostSlot { .. } | Expr::HashReadSlot { .. } | Expr::NativeValue { .. }
            | Expr::HandlerValue { .. } | Expr::RegionValue { .. } | Expr::Snapshot { .. }
            | Expr::CollectionSlot { .. } | Expr::EachValue { .. } => false,
            _ => return None,
        };
        return Some(Key { id: *id, stable });
    }
    None
}

enum Check<'a> {
    Present(&'a Value, bool),
    Classes(&'a Value, u16),
    NonNilOnTrue(&'a Value, &'a Value, bool),
}

fn predicate<'a>(arena: &'a Expressions, mut value: &'a Value) -> Option<(Check<'a>, bool)> {
    let mut positive = true;
    for _ in 0..64 {
        let Value::Dynamic { id, .. } = value else { return None };
        let check = match arena.nodes.get(id.0 as usize)? {
            Expr::Apply { op: PureOp::Not, args } => {
                value = &args[0];
                positive = !positive;
                continue;
            }
            Expr::Apply { op: PureOp::IsNil, args } => Check::Present(&args[0], false),
            Expr::Apply { op: PureOp::Truth, args }
                if expr::types(&args[0]).is_some_and(|types| !types.contains(Types::BOOL)) =>
                Check::Present(&args[0], true),
            Expr::TypeTest { value, accepted } => Check::Classes(value, *accepted),
            Expr::Apply { op: PureOp::Equal, args } if args[0] == Value::Nil =>
                Check::Present(&args[1], false),
            Expr::Apply { op: PureOp::Equal, args } if args[1] == Value::Nil =>
                Check::Present(&args[0], false),
            Expr::Apply { op: op @ (PureOp::Equal | PureOp::StartsWith | PureOp::EndsWith), args }
                => Check::NonNilOnTrue(&args[0], &args[1], *op == PureOp::Equal),
            _ => return None,
        };
        return Some((check, positive));
    }
    None
}

impl Facts {
    fn stable_only(&mut self) {
        self.0.retain(|key, _| key.stable);
    }

    pub(crate) fn present(&self, arena: &Expressions, value: &Value) -> Option<bool> {
        if self.0.is_empty() {
            return None;
        }
        self.0.get(&key(arena, value)?).copied()
    }

    pub(crate) fn condition(&self, arena: &Expressions, test: &Value) -> Option<bool> {
        if self.0.is_empty() {
            return None;
        }
        let (check, positive) = predicate(arena, test)?;
        let result = match check {
            Check::Present(value, sense) => self.present(arena, value)? == sense,
            Check::Classes(value, accepted) => {
                if self.present(arena, value)? {
                    // There may be several non-nil classes, including both
                    // Boolean tags. Only replace an unambiguous class test.
                    let types = expr::types(value)?;
                    let classes = expr::CLASS_DOMAINS.iter().filter(|(kind, _, _)| {
                        *kind != Types::NIL && types.contains(*kind)
                    }).fold(0, |bits, (_, bit, _)| bits | bit);
                    if classes == 0 || classes & accepted != 0 && classes & !accepted != 0 {
                        return None;
                    }
                    classes & accepted != 0
                } else {
                    accepted & 1 != 0
                }
            }
            Check::NonNilOnTrue(..) => return None,
        };
        Some(result == positive)
    }

    fn learn(&mut self, arena: &Expressions, test: &Value, truth: bool) {
        let Some((check, positive)) = predicate(arena, test) else { return };
        let truth = truth == positive;
        let (value, present) = match check {
            Check::Present(value, sense) => (value, truth == sense),
            Check::Classes(value, accepted) if truth != (accepted & 1 != 0) => (value, true),
            Check::Classes(value, accepted) if truth && accepted == 1 => (value, false),
            Check::NonNilOnTrue(left, right, equality) if truth => {
                // A true equality can compare two nils. Only learn when
                // at least one operand is statically a String.
                if expr::types(right) == Some(Types::BYTES)
                    && (equality || arena.literal_bytes(right).is_some_and(|bytes| !bytes.is_empty())) {
                    self.set(arena, left, true);
                }
                if equality && expr::types(left) == Some(Types::BYTES) {
                    self.set(arena, right, true);
                }
                return;
            }
            _ => return,
        };
        self.set(arena, value, present);
    }

    fn set(&mut self, arena: &Expressions, value: &Value, present: bool) {
        if let Some(key) = key(arena, value) {
            self.0.insert(key, present);
        }
    }

    fn intersect(&mut self, other: &Self) -> bool {
        let before = self.0.len();
        self.0.retain(|key, value| other.0.get(key) == Some(value));
        self.0.len() != before
    }
}

pub(crate) fn solve<'a>(
    arena: &Expressions,
    size: usize,
    root: usize,
    block: impl Fn(usize) -> (Option<&'a Value>, bool, Vec<usize>),
) -> Vec<Facts> {
    let mut incoming = vec![None; size];
    let mut queued = vec![false; size];
    let mut queue = VecDeque::from([root]);
    incoming[root] = Some(Facts::default());
    queued[root] = true;
    while let Some(id) = queue.pop_front() {
        queued[id] = false;
        let (test, barrier, targets) = block(id);
        let mut facts = incoming[id].as_ref().unwrap().clone();
        if barrier {
            facts.stable_only();
        }
        for (index, target) in targets.into_iter().enumerate() {
            let mut edge = facts.clone();
            if let Some(test) = test {
                edge.learn(arena, test, index == 0);
            }
            let changed = match &mut incoming[target] {
                Some(old) => old.intersect(&edge),
                slot @ None => {
                    *slot = Some(edge);
                    true
                }
            };
            if changed && !std::mem::replace(&mut queued[target], true) {
                queue.push_back(target);
            }
        }
    }
    incoming.into_iter().map(Option::unwrap_or_default).collect()
}

pub(crate) fn node(node: &Node) -> (Option<&Value>, bool) {
    match node {
        Node::Branch { test, .. } => (Some(test), false),
        Node::Jump(_) | Node::Response | Node::Exit(_) => (None, false),
        // A call, slot assignment or loop can update an activation-local
        // event. Input fields and native parameters survive these edges.
        _ => (None, true),
    }
}

pub(crate) fn callback(node: &EachNode) -> (Option<&Value>, bool) {
    match node {
        EachNode::Branch { test, .. } => (Some(test), false),
        _ => (None, true),
    }
}

#[derive(Default, serde::Serialize)]
pub struct Report {
    pub(crate) class_nil_guards_removed: usize,
    pub(crate) nil_slots: usize,
    pub(crate) nonnull_slots: usize,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        application::{Application, Response, ResponseBody, ResponseHeaders},
        ids::NodeId,
        plan::Plan,
    };

    #[test]
    fn intersects_paths_and_forgets_slots_across_redefinitions() {
        let mut arena = Expressions::default();
        let field = arena.intern(Expr::Field(b"X".to_vec()), Types::OPTIONAL_BYTES);
        let slot = arena.fresh(Expr::HashReadSlot { event: 1, types: Types::OPTIONAL_BYTES, encoding: None, environment_string: false, owned_string: false },
            Types::OPTIONAL_BYTES);
        let field_nil = arena.apply(PureOp::IsNil, vec![field.clone()], Types::BOOL);
        let slot_nil = arena.apply(PureOp::IsNil, vec![slot.clone()], Types::BOOL);
        let prefix = arena.apply(PureOp::StartsWith, vec![slot.clone(), Value::text("")], Types::BOOL);
        let facts = solve(&arena, 9, 0, |id| match id {
            0 => (Some(&field_nil), false, vec![1, 2]),
            1 => (Some(&slot_nil), false, vec![3, 4]),
            2 => (Some(&prefix), false, vec![5, 7]),
            3 => (None, true, vec![6]),
            4 => (None, false, vec![6]),
            5 | 7 => (None, true, vec![8]),
            8 => (None, true, vec![0]),
            _ => (None, false, vec![]),
        });
        assert_eq!(facts[1].condition(&arena, &field_nil), Some(true));
        assert_eq!(facts[2].condition(&arena, &field_nil), Some(false));
        assert_eq!(facts[3].present(&arena, &slot), Some(false));
        assert_eq!(facts[4].present(&arena, &slot), Some(true));
        assert_eq!(facts[5].present(&arena, &slot), None);
        assert_eq!(facts[6].present(&arena, &slot), None);
        assert_eq!(facts[6].present(&arena, &field), Some(false));
        assert_eq!(facts[0].present(&arena, &field), None);
    }

    #[test]
    fn wasm_uses_proven_absence_and_preserves_nonnull_encoding_copy() {
        let mut plan = Plan::default();
        let (field, tagged, nil, status_test) = {
            let mut arena = plan.expressions.borrow_mut();
            let field = arena.intern(Expr::Field(b"X".to_vec()), Types::OPTIONAL_BYTES);
            let tagged = arena.encoded(field.clone(), crate::expr::Encoding::Binary, Types::OPTIONAL_BYTES);
            let nil = arena.apply(PureOp::IsNil, vec![field.clone()], Types::BOOL);
            let status_test = arena.intern(Expr::TypeTest { value: tagged.clone(), accepted: 8 }, Types::BOOL);
            (field, tagged, nil, status_test)
        };
        plan.root = Some(plan.push(Node::Branch { test: nil, yes: NodeId(1), no: NodeId(2) }));
        plan.push(Node::Response);
        plan.push(Node::Branch { test: status_test, yes: NodeId(3), no: NodeId(4) });
        plan.push(Node::Response);
        plan.push(Node::Response);
        let response = |text| Some(Response {
            status: Value::int(200),
            headers: ResponseHeaders::Fields(vec![]),
            body: ResponseBody::Chunks(vec![text]),
        });
        let app = Application {
            source_records: 0, nested_shared_arrays: false, plan,
            regexp_definitions: None,
            responses: [(1, response(field)), (3, response(tagged)), (4, response(Value::text("wrong")))]
                .into_iter().collect(),
        };
        let output = crate::wasm::emit(&app).unwrap();
        assert!(output.lower_presence.class_nil_guards_removed >= 1);
        assert!(output.lower_presence.nonnull_slots >= 1);
        assert!(output.lower_presence.nil_slots >= 1);
        if let Some(directory) = std::env::var_os("CHIBURU_LOWER_PRESENCE_TEST_OBSERVATIONS") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("application.wasm"), output.wasm).unwrap();
            std::fs::write(directory.join("passes.json"), serde_json::to_vec(&output.lower_presence).unwrap()).unwrap();
        }
    }
}
