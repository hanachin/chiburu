//! A fork produces work in a continuation's own queue. Nested continuations
//! reduce their exits before publishing them to the enclosing queue. An edge
//! can also leave the group by returning, raising or reaching an outer join.
mod decisions;
pub(super) mod stores;
pub(crate) mod join;
pub(super) mod span;
pub(super) use decisions::Test;
use decisions::{Pending, Wave};
use std::collections::VecDeque;

use crate::{
    analysis_profile::Profile, effect_join::Boundary, handler_flow, ids::NodeId,
    machine::Machine, plan::Plan,
};

type Job = (NodeId, Machine);
type Site = (u64, usize);
const MAX_NESTING: usize = 16;
const WAVE_LIMIT: usize = 16;

// Diagnostic orders only change the selection of ready siblings. Never
// bypass a join, release a handler early or move a pending proof.
#[derive(Default, Clone, Copy, Debug, Eq, PartialEq)]
enum Order {
    #[default]
    Adaptive,
    Breadth,
    Depth,
    Reverse,
    Random(u64),
}

impl Order {
    fn parse(name: &str) -> Option<Self> {
        Some(match name {
            "adaptive" => Self::Adaptive,
            "breadth" => Self::Breadth,
            "depth" => Self::Depth,
            "reverse" => Self::Reverse,
            _ => Self::Random(name.strip_prefix("random:")?.parse().ok()?),
        })
    }

    fn prepare<T>(&mut self, batch: &mut [T], grouped: bool) -> bool {
        match self {
            Self::Reverse => batch.reverse(),
            Self::Random(seed) => {
                for i in (1..batch.len()).rev() {
                    *seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
                    batch.swap(i, (*seed >> 32) as usize % (i + 1));
                }
            }
            Self::Breadth => return true,
            Self::Depth => return false,
            Self::Adaptive => {}
        }
        grouped
    }
}

#[derive(Default)]
struct Frontier {
    ready: VecDeque<(u64, Job)>,
    handlers: handler_flow::Queue,
    decisions: Wave,
    measurement: Option<(u64, Site)>,
}

fn reflective(record: &crate::flow::Record, ins: &crate::flow::Instruction) -> bool {
    use crate::opcode::Opcode::*;
    matches!(ins.op, SendSelf | SendSelfZero | Send | SendZero)
        && matches!(record.symbols[ins.args[1] as usize].as_str(), "send" | "__send__" | "public_send")
}

// A guard on a reflective send often separates a cheap continuation
// from an entire subtree. Keep the literal return as a separate job so
// it can discover later input demands before entering the callee.
fn guard_continuation(m: &Machine, yes: usize, no: usize) -> bool {
    use crate::opcode::Opcode::*;
    let Some(stop) = &m.source_loop else { return false };
    if yes >= no || m.native_frame.is_none() && stop.store_discovery.is_none() { return false; }
    let Some(frame) = m.stack.last() else { return false };
    let code = &frame.record.instructions;
    let Some(arm) = code.get(yes..no) else { return false };
    let Some(exit) = code.get(no..) else { return false };
    let literal = match exit {
        [ins, ..] if matches!(ins.op, ReturnNil | ReturnTrue | ReturnFalse) => true,
        [load, ret, ..] => matches!(load.op, LoadNil | LoadTrue | LoadFalse)
            && ret.op == Return && load.args[0] == ret.args[0],
        _ => false,
    };
    literal && arm.iter().any(|ins| reflective(&frame.record, ins))
}

// Both inline instructions and analyzed callees can suspend their
// caller for the same store. Record the guard before unwinding either
// boundary, while the selector still belongs to the caller.
pub(super) fn remember_demand(m: &Machine, failure: &crate::builtins::Failure) {
    use crate::builtins::Failure::*;
    if matches!(failure, NeedHashPromotion(..) | NeedHashBatch(_) | NeedLoopInputs(_) | NeedTreePromotion(..)) {
        remember_store(m);
    }
}

// A guard may dispatch on each successive Symbol in a finite set. When a
// store inside the call forced this loop to replay, give that alternative
// the first turn at this guard. The hint carries no result or proof.
pub(super) fn remember_store(m: &Machine) {
    let Some(stop) = &m.source_loop else { return };
    let Some(hint) = &stop.store_discovery else { return };
    for frame in m.stack.iter().rev() {
        if frame.frame == stop.frame { break; }
        let Some(row) = frame.record.instructions.get(frame.pc) else { continue };
        if !reflective(&frame.record, row) { continue; }
        // Register 1 is the first argument. A different value at the
        // guard loses the preference, never a proof about the dispatch.
        if let Some(crate::value::Value::Symbol(name)) = frame.registers.get(1) {
            hint.replace(Some((frame.record.id, frame.pc, name.clone())));
            break;
        }
    }
}

