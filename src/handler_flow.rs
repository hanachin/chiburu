//! Coalesce identical continuations reached through Ruby unwinding.
use std::{cell::OnceCell, rc::Rc};

use crate::{
    concrete_exception_phi as exception_phi,
    expr::Types,
    ids::NodeId,
    machine::Machine,
    plan::{Node, Plan},
    state::State,
    value::Value,
};

const PENDING_LIMIT: usize = 256;
const SIBLING_SCAN_LIMIT: usize = 64;

struct Point {
    // Forks retain this token. Separate calls can reuse the same heap id.
    owner: Rc<()>,
    handler: usize,
    index: usize,
    handled: Vec<usize>,
}

impl Point {
    fn new(machine: &Machine, handler: usize) -> Self {
        let frame = machine.stack.last().expect("handler activation");
        let mut handled: Vec<_> = frame.handled.iter().copied().collect();
        handled.sort_unstable();
        Self { owner: frame.identity.clone(), handler, index: frame.pc, handled }
    }

    // A sibling can still raise through a nested call. Use the owning
    // activation and protection interval, independent of dequeue order.
    fn reachable(&self, owner: &Machine, sibling: &Machine) -> bool {
        let depth = owner.stack.len();
        let Some(frame) = sibling.stack.get(depth - 1)
            .filter(|f| Rc::ptr_eq(&f.identity, &self.owner)) else { return false };
        let protected = &frame.record.catch_handlers[self.handler];
        (sibling.stack.len() == depth && sibling.handler_arrival == Some(self.handler))
            || (!frame.handled.contains(&self.handler)
                && frame.record.instructions.get(frame.pc).is_some_and(|row|
                    (protected.begin..protected.end).contains(&row.pc)))
    }

    fn same(&self, other: &Self) -> bool {
        Rc::ptr_eq(&self.owner, &other.owner)
            && (self.handler, self.index, &self.handled) == (other.handler, other.index, &other.handled)
    }
}

struct Arrival {
    slot: NodeId,
    point: Point,
    producer: u64,
    machine: Machine,
    projected: OnceCell<Option<Box<Machine>>>,
}

impl Arrival {
    // Neither the exception payload nor removing dead temporaries can
    // change these parts of the state. Reject incompatible predecessors
    // before projecting the heap or partitioning exception payloads.
    fn compatible(&self, other: &Self) -> bool {
        let (left, right) = (&self.machine.state, &other.machine.state);
        self.point.same(&other.point) && left.code == right.code
            && left.env == right.env && left.env_presence == right.env_presence
    }

    // Partitioning can leave this arrival queued for many more join attempts.
    // Its roots and heap stay fixed until removal. Keep the original for
    // resumption and discard the projection when the arrival leaves the queue.
    fn projected(&self, scan: &mut crate::reference_scan::Scan) -> Option<&Machine> {
        self.projected.get_or_init(|| project_for_join(&self.machine, scan).map(Box::new))
            .as_deref()
    }

    fn join_input(&self, scan: &mut crate::reference_scan::Scan) -> &Machine {
        self.projected(scan).unwrap_or(&self.machine)
    }
}

/// Bind scalar inputs before comparing exception payloads. Pending exceptions,
/// aliases, object layout and saved control contexts still pass through the
/// regular handler proof. Keep assignments in a separate event so exception
/// records retain their field numbering.
fn with_inputs<T>(
    arrivals: &[&Machine], merge: impl Fn(&[&Machine]) -> Option<T>,
) -> Option<(T, Vec<crate::runtime_hashes::Action>)> {
    if let Some(exact) = merge(arrivals) { return Some((exact, vec![])); }
    let first = *arrivals.first()?;
    let attempts = first.native_admission.borrow().extended_continuation_joins.clone()?;
    if arrivals.iter().any(|m| m.pure_array_callback || m.region_materializations.is_some()
        || !m.effects.is_empty() || !Rc::ptr_eq(&m.expressions, &first.expressions))
    { return None; }
    let start = first.expressions.borrow().nodes.len();
    let result = crate::value_join::handler_inputs(arrivals).and_then(|(machines, actions)| {
        merge(&machines.iter().collect::<Vec<_>>()).map(|joined| (joined, actions))
    });
    if result.is_some() {
        attempts.update(|n| n + 1);
    } else if first.expressions.borrow().nodes.len() > start {
        first.expressions.borrow_mut().truncate(start);
    }
    result
}

