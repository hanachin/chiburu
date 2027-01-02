//! Partition actual incoming continuations before allocating the two exits of a test.
//! A source location indexes candidates only. The proof compares the rest of the
//! call stack, the live registers and reachable state, including exception roots.
mod parameters;
use super::{Boundary, Job, Site};
use crate::{
    analysis_profile::Profile, handler_flow, ids::NodeId, join_diagnostics::Status,
    machine::{Activation, Machine, ReturnTo}, opcode::Opcode, plan::{Node, Plan},
    reference_scan::Scan, state::State, value::Value,
};
use std::{collections::VecDeque, rc::Rc};

pub(in crate::symbolic) struct Test {
    pub site: Site,
    pub value: Value,
    pub test: Value,
    pub nil: bool,
    pub yes: usize,
    pub no: usize,
    pub region_stop: Option<usize>,
}

pub(super) struct Pending {
    pub ticket: u64,
    pub job: Job,
    pub test: Test,
    pub cuts: Vec<Boundary>,
    pub edges: Vec<NodeId>,
    // Predecessors that already supply arguments on their incoming edge.
    pub bound: usize,
}

#[derive(Default)]
pub(super) struct Wave {
    // Items in the second queue have already been partitioned. Expanding a
    // representative can discover a new wave, never another input to this one.
    collecting: Vec<Pending>,
    representatives: VecDeque<Pending>,
}

impl Wave {
    pub fn collecting(&self) -> usize { self.collecting.len() }
    pub fn pending(&self) -> impl Iterator<Item = &Pending> {
        self.collecting.iter().chain(&self.representatives)
    }
    pub fn push(&mut self, input: Pending) { self.collecting.push(input); }

    // An inner producer can deliver further inputs to an outer consumer
    // even after crossing an intervening local join. Only transfer the
    // outgoing edge after proving equivalence. No new predecessor is
    // introduced for a continuation that has already been emitted.
    pub fn absorb(&mut self, job: &Job, test: &Test, ticket: u64, entry: &State, plan: &mut Plan,
                  profile: &mut Option<Profile>) -> bool {
        for candidate in &mut self.collecting {
            if candidate.test.site != test.site { continue; }
            // Most arrivals at an outer site belong to another call tree.
            // Reject them before copying either state for the full proof.
            if !same_frames(&candidate.job.1, &job.1)
                && !parameters::can_align(&candidate.job.1, &job.1) { continue; }
            let mut scan = Scan::default();
            if candidate.add(job, test, &[], entry, plan, &mut scan, profile) {
                candidate.ticket = ticket;
                if let Some(p) = profile {
                    p.scheduling.outer_inputs += 1;
                    let distinct = usize::from(!Rc::ptr_eq(
                        &candidate.job.1.stack.last().unwrap().identity, &job.1.stack.last().unwrap().identity));
                    p.scheduling.distinct_activations += distinct;
                    p.scheduling.shared_activations += distinct;
                    p.scheduling.shared_call_sites += usize::from(candidate.job.1.stack.iter().zip(&job.1.stack)
                        .any(|(a, b)| a.pc != b.pc));
                }
                return true;
            }
        }
        false
    }

