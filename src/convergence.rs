//! Convergence limits for fixed-point rounds and the request work queue.
use crate::{builtins::Failure, ids::NodeId, machine::Machine};
use std::{cell::Cell, collections::HashSet};

pub(crate) const INITIAL_ROUNDS: usize = 128;
pub(crate) const DEFAULT_WINDOW: u64 = 3_000_000;

fn positive_setting(name: &str) -> Result<Option<u64>, Failure> {
    std::env::var_os(name).map(|text| {
        text.to_str().and_then(|s| s.parse().ok()).filter(|&v| v > 0)
            .ok_or_else(|| Failure::Refusal(format!("invalid {name}")))
    }).transpose()
}

/// Work done by entry analysis, including failed attempts and optional
/// replays. No work is subtracted on rollback or on a cache hit.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, serde::Serialize)]
struct AnalysisWork {
    passes: u64,
    instruction_visits: u64,
    branch_forks: u64,
    native_body_analyses: u64,
}

#[derive(Debug, serde::Serialize)]
struct Attempt {
    phase: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    caller_retry: Option<crate::recursive_methods::RetryStats>,
    instruction_visits: u64,
    branch_forks: u64,
    native_body_analyses: u64,
}

#[derive(Default)]
pub(crate) struct TotalWork {
    limit: Option<u64>,
    cost: Cell<AnalysisWork>,
    attempts: std::cell::RefCell<Vec<Attempt>>,
    pub(crate) refusals: std::cell::RefCell<crate::analysis_refusal::History>,
}

impl TotalWork {
    pub(crate) fn remember_refusal(&self, reason: &str, trace: &crate::analysis_refusal::Trace) -> usize {
        let visits = self.attempts.borrow().last().map_or(0, |attempt| attempt.instruction_visits);
        self.refusals.borrow_mut().record(reason, trace, visits)
    }

    pub(crate) fn explain_failure(&self, error: Failure) -> Failure {
        match (error, self.refusals.borrow().first()) {
            (Failure::Budget(limit), Some(first)) =>
                Failure::Budget(format!("{limit}; first admission refusal: {first}")),
            (Failure::Refusal(reason), Some(first)) if reason != first =>
                Failure::Refusal(format!("{reason}; first admission refusal: {first}")),
            (other, _) => other,
        }
    }

    pub(crate) fn configured() -> Result<Self, Failure> {
        Ok(Self {
            limit: positive_setting("CHIBURU_NATIVE_ANALYSIS_TOTAL_BUDGET")?,
            ..Self::default()
        })
    }

    pub(crate) fn begin(&self, phase: &'static str) {
        let mut cost = self.cost.get();
        cost.passes += 1;
        self.cost.set(cost);
        self.attempts.borrow_mut().push(Attempt {
            phase, caller_retry: None, instruction_visits: 0, branch_forks: 0, native_body_analyses: 0,
        });
    }

    pub(crate) fn record_retries(&self, stats: &crate::recursive_methods::RetryStats) {
        if stats.hits != 0 || !stats.misses.is_empty() {
            self.attempts.borrow_mut().last_mut().unwrap().caller_retry = Some(stats.clone());
        }
    }

    pub(crate) fn charge(&self, visits: u64, forks: u64, bodies: u64) {
        let mut cost = self.cost.get();
        cost.instruction_visits = cost.instruction_visits.saturating_add(visits);
        cost.branch_forks += forks;
        cost.native_body_analyses += bodies;
        self.cost.set(cost);
        let mut attempts = self.attempts.borrow_mut();
        let attempt = attempts.last_mut().unwrap();
        attempt.instruction_visits += visits;
        attempt.branch_forks += forks;
        attempt.native_body_analyses += bodies;
    }

    pub(crate) fn finish(&self, report: &mut serde_json::Value) {
        let cost = self.cost.get();
        report["work"] = serde_json::json!(cost);
        report["work_attempts"] = serde_json::json!(self.attempts.borrow().as_slice());
    }

    pub(crate) fn exhausted(&self) -> Option<Failure> {
        let visits = self.cost.get().instruction_visits;
        self.limit.filter(|&limit| visits >= limit).map(|limit| {
            Failure::Budget(format!("request analysis total budget after {visits} instruction visits (limit {limit})"))
        })
    }

