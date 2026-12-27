//! Deterministic counters for the outer analysis queue, including failed runs.
use std::{cell::RefCell, collections::BTreeMap, path::PathBuf, rc::Rc};
use serde_json::{Value, json};

/// Keep a compact history across admission passes, representation retries and
/// argument replays. Only the most recent pass retains full per-site tables.
#[derive(Clone, Debug, Default)]
pub(crate) struct Run {
    pub(crate) refusal: crate::analysis_refusal::Trace,
    saved: Option<Rc<RefCell<Saved>>>,
    native_visits: Option<Rc<RefCell<BTreeMap<u64, u64>>>>,
    restart_builds: Option<Rc<RefCell<BTreeMap<(u64, &'static str), (u64, u64)>>>>,
    names: Option<Rc<BTreeMap<u64, String>>>,
    pub(crate) methods: Option<Rc<RefCell<crate::method_reanalysis::Census>>>,
    pass: u32,
    phase: &'static str,
}

#[derive(Debug)]
struct Saved {
    path: PathBuf,
    method_profile_input: Option<String>,
    passes: Vec<Value>,
    details: Value,
}

impl Saved {
    fn write(&mut self) {
        if let Some(hash) = &self.method_profile_input { self.details["method_profile_input"] = json!(hash); }
        self.details["passes"] = Value::Array(std::mem::take(&mut self.passes));
        let mut temp = self.path.as_os_str().to_owned();
        temp.push(format!(".{}.tmp", std::process::id()));
        let temp = PathBuf::from(temp);
        let result = serde_json::to_vec_pretty(&self.details).map_err(std::io::Error::other)
            .and_then(|bytes| std::fs::write(&temp, bytes))
            .and_then(|()| std::fs::rename(&temp, &self.path));
        if let Value::Array(passes) = self.details["passes"].take() { self.passes = passes; }
        if let Err(error) = result {
            let _ = std::fs::remove_file(temp);
            eprintln!("analysis profile could not be written: {error}");
        }
    }
}

/// Link a refusal to the next admission decision, including work spent
/// relearning source facts. This is an observation, never a retry guard.
fn link_retries(passes: &mut [Value]) {
    let mut pending: Option<usize> = None;
    let mut visits = 0;
    for index in 0..passes.len() {
        let (earlier, later) = passes.split_at_mut(index);
        let row = &later[0];
        if row["phase"] != "admission" { continue; }
        visits += row["visits"].as_u64().unwrap_or(0);
        let refused = row["refusal_id"].is_u64();
        if !refused && row["outcome"] == "restart" { continue; }
        if let Some(previous) = pending.take() {
            let prior = &mut earlier[previous];
            let outcome = if !refused { row["outcome"].as_str().unwrap_or("unknown") }
                else if prior["refusal_id"] == row["refusal_id"] { "same_refusal" }
                else { "different_refusal" };
            prior["retry_result"] = json!({
                "outcome": outcome, "attempt": row["attempt"], "instruction_visits": visits,
            });
        }
        if refused { pending = Some(index); }
        visits = 0;
    }
}

impl Run {
    pub(crate) fn configured(world: &crate::world::World, verbose: bool) -> Self {
        let path = std::env::var_os("CHIBURU_NATIVE_ANALYSIS_PROFILE").map(PathBuf::from);
        let names = (path.is_some() || verbose).then(|| {
            let mut names = BTreeMap::new();
            for table in ["methods", "core_methods"] {
                if let Some(entries) = world.snapshot[table].as_object() {
                    for (name, id) in entries {
                        if let Some(id) = id.as_u64() { names.entry(id).or_insert_with(|| name.clone()); }
                    }
                }
            }
            Rc::new(names)
        });
        let saved = path.map(|path| {
            let method_profile_input = (std::env::var("CHIBURU_METHOD_REANALYSIS").as_deref() == Ok("1")).then(|| {
                use sha2::{Digest, Sha256};
                let mut hash = Sha256::new();
                serde_json::to_writer(&mut hash, &world.snapshot).expect("serializable program snapshot");
                format!("{:x}", hash.finalize())
            });
            Rc::new(RefCell::new(Saved { path, method_profile_input, passes: Vec::new(), details: json!({}) }))
        });
        Self { saved, names, ..Default::default() }
    }

    pub(crate) fn for_pass(&self, pass: u32, phase: &'static str) -> Self {
        let methods = (self.saving() && std::env::var("CHIBURU_METHOD_REANALYSIS").as_deref() == Ok("1"))
            .then(Default::default);
        Self {
            pass, phase, methods, refusal: Default::default(), native_visits: self.names.as_ref().map(|_| Default::default()),
            restart_builds: self.saving().then(Default::default), ..self.clone()
        }
    }

