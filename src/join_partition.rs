//! Refine failed joins by a source value or an ordered effect prefix.
use crate::{
    expr::{Expr, Expressions, Types},
    ids::NodeId,
    plan::{EachNode, Node, Plan},
    runtime_hashes::Action,
    state::State,
    value::Value,
};
use indexmap::IndexMap;

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) enum Root {
    Result,
    Ivar(u64, String),
    ArrayItem(u64, usize),
    HashValue(u64, usize),
    HashKey(u64, usize),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
enum Member {
    Item(usize),
    Pointer,
    Message,
    Identity,
    Backtrace,
    Cause,
    TransferValue,
    TransferTarget,
    BlockReceiver,
    BlockIncoming,
}

impl Member {
    fn get(self, value: &Value) -> Option<&Value> {
        match (self, value) {
            (Self::Item(i), Value::Sequence(values) | Value::Record(_, values)) => values.get(i),
            (Self::Pointer, Value::Pointer { id, .. }) => Some(id),
            (Self::Message, Value::Error { message, .. }) => Some(message),
            (Self::Identity, Value::Error { identity, .. }) => Some(identity),
            (Self::Backtrace, Value::Error { backtrace, .. }) => Some(backtrace),
            (Self::Cause, Value::Error { cause, .. }) => Some(cause),
            (Self::TransferValue, Value::Transfer { value, .. }) => Some(value),
            (Self::TransferTarget, Value::Transfer { target, .. }) => Some(target),
            (Self::BlockReceiver, Value::Block { receiver, .. }) => Some(receiver),
            (Self::BlockIncoming, Value::Block { incoming, .. }) => Some(incoming),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) struct Field {
    root: Root,
    members: Vec<Member>,
}

impl Field {
    pub(crate) fn value<'a>(&self, state: &'a State, result: &'a Value) -> Option<&'a Value> {
        let value = match &self.root {
            Root::Result => Some(result),
            Root::Ivar(id, name) => state.heap.get(id)?.ivars.get(name),
            Root::ArrayItem(id, at) => state.heap.get(id)?.data.get(*at),
            Root::HashValue(id, at) => Some(&state.heap.get(id)?.pairs.get(*at)?.1),
            Root::HashKey(id, at) => Some(&state.heap.get(id)?.pairs.get(*at)?.0),
        }?;
        self.members.iter().try_fold(value, |value, member| member.get(value))
    }

    pub(crate) fn result_differences(left: &Value, right: &Value) -> Vec<Self> {
        let mut fields = Vec::new();
        Self::collect(Root::Result, left, right, &mut fields);
        fields
    }

    fn collect(root: Root, left: &Value, right: &Value, fields: &mut Vec<Self>) {
        if left != right {
            Self::collect_members(&root, left, right, &mut Vec::new(), fields);
        }
    }

    fn collect_members(
        root: &Root,
        left: &Value,
        right: &Value,
        path: &mut Vec<Member>,
        fields: &mut Vec<Self>,
    ) {
        // Try a more specific discriminator before the whole aggregate.
        let mut visit = |member: Member, a: &Value, b: &Value| {
            if a != b {
                path.push(member);
                Self::collect_members(root, a, b, path, fields);
                path.pop();
            }
        };
        let mut visit_members = |members: &[Member]| {
            for &member in members {
                visit(member, member.get(left).unwrap(), member.get(right).unwrap());
            }
        };
        match (left, right) {
            (Value::Sequence(a), Value::Sequence(b)) if a.len() == b.len() => {
                for (i, (x, y)) in a.iter().zip(b.iter()).enumerate() {
                    visit(Member::Item(i), x, y);
                }
            }
            (Value::Record(a, xs), Value::Record(b, ys)) if a == b && xs.len() == ys.len() => {
                for (i, (x, y)) in xs.iter().zip(ys.iter()).enumerate() {
                    visit(Member::Item(i), x, y);
                }
            }
            (Value::Pointer { domain: a, .. }, Value::Pointer { domain: b, .. }) if a == b => {
                visit_members(&[Member::Pointer]);
            }
            (Value::Error { class: a, cause_explicit: x, .. },
                Value::Error { class: b, cause_explicit: y, .. }) if a == b && x == y => {
                visit_members(&[Member::Message, Member::Identity, Member::Backtrace, Member::Cause]);
            }
            (Value::Transfer { kind: a, .. }, Value::Transfer { kind: b, .. }) if a == b => {
                visit_members(&[Member::TransferValue, Member::TransferTarget]);
            }
            (Value::Block { rid: a, frame: x, strict: s, copy: p, .. },
                Value::Block { rid: b, frame: y, strict: t, copy: q, .. }) if a == b && x == y && s == t && p == q => {
                visit_members(&[Member::BlockReceiver, Member::BlockIncoming]);
            }
            _ => {}
        }
        fields.push(Self { root: root.clone(), members: path.clone() });
    }

    pub(crate) fn heap_differences(left: &State, right: &State, frame: Option<u64>) -> Vec<Self> {
        let mut fields = Vec::new();
        let mut ids = left.heap.keys().copied().collect::<Vec<_>>();
        ids.sort_unstable();
        for id in ids {
            if Some(id) == frame {
                continue;
            }
            let a = &left.heap[&id];
            let Some(b) = right.heap.get(&id) else { continue };
            if a == b || a.class != b.class || a.kind != b.kind || a.default != b.default
                || a.hash_indexed != b.hash_indexed || a.hash_index != b.hash_index || a.site != b.site || a.ivars.len() != b.ivars.len()
                || a.data.len() != b.data.len() || a.pairs.len() != b.pairs.len()
            {
                continue;
            }
            let mut names = a.ivars.keys().collect::<Vec<_>>();
            names.sort_unstable();
            for name in names {
                if let Some(other) = b.ivars.get(name) {
                    Self::collect(Root::Ivar(id, name.clone()), &a.ivars[name], other, &mut fields);
                }
            }
            for (at, (x, y)) in a.data.iter().zip(&b.data).enumerate() {
                Self::collect(Root::ArrayItem(id, at), x, y, &mut fields);
            }
            for (at, ((key, x), (other, y))) in a.pairs.iter().zip(&b.pairs).enumerate() {
                Self::collect(Root::HashKey(id, at), key, other, &mut fields);
                Self::collect(Root::HashValue(id, at), x, y, &mut fields);
            }
        }
        fields
    }
}

pub(crate) fn reads_string(action: &Action, arena: &Expressions) -> bool {
    let event = match action {
        Action::Read { event, contains: false, .. } | Action::ArrayAt { event, .. }
        | Action::LastArray { event, .. } | Action::PopArray { event, .. } | Action::ShiftArray { event, .. }
        | Action::Delete { event, .. } => *event,
        _ => return false,
    };
    matches!(arena.nodes.get(event as usize),
        Some(Expr::HashReadSlot { types, .. }) if types.contains(Types::BYTES))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Prefix {
    effects: Option<usize>,
    through_read: Option<usize>,
}

impl Prefix {
    const EMPTY: Self = Self { effects: Some(0), through_read: Some(0) };

    fn intersect(self, other: Self) -> Self {
        Self {
            effects: self.effects.filter(|id| Some(*id) == other.effects),
            through_read: self.through_read.filter(|id| Some(*id) == other.through_read),
        }
    }
}

/// The graph preserves the identity and order of emitted effects. A region
/// or callback executes as one effect on its caller's path. A join of
/// different histories cannot establish a single prefix after a later read.
pub(crate) fn string_prefixes(plan: &Plan, arrivals: &[NodeId]) -> Option<Vec<Option<usize>>> {
    let arena = plan.expressions.borrow();
    let may_read = |node: &Node| match node {
        Node::IteratorHash { action, .. } => reads_string(action, &arena),
        Node::ArrayEach { iteration, .. } => {
            let mut reads = false;
            iteration.walk_nodes(&mut |node| {
                if let EachNode::Hash { action, .. } = node {
                    reads |= reads_string(action, &arena);
                }
            });
            reads
        }
        _ => false,
    };
    if !plan.nodes.iter().any(may_read) {
        return Some(vec![Some(0); arrivals.len()]);
    }
    let graph = crate::residual_cfg::Graph::new(plan).ok()?;
    let mut reads = vec![false; plan.nodes.len()];
    let mut reachable_read = vec![false; plan.nodes.len()];
    let mut paths = vec![None; plan.nodes.len()];
    for index in (0..plan.nodes.len()).rev() {
        let edges = &graph.edges[index];
        if edges.ordered().any(|edge| edge <= index) {
            return None;
        }
        reads[index] = may_read(&plan.nodes[index])
            || edges.call.is_some_and(|entry| reachable_read[entry]);
        reachable_read[index] = reads[index] || edges.next.iter().any(|&edge| reachable_read[edge]);
    }
    paths[graph.root] = Some(Prefix::EMPTY);
    for (index, node) in plan.nodes.iter().enumerate() {
        let Some(mut prefix) = paths[index] else { continue };
        let edges = &graph.edges[index];
        if let Some(callee) = edges.call {
            let slot = &mut paths[callee];
            *slot = Some(slot.map_or(prefix, |prior| prior.intersect(prefix)));
        }
        if matches!(node, Node::IteratorHash { .. } | Node::Host { .. } | Node::ArrayEach { .. }
            | Node::RackHeaders { .. } | Node::RackEncode { .. } | Node::RackResult(_)
            | Node::Region { .. })
        {
            prefix.effects = prefix.effects.map(|_| index + 1);
        }
        if reads[index] {
            prefix.through_read = prefix.effects;
        }
        for &next in &edges.next {
            let slot = &mut paths[next];
            *slot = Some(slot.map_or(prefix, |prior| prior.intersect(prefix)));
        }
    }
    Some(arrivals.iter().map(|node| paths[node.0 as usize].and_then(|path| path.through_read)).collect())
}

/// Route an existing exact group as a unit. Refuse unknown or conflicting
/// keys instead of splitting its incoming edges.
pub(crate) fn split<T, K: Eq + std::hash::Hash>(
    items: &[T],
    key: impl Fn(&T) -> Option<K>,
) -> Option<Vec<Vec<usize>>> {
    let mut groups = IndexMap::<K, Vec<usize>>::new();
    for (index, item) in items.iter().enumerate() {
        groups.entry(key(item)?).or_default().push(index);
    }
    (groups.len() > 1).then(|| groups.into_values().collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::Invocation;
    use std::rc::Rc;

    #[test]
    fn nested_fields_refine_without_using_other_members() {
        let nested = |head, tail| Value::Sequence(Rc::new(vec![Value::int(head), Value::int(tail)]));
        let a = nested(1, 10);
        let b = nested(2, 20);
        let c = nested(1, 30);
        let fields = Field::result_differences(&a, &b);
        let field = &fields[0];
        let state = State::default();
        assert_eq!(split(&[a, b, c], |value| field.value(&state, value).cloned()), Some(vec![vec![0, 2], vec![1]]));
        assert_eq!(split(&[Value::Nil], |value| field.value(&state, value).cloned()), None);
    }

    #[test]
    fn an_alternative_nested_field_can_keep_a_join_candidate() {
        let pair = |a, b| Value::Sequence(Rc::new(vec![Value::int(a), Value::int(b)]));
        let values = [pair(1, 4), pair(2, 5), pair(3, 4)];
        let fields = Field::result_differences(&values[0], &values[1]);
        let state = State::default();
        let groups = |field: &Field| split(&values, |value| field.value(&state, value).cloned());
        assert_eq!(groups(&fields[0]), Some(vec![vec![0], vec![1], vec![2]]));
        assert_eq!(groups(&fields[1]), Some(vec![vec![0, 2], vec![1]]));
    }

    #[test]
    fn runtime_read_keeps_prior_effects_and_ignores_later_effects() {
        let mut plan = Plan::default();
        let host = Rc::new(Invocation {
            event: 0, module: "fixture".into(), name: "write".into(), owner: "Host::Stdio".into(),
            args: vec![], outputs: vec![], error_start: None, error: Value::Nil, result: Value::Nil, destination: 0,
            expected_wire: None, expected_list_length: None, expected_span: None,
            codec: Default::default(), chunked_uri: false, substitution: None, continue_with: None,
        });
        plan.expressions.borrow_mut().fresh(
            Expr::HashReadSlot { event: 0, types: Types::OPTIONAL_BYTES, encoding: None, environment_string: false, owned_string: false }, Types::OPTIONAL_BYTES,
        );
        // Root branches to a read or to a Host call followed by a read.
        plan.root = Some(plan.push(Node::Branch { test: Value::Bool(true), yes: NodeId(1), no: NodeId(2) }));
        plan.push(Node::Host { call: host, success: NodeId(3), error: NodeId(7), range: NodeId(7) });
        let read = Action::Read { event: 0, hash: Value::Nil, key: Value::Nil, contains: false };
        plan.push(Node::IteratorHash { action: (read.clone()).into(), next: NodeId(4) });
        plan.push(Node::IteratorHash { action: (read).into(), next: NodeId(5) });
        plan.push(Node::IteratorHash { action: (Action::Snapshot { event: 1, value: Value::Nil }).into(), next: NodeId(6) });
        for _ in 0..3 { plan.push(Node::Response); }
        assert_eq!(string_prefixes(&plan, &[NodeId(4), NodeId(5), NodeId(6), NodeId(7)]),
            Some(vec![Some(3), Some(4), Some(3), Some(0)]));
    }
}