    pub(crate) fn constrain_pass(&self, mut policy: Policy) -> Result<Policy, Failure> {
        if let Some(error) = self.exhausted() { return Err(error); }
        let cost = self.cost.get();
        if let Some(limit) = self.limit {
            policy.ceiling = policy.ceiling.min(limit - cost.instruction_visits);
        }
        Ok(policy)
    }
}

/// An extra round is justified only by a new semantic state on an unchanged
/// source graph. Keep counters, arena IDs and emitted node counts out of S.
pub(crate) struct Rounds<S> {
    limit: usize,
    maximum: usize,
    seen: Vec<S>,
}

impl<S: PartialEq> Rounds<S> {
    pub(crate) fn new(slots: usize) -> Self {
        Self {
            limit: INITIAL_ROUNDS,
            maximum: INITIAL_ROUNDS.saturating_add(slots.saturating_mul(4)),
            seen: Vec::new(),
        }
    }

    pub(crate) fn next(
        &mut self, round: usize, grew: bool, state: impl FnOnce() -> S,
    ) -> Result<(), &'static str> {
        if round < INITIAL_ROUNDS / 2 { return Ok(()); }
        let current = state();
        let repeated = self.seen.contains(&current);
        if !repeated { self.seen.push(current); }
        if round < self.limit { return Ok(()); }
        if repeated { return Err("repeated inference state"); }
        if grew { return Err("inference graph still growing"); }
        if self.limit == self.maximum { return Err("source slot limit"); }
        self.limit += 1;
        Ok(())
    }
}

#[derive(Clone, Copy, Debug)]
pub(crate) struct Policy {
    pub(crate) window: Option<u64>,
    pub(crate) ceiling: u64,
    pub(crate) slots: usize,
    pub(crate) skip_graph_partitions: bool,
    pub(crate) block_versions: crate::effect_join::BlockVersions,
}

impl Policy {
    pub(crate) fn configured(world: &crate::world::World) -> Result<Self, Failure> {
        let slots = world.records.values().fold(0usize, |total, record| {
            total.saturating_add(1).saturating_add(record["nlocals"].as_u64().unwrap_or(0) as usize)
        });

        let mode = std::env::var_os("CHIBURU_BLOCK_VERSION_POLICY");
        let mode = mode.as_ref().map(|s| s.to_str().ok_or("invalid CHIBURU_BLOCK_VERSION_POLICY")).transpose()?;
        let block_versions = crate::effect_join::BlockVersions::configured(
            positive_setting("CHIBURU_BLOCK_VERSION_LIMIT")?.unwrap_or(0), mode)?;
        Ok(if let Some(ceiling) = positive_setting("CHIBURU_NATIVE_ANALYSIS_BUDGET")? {
            Self { window: None, ceiling, slots, block_versions, skip_graph_partitions: false }
        } else {
            let window = positive_setting("CHIBURU_NATIVE_ANALYSIS_WINDOW")?.unwrap_or(DEFAULT_WINDOW);
            let windows = (slots as u64).saturating_mul(4).saturating_add(1);
            Self { window: Some(window), ceiling: window.saturating_mul(windows), slots, block_versions, skip_graph_partitions: false }
        })
    }
}

#[derive(Debug)]
pub(crate) struct Work {
    pub(crate) window: u64,
    next: u64,
    baseline_at: u64,
    discovery: Option<Discovery>,
    baseline: usize,
    method_facts: HashSet<(u64, u16, Option<crate::expr::Encoding>, bool)>,
    baseline_facts: usize,
    observed: HashSet<(u64, usize)>,
    // Only an alternative already pending at the first half-window may
    // justify one extra interval when all source locations are familiar.
    initial_alternatives: Option<HashSet<NodeId>>,
    outer: u64,
    dispatch_changed: bool,
    stopped: Option<String>,
    pub(crate) checkpoints: Vec<serde_json::Value>,
}

#[derive(Debug)]
struct Discovery {
    next: u64,
    previous: Option<(u64, usize)>,
}