pub(super) fn retry_edge(m: &Machine, yes: usize, no: usize, hint: &crate::source_while::Selector) -> Option<bool> {
    let frame = m.stack.last()?;
    if frame.record.id != hint.0 || !(yes..no).contains(&hint.1) || !guard_continuation(m, yes, no) {
        return None;
    }
    let crate::value::Value::Symbol(arg) = frame.registers.get(1)? else { return None };
    Some(arg == &hint.2)
}

fn retry_guard(m: &Machine, yes: usize, no: usize) -> bool {
    let Some(frame) = m.stack.last() else { return false };
    let Some(hint) = m.source_loop.as_ref().and_then(|s| s.store_discovery.as_ref()) else { return false };
    hint.borrow().as_ref().is_some_and(|(rid, pc, name)|
        frame.record.id == *rid && (yes..no).contains(pc)
        && matches!(frame.registers.get(1), Some(crate::value::Value::Symbol(arg)) if arg == name))
}

impl Frontier {
    // Producers emit alternatives in reverse source order. Keep a straight
    // line (including ordered effects) running to its next split. Within a
    // group, give existing siblings a turn before exploring the new arms.
    // Switch to draining a subtree under pressure, never drop an edge.
    fn publish(&mut self, batch: &mut Vec<Job>, grouped: bool, issued: &mut u64, profile: &mut Option<Profile>) {
        let breadth = grouped && batch.len() > 1 && self.ready.len() + batch.len() <= WAVE_LIMIT;
        // Tickets survive queue rotation. Descendants always have a newer
        // ticket than a sibling whose exception handler they could reach.
        let first = *issued;
        *issued += batch.len() as u64;
        let jobs = batch.drain(..).enumerate().map(|(i, job)| (first + i as u64, job));
        if breadth {
            if !self.ready.is_empty() {
                if let Some(p) = profile { p.scheduling.sibling_batches += 1; }
            }
            self.ready.extend(jobs.rev());
        } else {
            for job in jobs { self.ready.push_front(job); }
        }
        if let Some(p) = profile {
            p.scheduling.peak_ready_per_group = p.scheduling.peak_ready_per_group.max(self.ready.len());
        }
    }
}

pub(super) struct Scheduler {
    // Index zero owns the entry. A boundary owns the following frontier.
    // Reuse drained buffers so sequential forks do not allocate new queues.
    frontiers: Vec<Frontier>,
    cuts: Vec<Boundary>,
    references: crate::reference_scan::Shared,
    base: usize,
    entry: bool,
    returns: bool,
    issued: u64,
    order: Order,
    entry_state: Option<crate::state::State>,
    exits: Option<crate::block_reuse::exits::Exits>,
}

impl Scheduler {
    pub(super) fn new(base: usize, entry: bool, native: bool) -> Self {
        Self {
            references: crate::reference_scan::Scan::scheduler(),
            frontiers: vec![Frontier::default()], cuts: Vec::new(), base, entry,
            returns: entry || native, issued: 0, order: Order::Adaptive, entry_state: None, exits: None,
        }
    }

    pub(super) fn configure(&mut self) -> super::R<()> {
        if let Some(name) = std::env::var_os("CHIBURU_ANALYSIS_ORDER") {
            self.order = name.to_str().and_then(Order::parse)
                .ok_or_else(|| crate::builtins::Failure::Refusal("invalid CHIBURU_ANALYSIS_ORDER".into()))?;
        }
        Ok(())
    }

    pub(super) fn collect(&mut self, initial: &Machine) {
        if self.returns && !initial.pure_array_callback && initial.iterator_return.is_none()
            && initial.source_loop.is_none() && initial.region_materializations.is_none()
            && std::env::var_os("CHIBURU_CONTINUATION_WORKLIST").as_deref() != Some("0".as_ref())
        {
            self.entry_state = Some(initial.state.clone());
            if std::env::var_os("CHIBURU_CONTINUATION_EXITS").as_deref() != Some("0".as_ref()) {
                self.exits = Some(Default::default());
            }
        }
    }