#[derive(Default)]
pub(crate) struct Queue(Vec<Arrival>);

impl Queue {
    pub(crate) fn is_empty(&self) -> bool { self.0.is_empty() }

    // Remember the oldest protected sibling. Its successors may leave
    // the interval and unwind back through another handler. Wait for that
    // generation to drain, even if its jobs rotate through the queue.
    pub(crate) fn producer<'a>(
        &self, machine: &Machine, handler: usize, siblings: impl Iterator<Item = (u64, &'a Machine)>,
    ) -> Option<u64> {
        if self.0.len() >= PENDING_LIMIT || machine.stack.is_empty() { return None; }
        let point = Point::new(machine, handler);
        let pending = self.0.iter().filter(|arrival| arrival.point.same(&point)).map(|a| a.producer);
        let reachable = siblings.take(SIBLING_SCAN_LIMIT)
            .filter(|(_, sibling)| point.reachable(machine, sibling)).map(|(ticket, _)| ticket);
        pending.chain(reachable).min()
    }

    pub(crate) fn suspend(&mut self, slot: NodeId, handler: usize, producer: u64, machine: Machine) {
        let point = Point::new(&machine, handler);
        for a in self.0.iter_mut().filter(|a| a.point.same(&point)) { a.producer = producer; }
        self.0.push(Arrival { slot, point, producer, machine, projected: OnceCell::new() });
    }

    pub(crate) fn resume(
        &mut self, plan: &mut Plan, ready: impl Iterator<Item = u64>,
    ) -> Option<(NodeId, Machine)> {
        if self.0.is_empty() { return None; }
        let newest = ready.max();
        let (index, _) = self.0.iter().enumerate()
            .filter(|(_, arrival)| newest.is_none_or(|ticket| ticket < arrival.producer))
            .min_by(|(_, left), (_, right)| {
                // A suspended callee's handler can still unwind to a caller.
                let key = |arrival: &Arrival| (std::cmp::Reverse(arrival.machine.stack.len()),
                    arrival.point.handled.len(), arrival.point.index);
                key(left).cmp(&key(right))
                    .then_with(|| left.point.handled.cmp(&right.point.handled))
                    .then_with(|| left.slot.0.cmp(&right.slot.0))
            })?;
        // Both phi builders need a detachable pending exception. No
        // partition of these arrivals can change the anchor's frame.
        if exception_phi::detachable(&self.0[index].machine) {
            if let Some(merged) = self.merge_exceptions(plan, index)
                .or_else(|| self.merge_native_exceptions(plan, index))
            {
                return Some(merged);
            }
        }
        let mut first = self.0.swap_remove(index);
        let mut predecessors = vec![first.slot];
        self.0.retain(|arrival| {
            if !arrival.compatible(&first) {
                return true;
            }
            let Some(shared) = share(&first, arrival) else {
                return true;
            };
            first.projected.take();
            first.machine = shared;
            predecessors.push(arrival.slot);
            false
        });
        let slot = if predecessors.len() == 1 {
            first.slot
        } else {
            let next = plan.push(Node::Response);
            plan.merged_handler_arrivals += (predecessors.len() - 1) as u64;
            for predecessor in predecessors {
                plan.nodes[predecessor.0 as usize] = Node::Jump(next);
            }
            next
        };
        Some((slot, first.machine))
    }