    pub fn next(&mut self, plan: &mut Plan, entry: Option<&State>, profile: &mut Option<Profile>) -> Option<Pending> {
        if let Some(job) = self.representatives.pop_front() { return Some(job); }
        let first = self.collecting.first()?;
        // A caller that has not reached a send yet can supply more inputs
        // to the callee. Expand such producers before sealing their callees.
        let mut selected = first;
        for item in &self.collecting[1..] {
            let stack = &item.job.1.stack;
            if stack.len() < selected.job.1.stack.len() && Rc::ptr_eq(
                &stack.last().unwrap().identity, &selected.job.1.stack[stack.len() - 1].identity)
            { selected = item; }
        }
        let key = selected.test.site;
        if self.collecting.len() == 1 && first.edges.is_empty() && first.bound == 0 { return self.collecting.pop(); }
        let entry = entry.expect("only source queues collect decisions");
        let mut n = 0;
        let mut scan = Scan::default();
        let mut groups: Vec<Pending> = Vec::new();
        let mut same_site = 0;
        let mut distinct = 0;
        let mut cross = 0;
        let mut moved = 0;
        let mut i = 0;
        while i < self.collecting.len() {
            if self.collecting[i].test.site != key { i += 1; continue; }
            let input = self.collecting.remove(i);
            n += 1 + input.edges.len() + input.bound;
            same_site += input.edges.len() + input.bound + usize::from(!groups.is_empty());
            let mut other_call = false;
            let shared = groups.iter_mut().any(|g| {
                let different = !Rc::ptr_eq(&g.job.1.stack.last().unwrap().identity,
                                             &input.job.1.stack.last().unwrap().identity);
                other_call |= different;
                if !g.add(&input.job, &input.test, &input.edges, entry, plan, &mut scan, profile) { return false; }
                // Any handler waiting for an incoming path must also wait
                // for the shared continuation.
                g.ticket = g.ticket.max(input.ticket);
                g.bound += input.bound;
                cross += usize::from(different);
                moved += usize::from(g.job.1.stack.iter().zip(&input.job.1.stack)
                    .any(|(a, b)| a.pc != b.pc));
                true
            });
            distinct += usize::from(other_call);
            if !shared { groups.push(input); }
        }
        if let Some(p) = profile {
            let stats = &mut p.scheduling;
            stats.waves += 1;
            stats.wave_inputs += n;
            stats.wave_outputs += groups.len();
            stats.same_site += same_site;
            stats.distinct_activations += distinct;
            stats.shared_activations += cross;
            stats.shared_call_sites += moved;
        }
        for mut group in groups {
            if !group.edges.is_empty() {
                let join = plan.push(Node::Response);
                let site = group.test.site;
                for slot in group.edges.drain(..).chain([group.job.0]) {
                    plan.nodes[slot.0 as usize] = Node::Jump(join);
                }
                group.job.0 = join;
                // Private appointments belong to one predecessor. They have
                // no arrivals, so a common branch can make new ones instead.
                group.cuts.clear();
                plan.merged_forward_regions += 1;
                plan.continuation_boundary_diagnostics.record(site, Status::Joined,
                    "joined_pending_decision", &[site.1]);
                if let Some(p) = profile { p.join(site, "joined_pending_decision", 0); }
            }
            self.representatives.push_back(group);
        }
        self.representatives.pop_front()
    }
}

impl Pending {
    fn add(&mut self, job: &Job, b: &Test, edges: &[NodeId], entry: &State, plan: &mut Plan,
           scan: &mut Scan, profile: &mut Option<Profile>) -> bool {
        let a = &self.test;
        if (a.nil, a.yes, a.no, a.region_stop) != (b.nil, b.yes, b.no, b.region_stop) {
            return false;
        }
        let same = a.test == b.test && a.value == b.value;
        let mut failure = Difference::Control;
        if same {
            if let Some(shared) = equivalent(&self.job.1, &job.1, entry, scan, a, &mut failure) {
                self.job.1 = shared;
                self.edges.push(job.0);
                self.edges.extend_from_slice(edges);
                return true;
            }
        }
        if let Some(result) = parameters::join(self, &job.1, b, entry, scan) {
            result.publish(self, job.0, edges, plan, profile);
            return true;
        }
        if let Some(p) = profile {
            if !same {
                p.scheduling.different_test += 1;
                if let (Value::Dynamic { id: x, .. }, Value::Dynamic { id: y, .. }) = (&a.test, &b.test) {
                    let arena = job.1.expressions.borrow();
                    if arena.nodes[x.0 as usize] != arena.nodes[y.0 as usize] {
                        p.scheduling.different_test_definition += 1;
                    }
                }
            } else {
                match failure {
                    Difference::Control => p.scheduling.different_control += 1,
                    Difference::Registers => p.scheduling.different_registers += 1,
                    Difference::State => p.scheduling.different_state += 1,
                }
            }
        }
        false
    }
}