    pub(super) fn common_exit(&mut self, m: &Machine, stop: Option<usize>, yes: usize, no: usize) -> Option<crate::value::Value> {
        self.exits.as_mut()?.common(m, self.base, stop, yes, no)
    }

    pub(super) fn boundaries(&self) -> &[Boundary] { &self.cuts }
    pub(super) fn has_room(&self) -> bool { self.cuts.len() < MAX_NESTING }

    pub(super) fn pending(&self) -> Vec<NodeId> {
        self.frontiers[..=self.cuts.len()].iter()
            .flat_map(|level| level.ready.iter().map(|(_, (slot, _))| *slot)
                .chain(level.decisions.pending().flat_map(|input|
                    input.edges.iter().copied().chain([input.job.0])))).collect()
    }

    pub(super) fn open(&mut self, mut cut: Boundary) {
        cut.references = Some(self.references.clone());
        self.cuts.push(cut);
        if self.cuts.len() == self.frontiers.len() {
            self.frontiers.push(Frontier::default());
        }
    }

    pub(super) fn protect(&mut self, m: &Machine, plan: &Plan, stop: Option<usize>) -> Option<usize> {
        if self.has_room() {
            if let Some(cut) = Boundary::graph(m, plan, stop, true) {
                let target = cut.stop(m);
                self.open(cut);
                return target.or(stop);
            }
        }
        stop
    }

    pub(super) fn fork(&mut self, m: &Machine, plan: &Plan, stop: Option<usize>,
                       site: Site, profile: &mut Option<Profile>) {
        let stop = self.protect(m, plan, stop);
        if !self.has_room() { return; }
        let local = Boundary::new(m, plan, stop);
        if self.returns && local.as_ref().is_none_or(|b| !b.local_join())
            && self.cuts.len() + usize::from(local.is_some()) < MAX_NESTING
        {
            if let Some(cut) = Boundary::returning(m, plan, self.base, &self.cuts, self.entry) {
                self.open(cut);
            }
        }
        if let Some(cut) = local {
            self.open(cut);
            if let Some(p) = profile {
                p.join(site, "forward_continuation_cut", 0);
                if self.entry && p.census.as_ref().is_some_and(|c| c.matches(site)) {
                    self.frontiers[self.cuts.len()].measurement = Some((plan.instruction_visits, site));
                }
            }
        }
    }

    pub(super) fn handler(&mut self, m: &Machine, handler: usize) -> Option<(&mut handler_flow::Queue, u64)> {
        let owner = self.cuts.iter().rposition(|cut| cut.contains_handler(m)).map_or(0, |i| i + 1);
        let siblings = self.frontiers[owner..=self.cuts.len()].iter().rev()
            .flat_map(|level| level.ready.iter().map(|(ticket, (_, m))| (*ticket, m))
                .chain(level.decisions.pending().map(|input| (input.ticket, &input.job.1))));
        let producer = self.frontiers[owner].handlers.producer(m, handler, siblings)?;
        Some((&mut self.frontiers[owner].handlers, producer))
    }

    pub(super) fn arrival(&mut self, m: &Machine) -> Option<&mut Boundary> {
        self.cuts.iter_mut().rev().find(|cut| cut.arrived(m))
    }

    // Suspend at a real split, even when no static meeting exists. A
    // private chain of appointments can travel with the decision until
    // the nearest frontier with another producer. Never detach a group
    // that has already received a sibling, an exception, or a proof trial.
    pub(super) fn decision(&mut self, job: Job, test: Test, plan: &mut Plan, profile: &mut Option<Profile>)
        -> Option<(Job, Test)>
    {
        let m = &job.1;
        if self.entry_state.is_none() || m.native_admission.borrow().dirty
            || m.iterator_return.is_some() || m.source_loop.is_some() || m.pure_array_callback
            || !m.effects.is_empty() || m.handler_arrival.is_some() || m.region_materializations.is_some()
            || m.world.request_dispatch_changed || m.world.request_constants_changed
        { return Some((job, test)); }
        let mut depth = self.cuts.len();
        let entry = self.entry_state.as_ref().unwrap();
        for level in &mut self.frontiers[..depth] {
            if level.decisions.absorb(&job, &test, self.issued, entry, plan, profile) {
                self.issued += 1;
                return None;
            }
        }
        loop {
            let level = &self.frontiers[depth];
            if !level.ready.is_empty() || level.decisions.collecting() != 0 { break; }
            if depth == 0 || !level.handlers.is_empty() || level.measurement.is_some()
                || level.decisions.pending().next().is_some() || !self.cuts[depth - 1].unoccupied()
            { return Some((job, test)); }
            depth -= 1;
        }
        let level = &mut self.frontiers[depth];
        if level.decisions.collecting() >= WAVE_LIMIT || level.decisions.collecting() == 0
            && !level.ready.iter().any(|(_, (_, peer))| decisions::producer(m, peer))
        { return Some((job, test)); }
        let cuts = self.cuts.split_off(depth);
        if let Some(p) = profile {
            p.scheduling.parked += 1;
            p.scheduling.crossed_boundaries += cuts.len();
        }
        level.decisions.push(Pending { ticket: self.issued, job, test, cuts, edges: Vec::new(), bound: 0 });
        self.issued += 1;
        None
    }