    fn publish(&mut self, plan: &mut Plan, indices: &[usize],
        assignments: Vec<crate::runtime_hashes::Action>, inputs: Vec<crate::runtime_hashes::Action>,
    ) -> NodeId {
        assert_eq!(assignments.len(), indices.len());
        assert!(inputs.is_empty() || inputs.len() == indices.len());
        if !inputs.is_empty() {
            let frame = self.0[indices[0]].machine.stack.last().unwrap();
            plan.continuation_boundary_diagnostics.record((frame.record.id, frame.pc),
                crate::join_diagnostics::Status::Joined, "joined_handler_inputs", &[indices.len()]);
        }
        // The residual graph is in topological order. Allocate every
        // intermediate edge before reserving the shared handler entry.
        let mut slots: Vec<_> = indices.iter().map(|&i| self.0[i].slot).collect();
        for (slot, input) in slots.iter_mut().zip(inputs) {
            let next = plan.push(Node::Response);
            plan.nodes[slot.0 as usize] = Node::IteratorHash { action: input.into(), next };
            *slot = next;
        }
        let target = plan.push(Node::Response);
        for (slot, action) in slots.into_iter().zip(assignments) {
            plan.nodes[slot.0 as usize] = Node::IteratorHash { action: action.into(), next: target };
        }
        let mut index = 0;
        self.0.retain(|_| {
            let keep = !indices.contains(&index);
            index += 1;
            keep
        });
        target
    }

    fn merge_native_exceptions(&mut self, plan: &mut Plan, first: usize) -> Option<(NodeId, Machine)> {
        let anchor = &self.0[first];
        if !crate::exception_phi::candidate(&anchor.machine) {
            return None;
        }
        let mut indices = vec![first];
        indices.extend(self.0.iter().enumerate().filter_map(|(index, arrival)| {
            (index != first && arrival.compatible(anchor)
                && crate::exception_phi::candidate(&arrival.machine)).then_some(index)
        }));
        if indices.len() < 2 {
            return None;
        }
        let mut scan = crate::reference_scan::Scan::default();
        let arrivals = indices.iter().map(|&index| self.0[index].join_input(&mut scan)).collect::<Vec<_>>();
        let ((mut machine, assignments, values), inputs) = with_inputs(&arrivals, |rows|
            crate::exception_phi::merge(anchor.point.handler, rows))?;
        machine.state.next_id = indices.iter().map(|&i| self.0[i].machine.state.next_id).max()?;
        let frame = machine.stack.last()?;
        plan.merged_handler_arrivals += (indices.len() - 1) as u64;
        plan.continuation_boundary_diagnostics.record((frame.record.id, frame.pc),
            crate::join_diagnostics::Status::Joined, "native_exception_phi", &[values]);
        let target = self.publish(plan, &indices, assignments, inputs);
        Some((target, machine))
    }