// Distinct sends can return to the same code. Prove that the outstanding
// computation cannot observe a different call site (including via backtrace)
// before normal return. Only straight register operations and forward control
// edges are transparent. Never skip an ensure, block return or a loop.
fn transparent(frame: &Activation) -> bool {
    use Opcode::*;
    if frame.return_to != ReturnTo::Caller || !frame.record.catch_handlers.is_empty()
        || !frame.flow.valid || !frame.flow.context_known { return false; }
    let mut seen = std::collections::HashSet::new();
    let mut todo = vec![frame.pc];
    while let Some(pc) = todo.pop() {
        if !seen.insert(pc) { continue; }
        let Some(row) = frame.record.instructions.get(pc) else { return false };
        if matches!(row.op, Return | ReturnSelf | ReturnNil | ReturnFalse | ReturnTrue) { continue; }
        if row.op != Jump && !crate::register_spans::pure(&row.op) && !crate::flow::conditional(&row.op) {
            return false;
        }
        for &next in &frame.flow.normal[pc] {
            if next <= pc { return false; }
            todo.push(next);
        }
    }
    true
}

fn resume_pc(frame: &Activation) -> Option<usize> {
    resume_after(frame, frame.pc)
}

fn resume_after(frame: &Activation, send: usize) -> Option<usize> {
    use Opcode::*;
    if !frame.flow.valid || !frame.flow.context_known || !frame.record.catch_handlers.is_empty()
        || !matches!(frame.record.instructions.get(send)?.op,
            Send | SendZero | SendSelf | SendSelfZero | SendBlock | SendSelfBlock) { return None; }
    skip_jumps(frame, send + 1)
}

fn skip_jumps(frame: &Activation, mut pc: usize) -> Option<usize> {
    use Opcode::*;
    loop {
        let row = frame.record.instructions.get(pc)?;
        match row.op {
            Jump => {
                let target = frame.flow.targets[pc]?;
                if target <= pc { return None; }
                pc = target;
            }
            Nop => pc += 1,
            _ => return Some(pc),
        }
    }
}

// mrbc can put the assignment of a result on either side of the
// join. Compare both copy sequences up to their common successor.
// Execute one copy sequence on the representative path as usual.
fn same_resume(frame: &Activation, mut x: usize, mut y: usize) -> bool {
    while x != y {
        let (a,b) = (&frame.record.instructions[x], &frame.record.instructions[y]);
        if a.op != Opcode::Move || b.op != Opcode::Move || a.args != b.args { return false; }
        let (Some(next_x), Some(next_y)) = (skip_jumps(frame,x+1), skip_jumps(frame,y+1))
            else { return false; };
        (x,y) = (next_x,next_y);
    }
    true
}

// The frame's current send is finished on both paths. A forwarding method
// with no handlers or children cannot expose its own call site after that
// return. Compare the frame contents and the enclosing continuation as usual.
fn forwards(frame: &Activation, result: usize) -> bool {
    if !frame.record.children.is_empty() || frame.return_to != ReturnTo::Caller
        || frame.record.instructions.get(frame.pc).and_then(|row| row.args.first()) != Some(&(result as i64))
        || frame.block != Value::Nil || frame.closure != Value::Nil
        || frame.inherited_exception.is_some() || !frame.exception_contexts.is_empty()
    { return false; }
    resume_pc(frame).is_some_and(|pc| {
        let row = &frame.record.instructions[pc];
        row.op == Opcode::Return && row.args.first() == Some(&(result as i64))
    })
}

// Compare return points from the inside out. The temporary view is used
// only to compare states. Neither path executes with a substituted caller.
fn normalize_stack(left: &Machine, right: &mut Machine) -> Option<()> {
    let top = left.stack.len() - 1;
    let mut clear = None;
    for i in (0..=top).rev() {
        let a = &left.stack[i];
        let b = &mut right.stack[i];
        if a.handler_entry != b.handler_entry {
            return None;
        }
        let different = !Rc::ptr_eq(&a.record, &b.record);
        if different || a.pc != b.pc || a.entry != b.entry {
            if i == top || !*clear.get_or_insert_with(|| transparent(&left.stack[top])) {
                return None;
            }
            let result = left.stack[i + 1].destination?;
            let tail = forwards(a, result) && forwards(b, result);
            if !tail && (different || a.entry != b.entry || !same_resume(a, resume_pc(a)?, resume_pc(b)?)) {
                return None;
            }
            clear = Some(tail);
            b.entry = a.entry.clone();
            b.record = a.record.clone();
            b.flow = a.flow.clone();
            b.pc = a.pc;
        } else if i < top {
            let result = left.stack[i + 1].destination?;
            if !forwards(a, result) { clear = Some(false); }
        }
    }
    Some(())
}