impl Work {
    pub(crate) fn new(window: u64) -> Self {
        Self {
            window, next: window, baseline_at: window / 2, baseline: 0, baseline_facts: 0,
            discovery: Some(Discovery { next: window / 2, previous: None }),
            method_facts: HashSet::new(), observed: HashSet::new(), initial_alternatives: None, outer: 0,
            dispatch_changed: false, stopped: None, checkpoints: Vec::new(),
        }
    }

    pub(crate) fn check(&self) -> Result<(), Failure> {
        match &self.stopped {
            Some(detail) => Err(Failure::Budget(detail.clone())),
            None => Ok(()),
        }
    }

    pub(crate) fn outer_visits(&self) -> u64 { self.outer }

    pub(crate) fn record_combined_visit(&mut self) {
        // Preserve the cadence of discovery checks across a fused transfer.
        // The ordinary work window and the budget still use actual visits.
        if let Some(discovery) = &mut self.discovery {
            discovery.next = discovery.next.saturating_sub(1);
        }
    }

    fn discovery_checkpoint(&mut self, m: &Machine, total: u64) -> bool {
        let Some(discovery) = &mut self.discovery else { return false };
        if total < discovery.next || total >= self.next { return false; }
        let mut admission = m.native_admission.borrow_mut();
        if !admission.can_restart_discovery_early() {
            // Keep the ordinary work window for a stable pass.
            self.discovery = None;
            return false;
        }
        let functions = m.recursive_methods.borrow();
        let progress = (admission.revision, functions.functions.iter().filter(|f| f.body.is_some()).count());
        if discovery.previous == Some(progress) {
            admission.mark_early_discovery_restart();
            self.discovery = None;
            return true;
        }
        // Publish completed signatures too. When the dirty pass is still
        // learning, give it another short interval before discarding it.
        discovery.previous = Some(progress);
        discovery.next = total.saturating_add((self.window / 16).max(1));
        false
    }

