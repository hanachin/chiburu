//! A fork produces work in a continuation's own queue. Nested continuations
//! reduce their exits before publishing them to the enclosing queue. An edge
//! can also leave the group by returning, raising or reaching an outer join.
mod decisions;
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

#[derive(Default)]
struct Frontier {
    ready: VecDeque<(u64, Job)>,
    handlers: handler_flow::Queue,
    decisions: Wave,
    measurement: Option<(u64, Site)>,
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
    base: usize,
    entry: bool,
    returns: bool,
    issued: u64,
    entry_state: Option<crate::state::State>,
}

impl Scheduler {
    pub(super) fn new(base: usize, entry: bool, native: bool) -> Self {
        Self {
            frontiers: vec![Frontier::default()], cuts: Vec::new(), base, entry,
            returns: entry || native, issued: 0, entry_state: None,
        }
    }

    pub(super) fn collect(&mut self, initial: &Machine) {
        if self.returns && !initial.pure_array_callback && initial.iterator_return.is_none()
            && initial.source_loop.is_none() && initial.region_materializations.is_none()
            && std::env::var_os("CHIBURU_CONTINUATION_WORKLIST").as_deref() != Some("0".as_ref())
        {
            self.entry_state = Some(initial.state.clone());
        }
    }

    pub(super) fn boundaries(&self) -> &[Boundary] { &self.cuts }
    pub(super) fn has_room(&self) -> bool { self.cuts.len() < MAX_NESTING }

    pub(super) fn pending(&self) -> Vec<NodeId> {
        self.frontiers[..=self.cuts.len()].iter()
            .flat_map(|level| level.ready.iter().map(|(_, (slot, _))| *slot)
                .chain(level.decisions.pending().flat_map(|input|
                    input.edges.iter().copied().chain([input.job.0])))).collect()
    }

    pub(super) fn open(&mut self, cut: Boundary) {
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
        self.fork(&m, plan, stop, site, profile);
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
        work.push((n, no));
        work.push((y, yes));
        Ok(())
    }

    // Only a drained group can release its continuation. A retry gets a
    // distinct frontier, never siblings that were pending before the split.
    pub(super) fn next(&mut self, batch: &mut Vec<Job>, plan: &mut Plan, profile: &mut Option<Profile>) -> Option<(NodeId, Machine, Option<Test>)> {
        let mut reduced = false;
        loop {
            let depth = self.cuts.len();
            let group = &mut self.frontiers[depth];
            // Independent activations and already reduced runs keep source
            // order. Only siblings with a common return compete for a turn.
            let grouped = !reduced && self.cuts.last().is_some_and(Boundary::returns);
            group.publish(batch, grouped, &mut self.issued, profile);
            let tickets = group.ready.iter().map(|(ticket, _)| *ticket)
                .chain(group.decisions.pending().map(|input| input.ticket));
            if let Some((slot, m)) = group.handlers.resume(plan, tickets) {
                return Some((slot, m, None));
            }
            if let Some((_, (slot, m))) = group.ready.pop_front() { return Some((slot, m, None)); }
            if let Some(pending) = group.decisions.next(plan, self.entry_state.as_ref(), profile) {
                self.cuts.extend(pending.cuts);
                return Some((pending.job.0, pending.job.1, Some(pending.test)));
            }
            let releasing = self.cuts.pop()?;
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
                if outer.is_none_or(|end| next.target() < end) { self.open(next); }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{machine::Call, value::Value, world::World};
    use serde_json::json;

    fn caller() -> Machine {
        let mut m = Machine::new(World::new(json!({
            "classes": {}, "methods": {}, "objects": [],
            "ireps": [{"id": 1, "nregs": 3, "ilen": 2, "symbols": ["probe"], "instructions": [
                {"pc": 0, "op": "SEND0", "args": [1, 0]},
                {"pc": 1, "op": "RETURN", "args": [1]}
            ]}]
        })).unwrap()).unwrap();
        m.enter(Call {
            rid: 1, receiver: Value::Nil, args: vec![], closure: Value::Nil, block: Value::Nil,
            keywords: vec![], entry: None, destination: 1,
        }).unwrap();
        m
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
        assert_eq!(s.next(&mut batch, &mut plan, &mut None).unwrap().0, NodeId(1));
        s.open(Boundary::dispatch(&m, &plan, None).unwrap());
        m.stack[0].pc = 1;
        let mut unrelated = caller();
        unrelated.stack[0].pc = 1;
        assert!(s.arrival(&unrelated).is_none());
        s.arrival(&m).unwrap().suspend(NodeId(3), m.clone());
        batch.push((NodeId(4), m));
        assert_eq!(s.next(&mut batch, &mut plan, &mut None).unwrap().0, NodeId(4));
        // The last producer terminates without an arrival.
        assert_eq!(s.next(&mut batch, &mut plan, &mut None).unwrap().0, NodeId(3));
        assert_eq!(s.next(&mut batch, &mut plan, &mut None).unwrap().0, NodeId(2));
        assert!(s.next(&mut batch, &mut plan, &mut None).is_none());
    }
}