    fn merge_exceptions(&mut self, plan: &mut Plan, first: usize) -> Option<(NodeId, Machine)> {
        use crate::join_partition::{self, Field};
        let anchor = &self.0[first];
        let frame = anchor.machine.stack.last()?;
        let handler = anchor.point.handler;
        let class = exception_phi::class(&anchor.machine)?;
        let mut indices = vec![first];
        indices.extend(self.0.iter().enumerate().filter_map(|(index, arrival)| {
            (index != first && arrival.compatible(anchor)
                && exception_phi::class(&arrival.machine).as_ref() == Some(&class)).then_some(index)
        }));
        if indices.len() < 2 || indices.iter().all(|&index| {
            exception_phi::pending(&self.0[index].machine) == exception_phi::pending(&anchor.machine)
                && self.0[index].machine.state.heap.ptr_eq(&anchor.machine.state.heap)
        }) {
            return None;
        }
        let mut scan = crate::reference_scan::Scan::default();
        let mut partitioned = false;
        let mut tried_string_prefix = false;
        let ((mut machine, assignments), inputs) = loop {
            let machines = indices.iter().map(|&index| {
                self.0[index].join_input(&mut scan)
            }).collect::<Vec<_>>();
            if let Some(result) = with_inputs(&machines, |rows| exception_phi::merge(handler, rows)) {
                break result;
            }
            if machines.len() == 2 {
                return None;
            }
            let prefixes = if tried_string_prefix {
                None
            } else {
                tried_string_prefix = true;
                let slots = indices.iter().map(|&index| self.0[index].slot).collect::<Vec<_>>();
                join_partition::string_prefixes(plan, &slots).and_then(|prefixes| {
                    // Identical states may have arrived through several paths.
                    // Only refine when all paths in such a group agree.
                    if (0..indices.len()).any(|i| (0..i).any(|j| {
                        prefixes[i] != prefixes[j]
                            && self.0[indices[i]].machine.state == self.0[indices[j]].machine.state
                            && self.0[indices[i]].machine.same_handler_continuation(&self.0[indices[j]].machine)
                    })) {
                        return None;
                    }
                    join_partition::split(&prefixes, |prefix| *prefix)
                })
            };
            let anchor_group = |groups: Vec<Vec<usize>>| {
                groups.into_iter().next().filter(|group| group.len() > 1)
            };
            let selected = prefixes.and_then(anchor_group).or_else(|| {
                let first = exception_phi::pending(&anchor.machine)?;
                let mut tried = std::collections::HashSet::new();
                let fields = machines.iter().skip(1).flat_map(|m| {
                    Field::heap_differences(&anchor.machine.state, &m.state, frame.frame.local().ok())
                }).chain(machines.iter().skip(1).filter_map(|m| exception_phi::pending(m))
                    .flat_map(|other| Field::result_differences(first, other)));
                fields.filter(|field| tried.insert(field.clone())).find_map(|field| {
                    join_partition::split(&machines, |m| field.value(&m.state, exception_phi::pending(m)?))
                        .and_then(anchor_group)
                })
            })?;
            partitioned = true;
            indices = selected.into_iter().map(|index| indices[index]).collect();
        };
        machine.state.next_id = indices.iter().map(|&i| self.0[i].machine.state.next_id).max()?;
        let site = (frame.record.id, frame.pc);
        plan.merged_handler_arrivals += (indices.len() - 1) as u64;
        plan.continuation_boundary_diagnostics.record(site, crate::join_diagnostics::Status::Joined,
            "concrete_exception_phi", &[]);
        if partitioned {
            plan.continuation_boundary_diagnostics.record(site, crate::join_diagnostics::Status::Joined,
                "handler_failure_partition", &[]);
        }
        let target = self.publish(plan, &indices, assignments, inputs);
        Some((target, machine))
    }
}

pub(crate) fn common_predicates(state: &mut State, other: &State) {
    // A Boolean alias recorded as an assumption expresses a fact about a test.
    // Keep every other alias for comparison.
    state.aliases.retain(|key, value| {
        !matches!(
            (key, value),
            (
                Value::Dynamic {
                    types: Types::BOOL,
                    ..
                },
                Value::Bool(_)
            )
        ) || state.assumptions.get(key) != Some(value)
            || other.aliases.get(key) == Some(value)
    });
    state
        .assumptions
        .retain(|key, value| other.assumptions.get(key) == Some(value));
}

pub(crate) fn trim_dead(machine: &mut Machine) -> Option<()> {
    let frame = machine.stack.last()?;
    let live = machine.register_liveness(frame)?;
    let frame = machine.stack.last_mut()?;
    if crate::frame_liveness::clear_dead(&mut frame.registers, live.before.get(frame.pc)?) {
        machine.flush().ok()?;
    }
    Some(())
}

/// Retain the handler's entry identities and everything reachable from its
/// continuation. A probe that fails to join leaves the original arrival intact.
fn project_for_join(machine: &Machine, scan: &mut crate::reference_scan::Scan) -> Option<Machine> {
    if machine.native_frame.is_some() || machine.array_callback_depth != 0
        || machine.region_materializations.is_some() || !machine.effects.is_empty()
    {
        return None;
    }
    let entry = machine.stack.last()?.handler_entry.as_ref()?;
    let mut projected = machine.clone();
    trim_dead(&mut projected)?;
    let roots = continuation_roots(&projected);
    projected.state = projected.state.project_with(&roots, entry, true, scan);
    retire_private_copies(&mut projected, entry, &roots, machine.stack.last()?.entry_expression as usize);
    Some(projected)
}