    pub(crate) fn observe(
        &mut self, m: &Machine, visits: u64, native: bool, nodes: usize, forks: usize,
        pending: Option<&dyn Fn() -> Vec<NodeId>>,
    ) -> Result<(), Failure> {
        self.check()?;
        self.dispatch_changed |= m.world.request_dispatch_changed;
        if !native { self.outer = visits; }
        let completed_native = m.recursive_methods.borrow().visits;
        let total = self.outer.saturating_add(completed_native).saturating_add(if native { visits } else { 0 });
        let frame = m.stack.last().ok_or("missing work queue activation")?;
        self.observed.insert((frame.record.id, frame.pc));
        let restart_early = !native && self.discovery_checkpoint(m, total);
        if total < self.baseline_at && !restart_early { return Ok(()); }
        // Track source locations and method facts independently of emitted graph size.
        self.method_facts.extend(m.recursive_methods.borrow().functions.iter()
            .filter(|f| f.summary.types != 0 || f.body.is_some())
            .map(|f| (f.rid, f.summary.types, f.summary.encoding, f.body.is_some())));
        if total < self.next && !restart_early {
            self.initial_alternatives = pending.map(|work| work().into_iter().collect());
            self.baseline_facts = self.method_facts.len();
            self.baseline = self.observed.len();
            self.baseline_at = self.next;
            return Ok(());
        }
        let new_facts = self.method_facts.len() - self.baseline_facts;
        let discovered = self.observed.len() - self.baseline;
        let mut dequeued = 0;
        if let (Some(before), Some(work)) = (&self.initial_alternatives, pending) {
            let remaining = work().iter().filter(|id| before.contains(id)).count();
            dequeued = before.len().saturating_sub(remaining);
        }
        let reason = if m.native_admission.borrow().dirty {
            "restart_with_learned_facts"
        } else if self.dispatch_changed {
            "changed_source_graph"
        } else if discovered > 0 || new_facts > 0 {
            "extend"
        } else if dequeued > 0 {
            "drain_entry_queue"
        } else {
            "no_new_source_facts"
        };
        let row = serde_json::json!({
            "visits": total, "outer_visits": self.outer,
            "early_discovery_restart": restart_early,
            "distinct_source_sites": self.observed.len(), "new_source_sites": discovered,
            "distinct_method_facts": self.method_facts.len(), "new_method_facts": new_facts,
            "reason": reason, "dequeued_initial_alternatives": dequeued,
            "graph_nodes": nodes, "branch_forks": forks,
            "scope": if native { "native_body" } else { "entry" },
            "irep": frame.record.id, "index": frame.pc,
        });
        if let Some(trace) = &m.trace_log { trace.checkpoint(row.clone()); }
        self.checkpoints.push(row);
        // A fresh stream of forks cannot renew this allowance.
        if reason == "drain_entry_queue" { self.initial_alternatives = None; }
        if !matches!(reason, "extend" | "drain_entry_queue") {
            self.stopped = Some(format!("analysis checkpoint: {reason} after {total} visits; at {}", crate::analysis_limits::stack(m)));
            return self.check();
        }
        self.baseline = self.observed.len();
        self.baseline_facts = self.method_facts.len();
        self.next = total.saturating_add(self.window);
        self.baseline_at = self.next;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn budget_keeps_the_first_refusal_and_the_limit() {
        let work = TotalWork::default();
        work.remember_refusal("write at 12:4", &Default::default());
        work.remember_refusal("different branch", &Default::default());
        assert_eq!(work.explain_failure(Failure::Budget("limit 42".into())),
            Failure::Budget("limit 42; first admission refusal: write at 12:4".into()));
        assert_eq!(work.explain_failure(Failure::SharedArrayDomain), Failure::SharedArrayDomain);
    }

    #[test]
    fn request_work_budget_follows_visits_across_passes() {
        let total = TotalWork { limit: Some(45), ..Default::default() };
        let policy = Policy { window: Some(16), ceiling: 30, slots: 2, block_versions: Default::default(), skip_graph_partitions: false };
        let first = total.constrain_pass(policy).unwrap();
        assert_eq!(first.ceiling, 30);
        total.begin("admission");
        total.charge(21, 0, 0);
        let next = total.constrain_pass(policy).unwrap();
        assert_eq!((next.window, next.ceiling), (Some(16), 24));
        total.begin("admission");
        total.charge(24, 0, 0);
        assert!(matches!(total.constrain_pass(policy), Err(Failure::Budget(_))));
    }

    #[test]
    fn entry_work_includes_each_attempt_even_when_the_result_is_discarded() {
        let total = TotalWork::default();
        total.begin("admission");
        total.charge(300, 14, 3);
        total.begin("graph_partition_replay");
        total.charge(90, 8, 1);
        let mut report = serde_json::json!({});
        total.finish(&mut report);
        assert_eq!(report["work"], serde_json::json!({
            "passes": 2, "instruction_visits": 390, "branch_forks": 22, "native_body_analyses": 4,
        }));
        assert_eq!(report["work_attempts"][1]["phase"], "graph_partition_replay");
    }

    #[test]
    fn novel_states_extend_to_the_structural_limit() {
        let mut rounds = Rounds::new(2);
        for n in 1..136 {
            assert_eq!(rounds.next(n, false, || n), Ok(()));
        }
        assert_eq!(rounds.next(136, false, || 136), Err("source slot limit"));
    }

    #[test]
    fn repeated_states_and_graph_growth_stop_extension() {
        for (period, grew, reason) in [(2, false, "repeated inference state"), (129, true, "inference graph still growing")] {
            let mut rounds = Rounds::new(4);
            for n in 1..128 {
                assert_eq!(rounds.next(n, grew, || n % period), Ok(()));
            }
            assert_eq!(rounds.next(128, grew, || 128 % period), Err(reason));
        }
    }

    fn entry_machine() -> Machine {
        use crate::{machine::Call, value::Value, world::World};
        let snapshot = serde_json::json!({
            "classes": {}, "methods": {}, "objects": [], "ireps": [{
                "id": 1, "nregs": 2, "ilen": 2,
                "instructions": [{"pc": 0, "op": "NOP"}, {"pc": 1, "op": "RETNIL"}],
            }]
        });
        let mut m = Machine::new(World::new(snapshot).unwrap()).unwrap();
        m.enter(Call {
            rid: 1, receiver: Value::Nil, args: vec![], closure: Value::Nil,
            block: Value::Nil, keywords: vec![], entry: None, destination: 0,
        }).unwrap();
        m
    }

    #[test]
    fn draining_an_original_alternative_buys_only_one_window() {
        let m = entry_machine();
        let mut work = Work::new(10);
        let before = [(NodeId(2), m.clone()), (NodeId(3), m.clone())];
        let after = [(NodeId(2), m.clone()), (NodeId(4), m.clone()), (NodeId(5), m.clone())];
        work.observe(&m, 5, false, 3, 2, Some(&|| before.iter().map(|(id, _)| *id).collect())).unwrap();
        work.observe(&m, 10, false, 6, 5, Some(&|| after.iter().map(|(id, _)| *id).collect())).unwrap();
        assert_eq!(work.checkpoints[0]["reason"], "drain_entry_queue");
        assert_eq!(work.checkpoints[0]["dequeued_initial_alternatives"], 1);
        assert!(work.observe(&m, 20, false, 8, 8, Some(&Vec::new)).is_err());

        let mut growing = Work::new(10);
        growing.observe(&m, 5, false, 3, 2, Some(&|| before[..1].iter().map(|(id, _)| *id).collect())).unwrap();
        assert!(growing.observe(&m, 10, false, 6, 5, Some(&|| after.iter().map(|(id, _)| *id).collect())).is_err());
        assert_eq!(growing.checkpoints[0]["reason"], "no_new_source_facts");
    }

    #[test]
    fn a_window_extends_for_a_new_site_and_then_stays_stopped() {
        let mut m = entry_machine();
        let mut work = Work::new(10);
        work.observe(&m, 5, false, 1, 0, None).unwrap();
        m.stack[0].pc = 1;
        work.observe(&m, 10, false, 2, 0, None).unwrap();
        assert_eq!(work.checkpoints[0]["reason"], "extend");
        assert!(work.observe(&m, 20, false, 8, 4, None).is_err());
        assert_eq!(work.checkpoints[1]["reason"], "no_new_source_facts");
        assert!(work.observe(&m, 1, true, 1, 0, None).is_err());
        assert_eq!(work.checkpoints.len(), 2);
    }

    #[test]
    fn a_dirty_entry_waits_for_discovery_before_restarting_once() {
        let m = entry_machine();
        m.native_admission.borrow_mut().dirty = true;
        let mut work = Work::new(10);
        work.observe(&m, 4, false, 1, 0, None).unwrap();
        work.observe(&m, 5, false, 2, 0, None).unwrap();
        m.native_admission.borrow_mut().revision += 1;
        work.observe(&m, 6, false, 3, 0, None).unwrap();
        assert!(work.observe(&m, 7, false, 4, 0, None).is_err());
        assert_eq!(work.checkpoints[0]["reason"], "restart_with_learned_facts");
        assert_eq!(work.checkpoints[0]["early_discovery_restart"], true);

        m.native_admission.borrow_mut().begin();
        let mut stable = Work::new(10);
        stable.observe(&m, 5, false, 1, 0, None).unwrap();
        assert!(stable.checkpoints.is_empty());
        m.native_admission.borrow_mut().dirty = true;
        let mut dirty = Work::new(10);
        dirty.observe(&m, 5, false, 1, 0, None).unwrap();
        assert!(dirty.observe(&m, 10, false, 2, 0, None).is_err());
        assert_eq!(dirty.checkpoints[0]["early_discovery_restart"], false);
    }

    #[test]
    fn a_combined_visit_advances_discovery_without_charging_the_budget() {
        let m = entry_machine();
        m.native_admission.borrow_mut().dirty = true;
        let mut work = Work::new(32);
        work.record_combined_visit();
        work.observe(&m, 15, false, 1, 0, None).unwrap();
        work.record_combined_visit();
        assert!(work.observe(&m, 16, false, 2, 0, None).is_err());
        assert_eq!(work.checkpoints[0]["visits"], 16);
        assert_eq!(work.checkpoints[0]["early_discovery_restart"], true);
    }
}