    pub(super) fn expand(&mut self, (slot, m): Job, branch: Test, root: NodeId,
        plan: &mut Plan, work: &mut Vec<Job>, forks: &mut crate::analysis_limits::Branches,
        profile: &mut Option<Profile>) -> super::R<()>
    {
        let Test { site, value, test, nil, yes: yes_pc, no: no_pc, region_stop } = branch;
        // Private boundaries can disappear when their producers coalesce.
        let stop = self.cuts.iter().filter_map(|cut| cut.stop(&m)).chain(region_stop).min();
        if let Some(p) = profile { p.fork(site, "condition"); }
        let guarded = guard_continuation(&m, yes_pc, no_pc);
        let tail_first = guarded && !retry_guard(&m, yes_pc, no_pc);
        if guarded {
            self.protect(&m, plan, stop);
            // A literal fallback and a reflective call can both return
            // false to the same consumer. In a loop their continuation
            // includes all later candidates. Keep the preferred arm first
            // but wait for its sibling at the caller's result test.
            if self.has_room() {
                if let Some(cut) = Boundary::returning(&m, plan, self.base, &self.cuts, false) {
                    self.open(cut);
                }
            }
        } else {
            self.fork(&m, plan, stop, site, profile);
        }
        forks.expand(root, &m, 1)?;
        let mut yes = m.clone();
        let mut no = m;
        super::refine(&mut yes, &value, &test, nil, true);
        super::refine(&mut no, &value, &test, nil, false);
        yes.stack.last_mut().unwrap().pc = yes_pc;
        no.stack.last_mut().unwrap().pc = no_pc;
        use crate::plan::Node;
        let y = plan.push(Node::Response);
        let n = plan.push(Node::Response);
        plan.nodes[slot.0 as usize] = Node::Branch { test, yes: y, no: n };
        if self.entry {
            if let Some(p) = profile {
                p.source_condition(site);
                if let Some(census) = &mut p.census {
                    census.edge("branch", site, y, &yes);
                    census.edge("branch", site, n, &no);
                }
            }
        }
        if let Some(exits) = &mut self.exits {
            exits.side_exit(y, &yes, self.base, &self.cuts, profile);
            exits.side_exit(n, &no, self.base, &self.cuts, profile);
        }
        if tail_first {
            work.push((y, yes));
            work.push((n, no));
        } else {
            work.push((n, no));
            work.push((y, yes));
        }
        Ok(())
    }