// Scheduling hint only. A waiting activation can meet a sibling at the
// same instruction or after entering the same callee. Don't rotate an
// unrelated subtree past its own handler just because a queue is nonempty.
pub(super) fn producer(m: &Machine, sibling: &Machine) -> bool {
    let depth = m.stack.iter().zip(&sibling.stack)
        .take_while(|(a, b)| Rc::ptr_eq(&a.identity, &b.identity)).count();
    if depth == 0 { return false; }
    let current = &m.stack[depth - 1];
    let other = &sibling.stack[depth - 1];
    if !current.flow.valid || !current.flow.context_known { return false; }
    // The lower prefix stays suspended until either continuation has
    // returned. A changed register there cannot agree at the callee.
    if m.stack[..depth - 1].iter().zip(&sibling.stack).any(|(a, b)|
        a.pc != b.pc || a.registers != b.registers) { return false; }
    let calls = depth < m.stack.len();
    if calls && !transparent(m.stack.last().unwrap()) {
        let child = &m.stack[depth];
        match sibling.stack.get(depth) {
            // If the sibling has already entered a different activation,
            // these identities survive until it leaves that call.
            Some(peer) if child.frame != peer.frame || child.destination != peer.destination
                || child.receiver != peer.receiver || child.args != peer.args || child.keywords != peer.keywords
                || child.closure != peer.closure || child.block != peer.block => return false,
            // The sibling has already allocated past the identity required
            // by the first outstanding send. Prefer its existing local join.
            None if child.frame.local().is_ok_and(|id| id < sibling.state.next_id) => return false,
            _ => {}
        }
    }
    let mut alternative = None;
    let mut seen = vec![false; current.flow.normal.len()];
    let mut todo = vec![other.pc];
    while let Some(pc) = todo.pop() {
        if pc == current.pc { return true; }
        if pc >= seen.len() || seen[pc] { continue; }
        seen[pc] = true;
        if calls && current.flow.normal[pc].len() == 1 {
            if let Some(resume) = resume_after(current, pc) {
                if resume_pc(current).is_some_and(|start| same_resume(current, start, resume)) && *alternative.get_or_insert_with(|| {
                    transparent(m.stack.last().unwrap()) &&
                        (depth..m.stack.len() - 1).all(|i| m.stack[i + 1].destination
                            .is_some_and(|dest| forwards(&m.stack[i], dest)))
                }) { return true; }
            }
        }
        todo.extend(current.flow.unwind[pc].iter().copied());
    }
    false
}

// A successful send writes its result before the caller resumes. Forget
// the old temporary only while the remainder of the callee and any
// forwarding frames cannot raise or inspect the owning activation.
fn project_results(m: &mut Machine) -> Option<()> {
    let top = m.stack.len() - 1;
    if !transparent(&m.stack[top]) { return Some(()); }
    for i in (0..top).rev() {
        let Some(dest) = m.stack[i + 1].destination else { break };
        let caller = &mut m.stack[i];
        if resume_pc(caller).is_none() || dest < caller.record.nlocals
            || caller.record.instructions[caller.pc].args.first() != Some(&(dest as i64))
            || caller.fresh_split.is_some() || !caller.record.children.is_empty()
            || m.state.capture_slots.contains_key(&(caller.frame.local().ok()?, dest)) { break; }
        *caller.registers.get_mut(dest)? = Value::Nil;
        m.state.write_frame_slot(&caller.frame, dest, Value::Nil).ok()?;
        if !forwards(caller, dest) { break; }
    }
    Some(())
}

enum Difference { Control, Registers, State }

fn same_frames(a: &Machine, b: &Machine) -> bool {
    a.stack.len() == b.stack.len() && a.stack.iter().rev().zip(b.stack.iter().rev())
        .all(|(a, b)| a.frame == b.frame && a.destination == b.destination)
}