/// Freezing a fresh copy is a fact about its identity, not a root that
/// keeps the identity alive. Work only on the projected candidate. No
/// earlier allocation can qualify. Intrinsically frozen literal labels
/// may be interned across paths. Their use records are also local.
pub(crate) fn retire_private_copies(
    m: &mut Machine, entry: &State, roots: &[Value], start: usize,
) -> usize {
    if entry.frozen_bytes.ptr_eq(&m.state.frozen_bytes) { return 0; }
    let arena = m.expressions.borrow();
    let private: std::collections::HashSet<_> = m.state.frozen_bytes.iter().filter(|value| {
        let Value::Dynamic { id, .. } = value else { return false };
        let candidate = match arena.nodes.get(id.0 as usize) {
            Some(crate::expr::Expr::Copy { .. }) => id.0 as usize >= start,
            Some(crate::expr::Expr::Encoded { value: Value::Bytes(_), request_input: false, .. }) =>
                arena.frozen_strings.contains(id),
            _ => false,
        };
        candidate && !entry.frozen_bytes.contains(*value)
    }).cloned().collect();
    if private.is_empty() { return 0; }
    drop(arena);
    let old = m.state.frozen_bytes.clone();
    for value in &private { m.state.frozen_bytes.remove(value); }
    if exception_phi::unobserved_from(m, &private, roots) { return private.len(); }
    m.state.frozen_bytes = old;
    // A surviving copy (for example, a key in a local Hash) must not
    // keep unrelated temporaries alive across the same continuation.
    if private.len() == 1 { return 0; }
    let mut retired = 0;
    for value in private {
        m.state.frozen_bytes.remove(&value);
        if exception_phi::unobserved_from(m, &std::collections::HashSet::from([value.clone()]), roots) {
            retired += 1;
        } else {
            m.state.frozen_bytes.insert(value);
        }
    }
    retired
}

pub(crate) fn continuation_roots(machine: &Machine) -> Vec<Value> {
    let mut roots = machine.outer_homes.clone();
    roots.extend(machine.types.keys().cloned());
    for frame in &machine.stack {
        roots.extend([frame.frame.clone(), frame.receiver.clone(), frame.closure.clone(), frame.block.clone()]);
        roots.extend(frame.args.iter().chain(&frame.registers).cloned());
        roots.extend(frame.keywords.iter().flat_map(|(key, value)| [key.clone(), value.clone()]));
        roots.extend(crate::control_context::errors(frame).chain(&frame.inherited_exception).cloned());
        frame.continuation_values(&mut |value| { roots.push(value.clone()); true });
    }
    machine.iterator_hash_reads.roots(&mut roots);
    for ((array, _), item) in &machine.array_facts.indexed_reads {
        roots.extend([array.clone(), item.clone()]);
    }
    roots.extend(machine.active_enumerators.iter().cloned());
    roots.extend(machine.iterator_hash_source.iter().map(|(hash, _)| hash.clone()));
    roots.extend(machine.iterator_append_target.map(Value::Local));
    roots.extend(machine.iterator_return.map(|(frame, _, _)| Value::Local(frame)));
    roots
}

fn share(first: &Arrival, other: &Arrival) -> Option<Machine> {
    let (left, right) = (&first.machine, &other.machine);
    if !left.same_control(right) {
        return None;
    }
    let mut shared = left.clone();
    let mut candidate = right.clone();
    trim_dead(&mut shared)?;
    trim_dead(&mut candidate)?;
    if shared.stack.last()?.registers != candidate.stack.last()?.registers {
        return None;
    }
    if shared.state.next_id != candidate.state.next_id || shared.state.heap != candidate.state.heap {
        let mut scan = crate::reference_scan::Scan::default();
        shared = first.projected(&mut scan)?.clone();
        candidate = other.projected(&mut scan)?.clone();
    }
    if !shared.join_handler_facts(&candidate) {
        return None;
    }
    common_predicates(&mut shared.state, &right.state);
    common_predicates(&mut candidate.state, &left.state);
    crate::symbolic::join::retain_keys(left, &mut shared);
    crate::symbolic::join::retain_keys(right, &mut candidate);
    if shared.state != candidate.state {
        return None;
    }
    shared.state.next_id = left.state.next_id.max(right.state.next_id);
    merge_visits(&mut shared, right);
    Some(shared)
}