    pub(crate) fn saving(&self) -> bool { self.saved.is_some() }

    pub(crate) fn native_body(&self, rid: u64, visits: u64) {
        if let Some(counts) = &self.native_visits { *counts.borrow_mut().entry(rid).or_default() += visits; }
    }

    pub(crate) fn restart_build(&self, record: u64, outcome: &'static str, visits: u64) {
        if let Some(builds) = &self.restart_builds {
            let mut builds = builds.borrow_mut();
            let (count, total) = builds.entry((record, outcome)).or_default();
            *count += 1;
            *total += visits;
        }
    }

    pub(crate) fn finish_refusals(&self, history: &crate::analysis_refusal::History) {
        let Some(saved) = &self.saved else { return };
        if history.first().is_none() { return; }
        let mut saved = saved.borrow_mut();
        link_retries(&mut saved.passes);
        saved.details["refusals"] = json!(history);
        saved.write();
    }

    pub(crate) fn finish_admission(&self, pass: u32, outcome: &str, reason: Option<&str>,
        change: Option<&str>, refusal_id: Option<usize>, policy: Option<Value>) {
        let Some(saved) = &self.saved else { return };
        let mut saved = saved.borrow_mut();
        let attempt = saved.passes.len();
        if let Some(row) = saved.passes.last_mut() {
            if row["phase"] == "admission" && row["pass"] == pass && row.get("outcome").is_none() {
                row["attempt"] = attempt.into();
                if let Some(id) = refusal_id { row["refusal_id"] = id.into(); }
                if let Some(policy) = policy { row["policy"] = policy; }
                row["outcome"] = outcome.into();
                row["reason"] = json!(reason);
                if let Some(change) = change { row["retry_change"] = change.into(); }
                saved.write();
            }
        }
    }
}

#[derive(Default, serde::Serialize)]
pub(crate) struct JoinIdentityChecks {
    batches: usize,
    nodes: usize,
    paths: usize,
    candidates: usize,
    discarded: usize,
}

impl JoinIdentityChecks {
    pub(crate) fn record(&mut self, nodes: usize, paths: usize, candidates: usize, discarded: usize) {
        self.batches += 1;
        self.nodes += nodes;
        self.paths += paths;
        self.candidates += candidates;
        self.discarded += discarded;
    }
}

#[derive(Default, serde::Serialize)]
pub(crate) struct Scheduling {
    pub(crate) observed_columns: usize,
    pub(crate) retired_frozen_copies: usize,
    pub(crate) exit_groups: usize,
    pub(crate) exit_guards: usize,
    pub(crate) side_exits: usize,
    pub(crate) forwarded_returns: usize,
    pub(crate) exit_inputs: usize,
    pub(crate) exit_reuses: usize,
    pub(crate) exit_arrays: usize,
    pub(crate) common_exits: usize,
    pub(crate) peak_ready_per_group: usize,
    pub(crate) sibling_batches: usize,
    pub(crate) parked: usize,
    pub(crate) outer_inputs: usize,
    pub(crate) crossed_boundaries: usize,
    pub(crate) waves: usize,
    pub(crate) wave_inputs: usize,
    pub(crate) wave_outputs: usize,
    pub(crate) same_site: usize,
    pub(crate) distinct_activations: usize,
    pub(crate) parameterized: usize,
    pub(crate) parameters: usize,
    pub(crate) forwarded_frames: usize,
    pub(crate) shared_activations: usize,
    pub(crate) shared_call_sites: usize,
    // Failed comparisons, not unique inputs. An input can try several groups.
    pub(crate) different_test: usize,
    pub(crate) different_test_definition: usize,
    pub(crate) different_control: usize,
    pub(crate) different_registers: usize,
    pub(crate) different_state: usize,
    pub(crate) reductions: usize,
    pub(crate) inputs: usize,
    pub(crate) outputs: usize,
}

pub(crate) struct Profile {
    pub(crate) scheduling: Scheduling,
    pub(crate) span: Option<crate::symbolic::Span>,
    pub(crate) join_identity_checks: JoinIdentityChecks,
    pub(crate) census: Option<crate::branch_census::Census>,
    pub(crate) shapes: Option<Rc<RefCell<crate::observed_shapes::Method>>>,
    run: Run,
    log: Option<crate::analysis_log::Pass>,
    visits: BTreeMap<u64, u64>,
    interpreted_sites: BTreeMap<(u64, usize), u64>,
    source_pair_sweep: BTreeMap<(&'static str, &'static str), u64>,
    forks: BTreeMap<(u64, usize, &'static str), u64>,
    source_condition_sites: BTreeMap<(u64, usize), u64>,
    total: u64,
    depths: BTreeMap<usize, u64>,
    join_decisions: BTreeMap<&'static str, u64>,
    shared_continuations: BTreeMap<(u64, usize, &'static str), u64>,
    version_reasons: BTreeMap<(u64, usize, usize, &'static str), usize>,
    versions: BTreeMap<(u64, usize, usize), (usize, usize, usize)>,
    join_examples: Vec<(u64, usize, &'static str)>,
    join_probe_visits: u64,
    pub(crate) inlined_getters: u64,
    pub(crate) source_summary_hits: u64,
    pub(crate) pure_summaries: Option<serde_json::Value>,
    pub(crate) rack_rejections: BTreeMap<String, usize>,
}
impl Profile {
    pub(crate) fn configured(log: Option<crate::analysis_log::Pass>, run: Run) -> Option<Self> {
        if run.saved.is_none() && log.is_none() {
            return None;
        }
        Some(Self {
            census: crate::branch_census::Census::configured(),
            shapes: crate::observed_shapes::Method::configured(),
            span: run.saving().then(Default::default),
            run,
            log,
            visits: BTreeMap::new(),
            interpreted_sites: BTreeMap::new(),
            source_pair_sweep: BTreeMap::new(),
            forks: BTreeMap::new(),
            source_condition_sites: BTreeMap::new(),
            total: 0,
            depths: BTreeMap::new(),
            join_decisions: BTreeMap::new(),
            shared_continuations: BTreeMap::new(),
            versions: BTreeMap::new(),
            version_reasons: BTreeMap::new(),
            join_examples: Vec::new(),
            join_probe_visits: 0,
            scheduling: Default::default(),
            join_identity_checks: Default::default(),
            inlined_getters: 0,
            source_summary_hits: 0,
            pure_summaries: None,
            rack_rejections: BTreeMap::new(),
        })
    }
    pub(crate) fn visit(&mut self, rid: u64, depth: usize) {
        *self.depths.entry(depth).or_default() += 1;
        self.total += 1;
        *self.visits.entry(rid).or_default() += 1;
        if self.total % 4_194_304 == 0 {
            self.write();
        }
    }
    pub(crate) fn interpret(&mut self, site: (u64, usize), depth: usize) {
        if self.run.saving() { *self.interpreted_sites.entry(site).or_default() += 1; }
        self.visit(site.0, depth);
    }
    pub(crate) fn fork(&mut self, site: (u64, usize), kind: &'static str) {
        *self.forks.entry((site.0, site.1, kind)).or_default() += 1;
    }
    pub(crate) fn source_condition(&mut self, site: (u64, usize)) {
        if self.run.saving() {
            *self.source_condition_sites.entry(site).or_default() += 1;
        }
    }
    pub(crate) fn source_pair(&mut self, candidate: &'static str, outcome: &'static str) {
        *self.source_pair_sweep.entry((candidate, outcome)).or_default() += 1;
    }
    pub(crate) fn join(&mut self, site: (u64, usize), outcome: &'static str, visits: u64) {
        *self.join_decisions.entry(outcome).or_default() += 1;
        if matches!(outcome, "joined_effects" | "joined_values" | "conditional_array_replacement"
            | "joined_dispatch_effects" | "joined_dispatch_values"
            | "joined_return_state" | "joined_pending_decision" | "joined_parameterized_decision" | "joined_values_after_writes" | "joined_caller_state" | "joined_caller_values")
        {
            *self.shared_continuations.entry((site.0, site.1, outcome)).or_default() += 1;
        }
        self.join_probe_visits += visits;
        let row = (site.0, site.1, outcome);
        if self.join_examples.len() < 32 && !self.join_examples.contains(&row) {
            self.join_examples.push(row);
        }
    }
    pub(crate) fn trial_cut(&mut self, inputs: usize, resumed: usize) {
        *self.join_decisions.entry("trial_cut_released").or_default() += 1;
        *self.join_decisions.entry("trial_cut_incoming").or_default() += inputs as u64;
        *self.join_decisions.entry("trial_cut_resumed").or_default() += resumed as u64;
    }

    pub(crate) fn block_versions(&mut self, site: (u64, usize), target: usize, inputs: usize, outputs: usize) {
        let row = self.versions.entry((site.0, site.1, target)).or_default();
        row.0 += 1;
        row.1 += inputs;
        row.2 += outputs;
    }

    pub(crate) fn version_reason(&mut self, site: (u64, usize), target: usize, reason: &'static str) {
        *self.version_reasons.entry((site.0, site.1, target, reason)).or_default() += 1;
    }

    fn version_counts(&self) -> Vec<Value> {
        self.versions.iter().map(|((rid, index, target), (attempts, inputs, outputs))|
            json!({"irep":rid, "index":index, "target":target, "attempts":attempts,
                "incoming":inputs,"resumed":outputs})).collect()
    }

    pub(crate) fn progress(&mut self, m: &crate::machine::Machine, visits: u64, branches: usize, nodes: usize) {
        let Some(log) = &mut self.log else { return };
        if !log.progress_due() {
            return;
        }
        let frame = m.stack.last();
        let location = frame.map(|frame| serde_json::json!({
            "irep": frame.record.id, "index": frame.pc,
            "pc": frame.record.instructions.get(frame.pc).map(|ins| ins.pc),
        }));
        let registry = m.recursive_methods.borrow();
        let ruby_source = frame.and_then(|frame| {
            m.world.snapshot["source_record_paths"].get(frame.record.id.to_string())
        });
        log.progress(serde_json::json!({
            "instruction_visits": visits + registry.visits, "outer_instruction_visits": self.total,
            "graph_nodes": nodes, "expressions": m.expressions.borrow().nodes.len(),
            "branches": branches, "function": frame.and_then(|frame| frame.entry.as_deref()),
            "location": location, "ruby_source": ruby_source,
            "native_specializations": registry.functions.len(),
            "pure_summary_counts": {"hits": self.source_summary_hits},
            "cfg_joins": self.join_decisions,
            "reuse_counts": {"join_probe_visits": self.join_probe_visits, "inlined_getters": self.inlined_getters,
                "native_bodies": registry.reuse},
        }));
    }

    pub(crate) fn complete(&mut self, outcome: &Result<(), crate::builtins::Failure>, visits: u64, outer_visits: u64, forks: usize,
        nodes: usize, meter: Option<&RefCell<crate::convergence::Work>>) {
        let mut methods: Vec<_> = self.visits.iter().collect();
        methods.sort_by_key(|&(id, n)| (std::cmp::Reverse(*n), *id));
        let mut sites: Vec<_> = self.forks.iter().collect();
        sites.sort_by_key(|&(site, n)| (std::cmp::Reverse(*n), *site));
        let name = |id: &u64| self.run.names.as_ref().and_then(|names| names.get(id));
        let mut native: Vec<_> = self.run.native_visits.as_ref().map(|map|
            map.borrow().iter().map(|(rid, n)| (*rid, *n)).collect()).unwrap_or_default();
        native.sort_by_key(|(rid, n)| (std::cmp::Reverse(*n), *rid));
        let mut row = json!({
            "block_versions": self.version_counts(),
            "block_version_reasons": self.version_reasons.iter().map(|((rid, index, target, reason), count)|
                json!({"irep":rid, "index":index, "target":target, "reason":reason, "count":count})).collect::<Vec<_>>(),
            "hot_native_bodies": native.into_iter().take(8).map(|(id,n)| json!({"irep":id,"method":name(&id),"visits":n})).collect::<Vec<_>>(),
            "outer_visits_by_depth": self.depths,
            "pass": self.run.pass, "phase": self.run.phase,
            "visits": visits, "outer_visits": outer_visits, "profiled_outer_visits": self.total, "graph_nodes": nodes, "branch_forks": forks,
            "analysis_error": outcome.as_ref().err().map(|e| format!("{e:?}")),
            "work_checkpoints": meter.map(|m| m.borrow().checkpoints.clone()).unwrap_or_default(),
            "hot_methods": methods.into_iter().take(8).map(|(id,n)| json!({"irep": id,"method":name(id),"visits":n})).collect::<Vec<_>>(),
            "hot_fork_sites": sites.into_iter().take(8).map(|((id,index,kind),n)|
                json!({"irep":id,"method":name(id),"index":index,"kind":kind,"count":n})).collect::<Vec<_>>(),
            "join_decisions": self.join_decisions, "join_probe_visits": self.join_probe_visits,
            "join_identity_checks": self.join_identity_checks,
            "scheduler": self.scheduling,
            "work_span": self.span.as_mut().map(|s| s.report(visits, outer_visits)),
        });
        if let Some((methods, names)) = self.run.methods.as_ref().zip(self.run.names.as_ref()) {
            row["method_reanalysis"] = json!(methods.borrow().report(names));
        }
        if let Some(builds) = &self.run.restart_builds {
            row["restart_native_groups"] = json!(builds.borrow().iter().map(|((rid, outcome), (count, visits))|
                json!({"irep": rid, "method": name(rid), "outcome": outcome, "count": count, "visits": visits})
            ).collect::<Vec<_>>());
        }
        if let Some(census) = &self.census {
            let mut reports = census.reports(self.run.names.as_deref());
            if reports.len() == 1 {
                row["branch_census"] = reports.pop().unwrap();
            } else {
                row["branch_censuses"] = Value::Array(reports);
            }
        }
        if let Some(shapes) = &self.shapes { row["observed_shapes"] = shapes.borrow().report(); }
        if !self.source_pair_sweep.is_empty() {
            row["source_pair_sweep"] = json!(self.source_pair_sweep.iter().map(|((candidate, outcome), count)|
                json!({"candidate": candidate, "outcome": outcome, "count": count})).collect::<Vec<_>>());
        }
        if let Some(log) = &self.log { log.hotspots(row.clone()); }
        if let Some(saved) = &self.run.saved { saved.borrow_mut().passes.push(row); }
    }

    pub(crate) fn take_log(&mut self) -> Option<crate::analysis_log::Pass> {
        self.log.take()
    }

    fn write(&self) {
        let Some(saved) = &self.run.saved else { return };
        let mut methods: Vec<_> = self.visits.iter().collect();
        methods.sort_by_key(|&(rid, count)| (std::cmp::Reverse(*count), *rid));
        let mut forks: Vec<_> = self.forks.iter().collect();
        forks.sort_by_key(|&(site, count)| (std::cmp::Reverse(*count), *site));
        let report = serde_json::json!({
            "outer_instruction_visits": self.total,
            "join_decisions": self.join_decisions,
            "shared_continuations": self.shared_continuations.iter().map(|((irep, index, kind), count)| {
                serde_json::json!({"irep": irep, "index": index, "kind": kind, "count": count})
            }).collect::<Vec<_>>(),
            "join_probe_visits": self.join_probe_visits,
            "inlined_getters": self.inlined_getters,
            "source_summary_hits": self.source_summary_hits,
            "pure_summaries": self.pure_summaries,
            "native_rack_rejections": self.rack_rejections,
            "join_examples": self.join_examples.iter().map(|(irep, index, outcome)| serde_json::json!({
                "irep": irep, "index": index, "outcome": outcome
            })).collect::<Vec<_>>(),
            "methods": methods.into_iter().map(|(irep, visits)| serde_json::json!({
                "irep": irep, "visits": visits
            })).collect::<Vec<_>>(),
            "interpreted_sites": self.interpreted_sites.iter().map(|((irep, index), visits)|
                json!({"irep": irep, "index": index, "visits": visits})).collect::<Vec<_>>(),
            "fork_sites": forks.into_iter().map(|((irep, index, kind), count)| serde_json::json!({
                "irep": irep, "index": index, "kind": kind, "count": count
            })).collect::<Vec<_>>(),
            "source_condition_sites": self.source_condition_sites.iter().map(|((irep, index), count)|
                json!({"irep": irep, "index": index, "count": count})
            ).collect::<Vec<_>>(),
        });
        let mut saved = saved.borrow_mut();
        saved.details = report;
        saved.write();
    }
}
impl Drop for Profile {
    fn drop(&mut self) {
        self.write();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retry_cost_includes_discovery_and_stops_at_the_next_decision() {
        let mut rows = vec![
            json!({"phase":"admission","attempt":1,"outcome":"restart","refusal_id":1,"visits":11}),
            json!({"phase":"admission","attempt":2,"outcome":"restart","visits":5}),
            json!({"phase":"admission","attempt":3,"outcome":"failed","refusal_id":1,"visits":7}),
            json!({"phase":"admission","attempt":4,"outcome":"restart","refusal_id":2,"visits":13}),
            json!({"phase":"admission","attempt":5,"outcome":"fixed_point","visits":17}),
            json!({"phase":"heap_encoding_replay","visits":42}),
        ];
        link_retries(&mut rows);
        assert_eq!(rows[0]["retry_result"], json!({
            "attempt":3, "outcome":"same_refusal", "instruction_visits":12,
        }));
        assert!(rows[1].get("retry_result").is_none());
        assert_eq!(rows[2]["retry_result"]["outcome"], "different_refusal");
        assert_eq!(rows[3]["retry_result"], json!({
            "attempt":5, "outcome":"fixed_point", "instruction_visits":17,
        }));
        assert!(rows[4].get("retry_result").is_none());
    }
}