fn equivalent(left: &Machine, right: &Machine, entry: &State, scan: &mut Scan, guard: &Test,
              failure: &mut Difference) -> Option<Machine> {
    if !same_frames(left, right) || left.active_enumerators != right.active_enumerators
        || left.state.code != right.state.code || left.state.env != right.state.env
        || left.state.env_presence != right.state.env_presence { return None; }
    let mut other = right.clone();
    let top = left.stack.len() - 1;
    let mut shared = left.clone();
    project_results(&mut shared)?;
    project_results(&mut other)?;
    normalize_stack(&shared, &mut other)?;
    if !shared.same_control(&other) { return None; }
    *failure = Difference::Registers;
    let live = shared.register_liveness(&shared.stack[top])?;
    let mask = live.at_join.get(shared.stack[top].pc)?;
    for m in [&mut shared, &mut other] {
        crate::frame_liveness::clear_dead(&mut m.stack[top].registers, mask);
        m.flush().ok()?;
    }
    if shared.stack[top].registers != other.stack[top].registers { return None; }
    *failure = Difference::State;
    handler_flow::common_predicates(&mut shared.state, &right.state);
    handler_flow::common_predicates(&mut other.state, &left.state);
    crate::symbolic::join::retain_keys(left, &mut shared);
    crate::symbolic::join::retain_keys(right, &mut other);
    let next_id = shared.state.next_id.max(other.state.next_id);
    if shared.state.heap != other.state.heap || shared.state.next_id != other.state.next_id {
        for m in [&mut shared, &mut other] {
            let mut roots = handler_flow::continuation_roots(m);
            roots.extend([guard.test.clone(), guard.value.clone()]);
            m.state = m.state.project_with(&roots, entry, false, scan);
        }
    }
    shared.state.next_id = next_id;
    other.state.next_id = next_id;
    if shared.state != other.state || !shared.join_handler_facts(&other) { return None; }
    // Freshness proofs (for example, constructing an exception at a
    // handler) must hold relative to every entry in the group.
    for (a, b) in shared.stack.iter_mut().zip(&other.stack) {
        a.entry_expression = a.entry_expression.max(b.entry_expression);
    }
    handler_flow::merge_visits(&mut shared, &other);
    Some(shared)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{expr::{Expr, Types}, machine::Call, world::World};
    use serde_json::json;

    fn activation(rid: u64, args: Vec<Value>) -> Call {
        Call {
            rid, receiver: Value::Nil, args, closure: Value::Nil, block: Value::Nil,
            keywords: vec![], entry: None, destination: 1,
        }
    }

    fn caller() -> Machine {
        let mut m = Machine::new(World::new(json!({
            "classes": {}, "methods": {}, "objects": [],
            "ireps": [
                {"id": 1, "nregs": 4, "ilen": 5, "symbols": ["choose"], "instructions": [
                    {"pc": 0, "op": "SEND0", "args": [1, 0]},
                    {"pc": 1, "op": "JMP", "args": [1]},
                    {"pc": 2, "op": "SEND0", "args": [1, 0]},
                    {"pc": 3, "op": "MOVE", "args": [3, 2]},
                    {"pc": 4, "op": "RETURN", "args": [3]}
                ]},
                {"id": 2, "nregs": 4, "ilen": 3, "instructions": [
                    {"pc": 0, "op": "JMPIF", "args": [1, 1]},
                    {"pc": 1, "op": "RETFALSE"}, {"pc": 2, "op": "RETTRUE"}
                ]}
            ]
        })).unwrap()).unwrap();
        m.enter(activation(1, vec![])).unwrap();
        m
    }

    fn input(root: &Machine, slot: NodeId, pc: usize, live: Value, flag: &Value) -> Pending {
        let mut m = root.clone();
        m.stack[0].pc = pc;
        m.stack[0].registers[2] = live;
        m.flush().unwrap();
        m.enter(activation(2, vec![flag.clone()])).unwrap();
        m.stack[1].registers[3] = Value::int(slot.0 as i64); // dead
        Pending {
            ticket: slot.0 as u64, job: (slot, m), cuts: Vec::new(), edges: Vec::new(), bound: 0,
            test: Test { site: (2, 0), value: flag.clone(), test: flag.clone(), nil: false,
                yes: 2, no: 1, region_stop: None },
        }
    }

    #[test]
    fn independent_sends_partition_by_their_live_continuation_in_both_orders() {
        let root = caller();
        let flag = root.expressions.borrow_mut().fresh(
            Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, Types::BOOL,
        );
        for order in [[0, 1, 2], [2, 1, 0]] {
            let mut wave = Wave::default();
            let mut plan = Plan::default();
            for i in order {
                let slot = plan.push(Node::Response);
                wave.push(input(&root, slot, if i == 0 { 0 } else { 2 }, Value::int(i % 2), &flag));
            }
            assert_eq!(plan.nodes.len(), 3);
            let mut count = 0;
            while let Some(job) = wave.next(&mut plan, Some(&root.state), &mut None) {
                count += 1;
                if job.job.1.stack[0].registers[2] == Value::int(0) {
                    assert_eq!(job.job.0, NodeId(3));
                    assert_eq!(job.ticket, 2);
                }
            }
            assert_eq!(count, 2);
            assert!(matches!(plan.get(NodeId(0)), Node::Jump(NodeId(3))));
            assert!(matches!(plan.get(NodeId(2)), Node::Jump(NodeId(3))));
            assert!(matches!(plan.get(NodeId(1)), Node::Response));
        }
    }

    #[test]
    fn two_independent_boolean_inputs_are_never_the_same_test() {
        let root = caller();
        let mut wave = Wave::default();
        let mut plan = Plan::default();
        for pc in [0, 2] {
            // Identical descriptions can denote independent external values.
            let flag = root.expressions.borrow_mut().fresh(
                Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, Types::BOOL,
            );
            wave.push(input(&root, plan.push(Node::Response), pc, Value::Nil, &flag));
        }
        for i in 0..2 {
            let pending = wave.next(&mut plan, Some(&root.state), &mut None).unwrap();
            assert_eq!(pending.job.0, NodeId(i));
        }
        assert_eq!(plan.nodes.len(), 2);
    }

    #[test]
    fn different_inputs_bind_distinct_edge_values_and_keep_the_original_guard_correlated() {
        use crate::runtime_hashes::Action;
        let root = caller();
        root.native_admission.borrow_mut().extended_continuation_joins = Some(Default::default());
        let mut wave = Wave::default();
        let mut plan = Plan::default();
        let mut inputs = Vec::new();
        for (pc, value) in [(0, 11), (2, 17)] {
            let flag = root.expressions.borrow_mut().fresh(
                Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, Types::BOOL,
            );
            wave.push(input(&root, plan.push(Node::Response), pc, Value::int(value), &flag));
            inputs.push((Value::int(value), flag));
        }
        let joined = wave.next(&mut plan, Some(&root.state), &mut None).unwrap();
        assert!(wave.next(&mut plan, Some(&root.state), &mut None).is_none());
        let frame = joined.job.1.stack.last().unwrap();
        assert_eq!(frame.args[0], joined.test.value);
        assert_eq!(frame.registers[1], joined.test.value);
        for (i, (number, flag)) in inputs.into_iter().enumerate() {
            let Node::IteratorHash { action, next } = &plan.nodes[i] else { panic!("missing arguments") };
            assert_eq!(*next, joined.job.0);
            let Action::HandlerValues { values, .. } = action.as_ref() else { panic!("missing edge assignment") };
            assert_eq!(values, &[number, flag]);
        }
    }

    #[test]
    fn writes_reachable_through_an_alias_prevent_sharing() {
        let mut root = caller();
        let (v, state) = root.state.allocate("Object", "Instance", Default::default(), vec![]);
        root.state = state;
        let a = input(&root, NodeId(0), 0, v.clone(), &Value::Nil);
        let mut b = input(&root, NodeId(1), 2, v.clone(), &Value::Nil);
        b.job.1.state = b.job.1.state.write(&v, "@value", Value::Bool(true)).unwrap();
        assert!(equivalent(&a.job.1, &b.job.1, &root.state, &mut Default::default(), &a.test, &mut Difference::Control).is_none());
    }
}
