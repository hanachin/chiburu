//! Canonicalize continuation tails while their values and effect sites are typed.
use crate::{expr::Expressions, ids::NodeId, plan::Node, structural_keys, value::Value};
use std::collections::BTreeMap;

#[derive(Default, serde::Serialize)]
pub(crate) struct Report {
    pub(crate) bodies: usize,
    pub(crate) blocks_before: usize,
    pub(crate) blocks_after: usize,
    pub(crate) shared_tails: usize,
    pub(crate) local_value_joins: usize,
    pub(crate) shared_terminals: usize,
    pub(crate) folded_guards: usize,
    pub(crate) specialized_call_sites: usize,
    pub(crate) specialized_bodies: usize,
    pub(crate) specialized_guards: usize,
    pub(crate) shared_reversed_branches: usize,
    pub(crate) forwarded_exceptions: usize,
    pub(crate) functions: Vec<BodyReport>,
}

#[derive(serde::Serialize)]
pub(crate) struct BodyReport {
    pub(crate) entry: Option<String>,
    pub(crate) record: u64,
    pub(crate) blocks_before: usize,
    pub(crate) blocks_after: usize,
    pub(crate) branches_after: usize,
    pub(crate) host_sites_after: usize,
}

#[derive(PartialEq, Eq, Hash)]
enum Header<'a> {
    Jump,
    Branch(structural_keys::Id),
    Return(StatusKey<'a>, structural_keys::Id),
    BoxException(StatusKey<'a>, [structural_keys::Id; 2]),
    RegionReturn(usize, structural_keys::Id),
    Host(*const crate::host::Invocation),
    Action(&'a crate::runtime_hashes::Action),
    Effect(usize),
}

#[derive(PartialEq, Eq, Hash)]
enum StatusKey<'a> {
    Fixed(u32),
    Forward(structural_keys::Id, &'a [(u32, u32)]),
}

#[derive(Clone)]
pub(crate) enum Status {
    Fixed(u32),
    Forward { source: Value, mapping: Vec<(u32, u32)> },
}

#[derive(Clone)]
pub(crate) enum Payload {
    Value(Value),
    BoxException { message: Value, backtrace: Value },
}

#[derive(Clone)]
pub(crate) struct Terminal {
    pub(crate) status: Status,
    pub(crate) payload: Payload,
}

impl Terminal {
    pub(crate) fn value(status: u32, value: Value) -> Self {
        Self { status: Status::Fixed(status), payload: Payload::Value(value) }
    }

    fn key<'a>(&'a self, keys: &mut structural_keys::Builder<'a>) -> Header<'a> {
        let status = match &self.status {
            Status::Fixed(code) => StatusKey::Fixed(*code),
            Status::Forward { source, mapping } => StatusKey::Forward(keys.value(source), mapping),
        };
        match &self.payload {
            Payload::Value(value) => Header::Return(status, keys.value(value)),
            Payload::BoxException { message, backtrace } =>
                Header::BoxException(status, [keys.value(message), keys.value(backtrace)]),
        }
    }
}

pub(crate) struct Layout {
    pub(crate) root: usize,
    pub(crate) order: Vec<usize>,
    pub(crate) edges: BTreeMap<usize, Vec<usize>>,
    pub(crate) terminals: BTreeMap<usize, Terminal>,
    pub(crate) value_joins: BTreeMap<usize, (u32, [usize; 2])>,
}

impl Layout {
    pub(crate) fn build(
        nodes: &[Node],
        root: usize,
        edges: &BTreeMap<usize, Vec<usize>>,
        enclosing: &BTreeMap<usize, Option<usize>>,
        terminals: BTreeMap<usize, Terminal>,
        arena: &Expressions,
        report: &mut Report,
        guard_values: Option<&crate::native_specialization::Guards>,
    ) -> Result<Self, String> {
        let ids: Vec<_> = edges.keys().copied().collect();
        let position: BTreeMap<_, _> = ids.iter().enumerate().map(|(i, &id)| (id, i)).collect();
        // Prove guards on the original graph first. Every pruned edge is
        // unreachable for all paths used to establish the entry facts.
        let facts = crate::lower_presence::solve(arena, nodes.len(), root, |id| {
            let (test, barrier) = crate::lower_presence::node(&nodes[id]);
            (test, barrier, edges[&id].clone())
        });
        let mut folded_guards = 0;
        let jumps: Vec<_> = ids.iter().map(|&id| match &nodes[id] {
            Node::Jump(_) if edges[&id].len() == 1 =>
                Some(position[&edges[&id][0]]),
            Node::Branch { test, .. } => {
                let call_site_value = guard_values.and_then(|guards| guards.get(&id).copied());
                report.specialized_guards += usize::from(call_site_value.is_some());
                let known = call_site_value.or_else(|| match test {
                    Value::Bool(_) | Value::Nil => test.truth_known(),
                    _ => facts[id].condition(arena, test),
                });
                known.map(|truth| {
                    folded_guards += 1;
                    position[&edges[&id][usize::from(!truth)]]
                })
            }
            _ => None,
        }).collect();
        let destinations = crate::cfg_cleanup::destinations(&jumps);
        let mut keys = structural_keys::Builder::default();
        let mut reversed = vec![false; ids.len()];
        let headers: Vec<_> = ids.iter().enumerate().map(|(index, &id)| {
            if jumps[index].is_some() { return Header::Jump; }
            match &nodes[id] {
                Node::Jump(_) => Header::Jump,
                Node::Branch { test, .. } => {
                    let (key, swap) = keys.branch(arena, test);
                    reversed[index] = swap;
                    Header::Branch(key)
                }
                Node::RegionReturn(value) => {
                    let owner = enclosing[&id].expect("checked native region return");
                    Header::RegionReturn(owner, keys.value(value))
                }
                Node::Exit(_) => terminals[&id].key(&mut keys),
                Node::Host { call, .. } => Header::Host(std::rc::Rc::as_ptr(call)),
                Node::IteratorHash { action, .. } => Header::Action(action),
                // Allocations, callbacks and regions with distinct event sites
                // remain distinct. Action keys include the event when present.
                _ => Header::Effect(id),
            }
        }).collect();
        let mut successors: Vec<_> = ids.iter().enumerate().map(|(index, id)| {
            if let Some(target) = jumps[index] { return vec![destinations[target]]; }
            let mut targets: Vec<_> = edges[id].iter().map(|target| destinations[position[target]]).collect();
            if reversed[index] { targets.swap(0, 1); }
            targets
        }).collect();
        let partition = crate::cfg_partition::refine(&headers, &successors)?;
        let canonical = |index: usize| partition.representatives[partition.colors[index]];
        report.shared_reversed_branches += reversed.iter().enumerate().filter(|&(index, &swap)| {
            matches!(headers[index], Header::Branch(_)) && swap != reversed[canonical(index)]
        }).count();
        for (targets, swap) in successors.iter_mut().zip(reversed) {
            if swap {
                targets.swap(0, 1);
            }
        }

        let root = ids[canonical(destinations[position[&root]])];
        let mut reachable = BTreeMap::new();
        let mut pending = vec![root];
        let mut incoming = BTreeMap::<usize, usize>::new();
        while let Some(id) = pending.pop() {
            if reachable.contains_key(&id) {
                continue;
            }
            let mut targets: Vec<_> = successors[position[&id]].iter()
                .map(|&target| ids[canonical(target)]).collect();
            if matches!(nodes[id], Node::Branch { .. }) && targets.len() == 2 && targets[0] == targets[1] {
                targets.pop();
            }
            for &target in &targets {
                *incoming.entry(target).or_default() += 1;
                pending.push(target);
            }
            reachable.insert(id, targets);
        }

        let shared_tails = ids.len() - reachable.len();
        let shared_terminals = terminals.keys().filter(|id| !reachable.contains_key(id)).count();
        let mut value_joins = BTreeMap::new();
        for (&id, targets) in &reachable {
            let &[yes, no] = targets.as_slice() else { continue };
            if !matches!(nodes[id], Node::Branch { .. }) ||
                incoming[&yes] != 1 || incoming[&no] != 1 {
                continue;
            }
            if let (Some(left), Some(right)) = (terminals.get(&yes), terminals.get(&no)) {
                let (Status::Fixed(left_code), Status::Fixed(right_code)) =
                    (&left.status, &right.status) else { continue; };
                if left_code == right_code
                    && matches!((&left.payload, &right.payload), (Payload::Value(_), Payload::Value(_)))
                {
                    value_joins.insert(id, (*left_code, [yes, no]));
                }
            }
        }
        for (&id, &(_, [yes, no])) in &value_joins {
            reachable.get_mut(&id).unwrap().clear();
            reachable.remove(&yes);
            reachable.remove(&no);
        }
        let order: Vec<_> = reachable.keys().copied().collect();
        report.bodies += 1;
        report.blocks_before += ids.len();
        report.blocks_after += reachable.len();
        report.shared_tails += shared_tails;
        report.local_value_joins += value_joins.len();
        report.shared_terminals += shared_terminals;
        report.folded_guards += folded_guards;
        report.forwarded_exceptions += order.iter().filter(|id|
            terminals.get(id).is_some_and(|terminal| matches!(terminal.status, Status::Forward { .. }))).count();
        Ok(Self { root, order, edges: reachable, terminals, value_joins })
    }

    pub(crate) fn targets(&self, id: usize) -> impl Iterator<Item = NodeId> + '_ {
        self.edges[&id].iter().map(|&target| NodeId(target as u32))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{machine::Completion, plan::Exit, state::State};
    use std::rc::Rc;

    fn branch(test: Value, yes: u32, no: u32) -> Node {
        Node::Branch { test, yes: NodeId(yes), no: NodeId(no) }
    }

    fn returned(value: i64) -> Node {
        Node::Exit(Rc::new(Exit {
            completion: Completion::Return(Value::int(value)),
            state: State::default(),
            effects: vec![],
        }))
    }

    #[test]
    fn boxed_exception_exits_keep_the_status_and_trace() {
        let nodes = [branch(Value::Environment, 1, 2), returned(7), returned(8)];
        let edges = [(0, vec![1, 2]), (1, vec![]), (2, vec![])].into_iter().collect();
        let boxed = |status, trace| Terminal {
            status: Status::Fixed(status), payload: Payload::BoxException { message: Value::text("raised"), backtrace: trace },
        };
        for (status, trace, should_share) in [
            (1, Value::Nil, true), (2, Value::Nil, false), (1, Value::int(42), false),
        ] {
            let terminals = [(1, boxed(1, Value::Nil)), (2, boxed(status, trace))].into_iter().collect();
            let mut report = Report::default();
            let layout = Layout::build(&nodes, 0, &edges, &BTreeMap::new(), terminals, &Expressions::default(), &mut report, None).unwrap();
            assert_eq!(report.shared_terminals, usize::from(should_share));
            assert_eq!(layout.edges[&0].len(), if should_share { 1 } else { 2 });
        }
    }

    #[test]
    fn combines_equal_tails_and_selects_only_one_return_value() {
        let nodes = [
            branch(Value::Environment, 1, 2),
            branch(Value::Environment, 3, 4),
            branch(Value::Environment, 5, 6),
            returned(7), returned(8), returned(7), returned(8),
        ];
        let edges = [
            (0, vec![1, 2]), (1, vec![3, 4]), (2, vec![5, 6]),
            (3, vec![]), (4, vec![]), (5, vec![]), (6, vec![]),
        ].into_iter().collect();
        let returns: BTreeMap<_, _> = [
            (3, Terminal::value(0, Value::int(7))), (4, Terminal::value(0, Value::int(8))),
            (5, Terminal::value(0, Value::int(7))), (6, Terminal::value(0, Value::int(8))),
        ].into_iter().collect();

        let mut report = Report::default();
        let cfg = Layout::build(
            &nodes, 0, &edges, &BTreeMap::new(), returns.clone(), &Expressions::default(), &mut report,
            None,
        ).unwrap();
        assert_eq!(cfg.order, [0, 1]);
        assert_eq!(cfg.edges[&0], [1]);
        assert_eq!(cfg.value_joins[&1], (0, [3, 4]));
        assert_eq!(report.shared_tails, 3);
        assert_eq!(report.local_value_joins, 1);

        let mut unlike_status = returns;
        unlike_status.get_mut(&4).unwrap().status = Status::Fixed(1);
        unlike_status.get_mut(&6).unwrap().status = Status::Fixed(1);
        let cfg = Layout::build(
            &nodes, 0, &edges, &BTreeMap::new(), unlike_status, &Expressions::default(), &mut Report::default(),
            None,
        ).unwrap();
        assert!(cfg.value_joins.is_empty());
        assert_eq!(cfg.edges[&1], [3, 4]);
    }

    #[test]
    fn removes_proven_branch_arms_before_structuring_the_function() {
        use crate::expr::{Expr, PureOp, Types};
        let mut arena = Expressions::default();
        let field = arena.intern(Expr::Field(b"x".to_vec()), Types::OPTIONAL_BYTES);
        let test = arena.intern(Expr::Apply { op: PureOp::IsNil, args: vec![field] }, Types::BOOL);
        let nodes = [
            branch(test.clone(), 1, 2),
            branch(test, 3, 4),
            branch(Value::Bool(false), 4, 5),
            returned(1), returned(2), returned(3),
        ];
        let edges = [(0, vec![1, 2]), (1, vec![3, 4]), (2, vec![4, 5]),
            (3, vec![]), (4, vec![]), (5, vec![])].into_iter().collect();
        let terminals = [(3, Terminal::value(0, Value::int(1))), (4, Terminal::value(0, Value::int(2))),
            (5, Terminal::value(1, Value::int(3)))].into_iter().collect();
        let mut report = Report::default();
        let cfg = Layout::build(&nodes, 0, &edges, &BTreeMap::new(), terminals, &arena, &mut report, None).unwrap();
        assert_eq!(report.folded_guards, 2);
        assert_eq!(cfg.edges[&0], [3, 5]);
        assert_eq!(cfg.order, [0, 3, 5]);
    }
}