pub(crate) fn merge_visits(shared: &mut Machine, other: &Machine) {
    for (frame, incoming) in shared.stack.iter_mut().zip(&other.stack) {
        frame.visits.merge_max(&incoming.visits);
    }
    shared.counts.instructions = shared.counts.instructions.max(other.counts.instructions);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{machine::Call, world::World};
    use serde_json::json;

    fn at_protected_method() -> (Machine, impl Fn(u64) -> Call) {
        let snapshot = json!({
            "classes": {"Object": {"id": 1}}, "methods": {}, "objects": [],
            "ireps": [
                {"id": 1, "nregs": 2, "ilen": 4, "instructions": [
                    {"pc": 0, "op": "NOP"}, {"pc": 1, "op": "JMP", "args": [1]},
                    {"pc": 2, "op": "RETURN", "args": [1]}, {"pc": 3, "op": "RETNIL"}
                ], "catch_handlers": [{"type": 0, "begin": 0, "end": 1, "target": 2}]},
                {"id": 2, "nregs": 2, "ilen": 1, "instructions": [{"pc": 0, "op": "RETNIL"}]}
            ],
        });
        let call = |rid| Call { rid, receiver: Value::Nil, args: vec![], closure: Value::Nil,
            block: Value::Nil, keywords: vec![], entry: None, destination: 0 };
        let mut owner = Machine::new(World::new(snapshot).unwrap()).unwrap();
        owner.enter(call(1)).unwrap();
        (owner, call)
    }

    #[test]
    fn private_copies_retire_only_if_unreachable_from_the_continuation() {
        let (mut m, _) = at_protected_method();
        let old = m.expressions.borrow_mut().fresh_copy(Value::text("before"));
        let start = m.expressions.borrow().nodes.len();
        let entry = m.state.clone();
        let key = m.expressions.borrow_mut().fresh_copy(Value::text("key"));
        m.state.frozen_bytes.extend([old.clone(), key.clone()]);
        let dead = m.expressions.borrow_mut().fresh_copy(Value::text("dead"));
        m.state.frozen_bytes.insert(dead.clone());
        let nested = Value::Sequence(Rc::new(vec![key.clone()]));
        assert_eq!(retire_private_copies(&mut m, &entry, &[nested], start), 1);
        assert!(!m.state.frozen_bytes.contains(&dead));
        assert!(m.state.frozen_bytes.contains(&key));
        m.state.env.insert(Value::text("alias"), key.clone());
        assert_eq!(retire_private_copies(&mut m, &entry, &[], start), 0);
        m.state.env.remove(&Value::text("alias"));
        assert_eq!(retire_private_copies(&mut m, &entry, &[], start), 1);
        assert!(m.state.frozen_bytes.contains(&old));
        assert!(!m.state.frozen_bytes.contains(&key));
    }

    #[test]
    fn handler_inputs_keep_writes_paired_with_their_register_and_roll_back_failure() {
        use crate::runtime_hashes::Action;
        let (mut left, _) = at_protected_method();
        let (obj, state) = left.state.allocate("Box", "Instance", Default::default(), vec![]);
        left.state = state.write(&obj, "@n", Value::int(17)).unwrap();
        left.stack[0].registers[1] = Value::int(5);
        let attempts = Rc::new(std::cell::Cell::new(0));
        left.native_admission.borrow_mut().extended_continuation_joins = Some(attempts.clone());
        let mut right = left.clone();
        right.state = right.state.write(&obj, "@n", Value::int(19)).unwrap();
        right.stack[0].registers[1] = Value::int(3);
        let rows = [&left, &right];
        let start = left.expressions.borrow().nodes.len();
        assert!(with_inputs(&rows, |_| None::<()>).is_none());
        assert_eq!(left.expressions.borrow().nodes.len(), start);
        assert_eq!(attempts.get(), 0);
        let (_, actions) = with_inputs(&rows, |candidates| {
            (candidates[0].state == candidates[1].state
                && candidates[0].stack[0].registers == candidates[1].stack[0].registers).then_some(())
        }).unwrap();
        assert_eq!(attempts.get(), 1);
        for (action, expected) in actions.iter().zip([[5, 17], [3, 19]]) {
            let Action::HandlerValues { values, .. } = action else { panic!("missing assignments") };
            assert_eq!(values.as_slice(), &expected.map(Value::int));
        }
    }

    #[test]
    fn handler_queue_publishes_each_input_with_its_own_exception() {
        use crate::runtime_hashes::Action;
        let (mut owner, _) = at_protected_method();
        owner.native_admission.borrow_mut().extended_continuation_joins = Some(Default::default());
        owner.stack[0].pc = 2;
        owner.stack[0].handled.insert(0);
        let mut queue = Queue::default();
        let mut plan = Plan::default();
        let mut edges = Vec::new();
        for (code, text) in [(11, "left"), (22, "right")] {
            let mut m = owner.clone();
            let message = m.expressions.borrow_mut().fresh_copy(Value::text(text));
            let error = Value::error_with_message("RuntimeError", message.clone());
            let frame = &mut m.stack[0];
            frame.registers[1] = Value::int(code);
            let interval = frame.flow.extents[&0];
            crate::control_context::push(frame, interval, error.clone());
            m.state = m.state.write(&frame.frame, "pending", error).unwrap();
            m.flush().unwrap();
            let edge = plan.push(Node::Response);
            edges.push((edge, code, message));
            queue.suspend(edge, 0, 1, m);
        }
        let (target, m) = queue.resume(&mut plan, std::iter::empty()).unwrap();
        assert!(queue.is_empty());
        plan.root = Some(edges[0].0);
        crate::residual_cfg::Graph::application(&plan).unwrap();
        assert_eq!(plan.merged_handler_arrivals, 1);
        assert!(matches!(m.stack[0].registers[1], Value::Dynamic { .. }));
        assert_eq!(exception_phi::pending(&m), crate::control_context::errors(&m.stack[0]).last());
        for (edge, code, message) in edges {
            let Node::IteratorHash { action, next } = &plan.nodes[edge.0 as usize] else { panic!() };
            let Action::HandlerValues { event: inputs, values } = action.as_ref() else { panic!() };
            assert_eq!(values.as_slice(), &[Value::int(code)]);
            let Node::IteratorHash { action, next } = &plan.nodes[next.0 as usize] else { panic!() };
            let Action::HandlerValues { event, values } = action.as_ref() else { panic!() };
            assert_ne!(event, inputs);
            assert_eq!(values.as_slice(), &[message]);
            assert_eq!(next.0, target.0);
        }
    }

    #[test]
    fn a_callee_can_still_arrive_at_its_callers_handler() {
        let (mut owner, call) = at_protected_method();
        let mut sibling = owner.clone();
        sibling.enter(call(2)).unwrap();
        owner.stack[0].pc = 2;
        owner.stack[0].handled.insert(0);
        owner.handler_arrival = Some(0);
        let queue = Queue::default();
        assert_eq!(queue.producer(&owner, 0, [(3, &sibling), (1, &sibling)].into_iter()), Some(1));
        assert_eq!(queue.producer(&owner, 0, std::iter::empty()), None);

        sibling.stack[0].pc = 1;
        assert_eq!(queue.producer(&owner, 0, [(1, &sibling)].into_iter()), None);
    }

    #[test]
    fn a_rotated_queue_waits_for_descendants_but_not_older_work() {
        let (mut machine, _) = at_protected_method();
        machine.stack[0].pc = 2;
        machine.stack[0].handled.insert(0);
        let mut queue = Queue::default();
        let mut plan = Plan::default();
        queue.suspend(NodeId(0), 0, 4, machine);
        assert!(queue.resume(&mut plan, [2, 4, 1].into_iter()).is_none());
        assert!(queue.resume(&mut plan, [5, 1, 2].into_iter()).is_none());
        assert_eq!(queue.resume(&mut plan, [2, 1].into_iter()).unwrap().0, NodeId(0));
    }

    #[test]
    fn join_projections_are_local_to_each_suspended_arrival() {
        let (mut machine, _) = at_protected_method();
        machine.stack[0].pc = 2;
        machine.stack[0].handled.insert(0);
        let (temporary, expanded) = machine.state.allocate("Array", "Array", Default::default(), vec![]);
        machine.state = expanded;
        let mut queue = Queue::default();
        queue.suspend(NodeId(0), 0, 1, machine.clone());
        let frame = machine.stack[0].frame.clone();
        machine.state = machine.state.write(&frame, "retained", temporary.clone()).unwrap();
        queue.suspend(NodeId(1), 0, 1, machine);

        let mut scan = crate::reference_scan::Scan::default();
        let first = queue.0[0].join_input(&mut scan);
        assert!(first.state.object(&temporary).is_err());
        assert!(queue.0[0].machine.state.object(&temporary).is_ok());
        assert!(queue.0[1].join_input(&mut scan).state.object(&temporary).is_ok());
        assert!(std::ptr::eq(first, queue.0[0].join_input(&mut Default::default())));
    }

    #[test]
    fn handler_detachment_rejects_a_surviving_reference_to_a_block_parent() {
        let (mut m, _) = at_protected_method();
        let reference = m.stack[0].frame.clone();
        assert_eq!(exception_phi::private_activation(&m), Some(true));
        m.state.bind_env(Value::text("owner"), reference, true);
        assert_eq!(exception_phi::private_activation(&m), Some(false));
    }

    #[test]
    fn handler_sharing_retains_only_common_collection_observations() {
        use crate::hash_read_facts::Key;
        let (mut left, _) = at_protected_method();
        left.stack[0].pc = 2;
        left.stack[0].handled.insert(0);
        let hash = Value::Saved(7);
        let array = Value::Saved(8);
        let key = Key::new(&left.expressions.borrow(), &Value::text("k"));
        left.iterator_hash_reads.observe(hash.clone(), key.clone(), true, Value::Bool(true));
        let mut right = left.clone();
        right.array_facts.indexed_reads.insert((array.clone(), -1), Value::int(5));
        let mut queue = Queue::default();
        queue.suspend(NodeId(0), 0, 1, left.clone());
        queue.suspend(NodeId(1), 0, 1, right.clone());
        let joined = share(&queue.0[1], &queue.0[0]).unwrap();
        assert!(joined.array_facts.indexed_reads.is_empty());
        assert_eq!(joined.iterator_hash_reads.get(&hash, &key, true), Some(&Value::Bool(true)));

        left.iterator_hash_reads.clear();
        queue.suspend(NodeId(2), 0, 1, left);
        let joined = share(&queue.0[1], &queue.0[2]).unwrap();
        assert!(joined.iterator_hash_reads.get(&hash, &key, true).is_none());

        right.state.env.insert(Value::text("k"), Value::text("changed"));
        queue.suspend(NodeId(3), 0, 1, right);
        assert!(share(&queue.0[2], &queue.0[3]).is_none());
    }

    #[test]
    fn only_dead_allocations_are_removed_before_joining_handlers() {
        let (mut left, _) = at_protected_method();
        left.stack[0].pc = 2;
        left.stack[0].handled.insert(0);
        let mut right = left.clone();
        let (temporary, expanded) = right.state.allocate("Array", "Array", Default::default(), vec![]);
        right.state = expanded;
        let mut queue = Queue::default();
        queue.suspend(NodeId(0), 0, 1, left);
        queue.suspend(NodeId(1), 0, 1, right.clone());
        let joined = share(&queue.0[0], &queue.0[1]).expect("dead temporary must not split the handler");
        assert!(joined.state.object(&temporary).is_err());
        assert_eq!(joined.state.next_id, right.state.next_id);

        let frame = right.stack[0].frame.clone();
        right.state = right.state.write(&frame, "retained", temporary).unwrap();
        queue.suspend(NodeId(2), 0, 1, right);
        assert!(share(&queue.0[0], &queue.0[2]).is_none());
    }

}