    // Only a drained group can release its continuation. A retry gets a
    // distinct frontier, never siblings that were pending before the split.
    pub(super) fn next(&mut self, batch: &mut Vec<Job>, plan: &mut Plan, profile: &mut Option<Profile>) -> super::R<Option<(NodeId, Machine, Option<Test>)>> {
        let mut reduced = false;
        loop {
            let depth = self.cuts.len();
            let group = &mut self.frontiers[depth];
            // Independent activations and already reduced runs keep source
            // order. Only siblings with a common return compete for a turn.
            let grouped = !reduced && self.cuts.last().is_some_and(Boundary::returns);
            if !batch.is_empty() {
                if let Some(exits) = &mut self.exits {
                    exits.forward(batch, self.base, &self.cuts, plan, profile);
                }
            }
            if let Some(clock) = profile.as_mut().filter(|_| self.entry).and_then(|p| p.span.as_mut()) {
                clock.charge(plan.instruction_visits);
                clock.publish(batch.iter().map(|job| job.0));
            }
            let grouped = self.order.prepare(batch, grouped);
            group.publish(batch, grouped, &mut self.issued, profile);
            let tickets = group.ready.iter().map(|(ticket, _)| *ticket)
                .chain(group.decisions.pending().map(|input| input.ticket));
            if let Some((slot, m)) = group.handlers.resume(plan, tickets) {
                if let Some(s) = profile.as_mut().filter(|_| self.entry).and_then(|p| p.span.as_mut()) { s.barrier(); }
                return Ok(Some((slot, m, None)));
            }
            if let Some((_, (slot, mut m))) = group.ready.pop_front() {
                if let Some(s) = profile.as_mut().filter(|_| self.entry).and_then(|p| p.span.as_mut()) { s.dispatch(slot); }
                if let Some(exits) = &mut self.exits { exits.resume(slot, &mut m)?; }
                return Ok(Some((slot, m, None)));
            }
            if let Some(pending) = group.decisions.next(plan, self.entry_state.as_ref(), profile) {
                if let Some(s) = profile.as_mut().filter(|_| self.entry).and_then(|p| p.span.as_mut()) { s.barrier(); }
                self.cuts.extend(pending.cuts);
                return Ok(Some((pending.job.0, pending.job.1, Some(pending.test))));
            }
            let Some(releasing) = self.cuts.pop() else { return Ok(None) };
            if let Some(s) = profile.as_mut().filter(|_| self.entry).and_then(|p| p.span.as_mut()) { s.barrier(); }
            let inputs = releasing.trial_inputs;
            let next = releasing.resume(plan, batch, profile);
            reduced = true;
            if let Some((start, site)) = group.measurement.take() {
                let c = profile.as_mut().unwrap().census.as_mut().unwrap();
                c.cut(site, plan.instruction_visits - start);
                for (slot, m) in batch.iter() { c.edge("after_join", site, *slot, m); }
            }
            if let (Some(inputs), Some(p)) = (inputs, profile.as_mut()) {
                p.trial_cut(inputs, batch.len());
            }
            if let Some(next) = next {
                let outer = self.cuts.iter().filter_map(|b| b.stop(&batch[0].1)).min();
                let earlier = next.guard_arm(batch);
                if outer.is_none_or(|end| next.target() < end) { self.open(next); }
                if let Some(cut) = earlier.filter(|cut| self.has_room() && outer.is_none_or(|end| cut.target() < end)) {
                    self.open(cut);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{machine::Call, value::Value, world::World};
    use serde_json::json;

    fn caller() -> Machine { caller_with_selector("probe") }

    fn caller_with_selector(selector: &str) -> Machine {
        caller_with_exit(selector, "RETURN")
    }

    fn caller_with_exit(selector: &str, op: &str) -> Machine {
        let mut m = Machine::new(World::new(json!({
            "classes": {}, "methods": {}, "objects": [],
            "ireps": [{"id": 1, "nregs": 3, "ilen": 2, "symbols": [selector], "instructions": [
                {"pc": 0, "op": "SEND0", "args": [1, 0]},
                {"pc": 1, "op": op, "args": [1]}
            ]}]
        })).unwrap()).unwrap();
        m.enter(Call {
            rid: 1, receiver: Value::Nil, args: vec![], closure: Value::Nil, block: Value::Nil,
            keywords: vec![], entry: None, destination: 1,
        }).unwrap();
        m
    }

    #[test]
    fn store_retry_prefers_the_same_guard_and_symbol_in_one_loop_only() {
        let mut m = caller_with_selector("send");
        m.stack[0].registers[1] = Value::Symbol("left".into());
        let mut stop = crate::source_while::Stop::with_latch(Value::Local(900), 1);
        stop.store_discovery = Some(Default::default());
        m.source_loop = Some(stop);
        let mut replay = m.clone();
        assert!(!retry_guard(&replay, 0, 1));
        remember_store(&m);
        assert!(retry_guard(&replay, 0, 1));
        assert!(!retry_guard(&replay, 1, 2));
        replay.stack[0].registers[1] = Value::Symbol("right".into());
        assert!(!retry_guard(&replay, 0, 1));
        m.source_loop.as_mut().unwrap().store_discovery = Some(Default::default());
        assert!(!retry_guard(&m, 0, 1));
    }

    #[test]
    fn discovery_only_samples_the_guard_that_suspended_the_loop() {
        let mut m = caller_with_exit("send", "RETFALSE");
        let mut stop = crate::source_while::Stop::with_latch(Value::Local(900), 1);
        stop.store_discovery = Some(Default::default());
        m.source_loop = Some(stop);
        m.stack[0].registers[1] = Value::Symbol("left".into());
        let selector = (1, 0, "right".into());
        assert_eq!(retry_edge(&m, 0, 1, &selector), Some(false));
        m.stack[0].registers[1] = Value::Symbol("right".into());
        assert_eq!(retry_edge(&m, 0, 1, &selector), Some(true));
        assert_eq!(retry_edge(&m, 0, 1, &(2, 0, "right".into())), None);
        assert_eq!(retry_edge(&m, 0, 1, &(1, 1, "right".into())), None);
        m.stack[0].registers[1] = Value::Nil;
        assert_eq!(retry_edge(&m, 0, 1, &selector), None);
        let mut computed = caller_with_selector("send");
        computed.source_loop = m.source_loop;
        computed.stack[0].registers[1] = Value::Symbol("left".into());
        assert_eq!(retry_edge(&computed, 0, 1, &selector), None);
    }

    #[test]
    fn siblings_advance_before_another_split_and_pressure_loses_no_work() {
        let m = caller();
        let mut group = Frontier::default();
        let mut issued = 0;
        let batch = |i| vec![(NodeId(i + 1), m.clone()), (NodeId(i), m.clone())];
        group.publish(&mut batch(0), true, &mut issued, &mut None);
        assert_eq!((group.ready.pop_front().unwrap().1).0, NodeId(0));
        group.publish(&mut batch(2), true, &mut issued, &mut None);
        assert_eq!((group.ready.pop_front().unwrap().1).0, NodeId(1));
        for i in (4..=WAVE_LIMIT as u32).step_by(2) {
            group.publish(&mut batch(i), true, &mut issued, &mut None);
        }
        group.publish(&mut batch(WAVE_LIMIT as u32 + 2), true, &mut issued, &mut None);
        assert_eq!((group.ready[0].1).0, NodeId(WAVE_LIMIT as u32 + 2));
        let mut ids: Vec<_> = group.ready.into_iter().map(|(_, (id, _))| id.0).collect();
        ids.sort_unstable();
        assert_eq!(ids, (2..WAVE_LIMIT as u32 + 4).collect::<Vec<_>>());
    }

    #[test]
    fn a_nested_return_waits_for_its_own_producers_only() {
        let mut m = caller();
        let mut plan = Plan::default();
        let mut s = Scheduler::new(1, true, false);
        let mut batch = vec![(NodeId(2), m.clone()), (NodeId(1), m.clone())];
        assert_eq!(s.next(&mut batch, &mut plan, &mut None).unwrap().unwrap().0, NodeId(1));
        s.open(Boundary::dispatch(&m, &plan, None).unwrap());
        m.stack[0].pc = 1;
        let mut unrelated = caller();
        unrelated.stack[0].pc = 1;
        assert!(s.arrival(&unrelated).is_none());
        s.arrival(&m).unwrap().suspend(NodeId(3), m.clone());
        batch.push((NodeId(4), m));
        assert_eq!(s.next(&mut batch, &mut plan, &mut None).unwrap().unwrap().0, NodeId(4));
        // The last producer terminates without an arrival.
        assert_eq!(s.next(&mut batch, &mut plan, &mut None).unwrap().unwrap().0, NodeId(3));
        assert_eq!(s.next(&mut batch, &mut plan, &mut None).unwrap().unwrap().0, NodeId(2));
        assert!(s.next(&mut batch, &mut plan, &mut None).unwrap().is_none());
    }
}

#[cfg(test)]
mod order_tests {
    use super::Order;

    #[test]
    fn diagnostic_orders_only_permute_ready_edges() {
        assert_eq!(Order::parse("random"), None);
        assert_eq!(Order::parse("random:-1"), None);
        let edges = [1, 2, 3, 4, 5, 6];
        let mut reverse = edges;
        assert!(Order::Reverse.prepare(&mut reverse, true));
        assert_eq!(reverse, [6, 5, 4, 3, 2, 1]);
        let mut shuffled = edges;
        let mut again = edges;
        let mut a = Order::parse("random:42").unwrap();
        let mut b = a;
        for _ in 0..5 {
            assert!(!a.prepare(&mut shuffled, false));
            assert!(b.prepare(&mut again, true));
            assert_eq!(shuffled, again);
            let mut sorted = shuffled;
            sorted.sort();
            assert_eq!(sorted, edges);
        }
        assert_ne!(shuffled, edges);
        assert!(Order::Breadth.prepare(&mut shuffled, false));
        assert!(!Order::Depth.prepare(&mut shuffled, true));
    }
}
