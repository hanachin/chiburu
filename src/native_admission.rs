//! Admit a new boundary only with a closed proof for its source and callees.
//! Projections learned during a pass are committed only after a stable pass.
use crate::{
    builtins::Failure, flow::Record, machine::Completion,
    plan::{EachNode, Node, Plan}, projection_reads::Contracts,
    runtime_hashes::Action, value::Value,
};
use std::{cell::Cell, collections::{BTreeMap, BTreeSet}, rc::{Rc, Weak}};

/// A Ruby send instruction and the method it actually dispatched to.
pub(crate) type ProducerSite = (u64, usize, u64);

#[derive(Clone, Default, Debug)]
pub(crate) struct Pass {
    // Discovery can inline a wider set of short methods. A completed graph
    // must be checked with the normal native boundaries before publication.
    pub(crate) compact_request_methods: bool,
    pub(crate) used_discovery_inlining: bool,
    pub(crate) fields: Contracts,
    pub(crate) callback_input_hints: Option<Rc<Cell<usize>>>,
    pub(crate) producer_site_hints: Option<Rc<Cell<usize>>>,
    pub(crate) inlined_producer_sites: BTreeSet<ProducerSite>,
    observed_recursive_inputs: BTreeSet<ProducerSite>,
    pub(crate) continuation_sites: crate::projection_reads::callees::Sites,
    pub(crate) hash_merge_budget: Option<(usize, Rc<Cell<usize>>)>,
    pub(crate) hash_copy_domains: BTreeMap<crate::runtime_hashes::CopySite, crate::expr::Types>,
    // Sibling producers can share an allocation without a common
    // outlined loop. These are source sites and logical domains only.
    pub(crate) instance_contracts: Rc<Vec<Rc<crate::arrays::objects::Layout>>>,
    pub(crate) shared_saved_arrays: BTreeSet<u64>,
    pub(crate) shared_saved_hashes: BTreeMap<u64, crate::runtime_hashes::snapshot::Layout>,
    pub(crate) shared_saved_arrays_disabled: bool,
    pub(crate) mixed_reference_attempts: Option<Rc<Cell<usize>>>,
    pub(crate) extended_continuation_joins: Option<Rc<Cell<usize>>>,
    // The domains carried between passes use these same exception tag indices.
    pub(crate) binding_error_shapes: Vec<crate::native_arguments::Shape>,
    pub(crate) environment: std::collections::BTreeMap<u64, crate::request_environment::Keys>,
    environment_callers: BTreeMap<u64, BTreeSet<u64>>,
    pub(crate) declined_wide_environment: BTreeSet<u64>,
    pub(crate) input_sets_disabled: bool,
    pub(crate) skip_graph_partitions: bool,
    pub(crate) graph_replay: Option<crate::recursive_methods::input_sets::Table>,
    pub(crate) input_sets: crate::recursive_methods::input_sets::Table,
    pub(crate) partitions: crate::recursive_methods::partitions::Table,
    pub(crate) early_exception_arguments: crate::recursive_methods::ExceptionGroups,
    pub(crate) early_exception_sharing_used: bool,
    pub(crate) early_exception_sharing_disabled: bool,
    early_discovery_restart: bool,
    pub(crate) field_domains: std::collections::BTreeMap<u64, std::collections::BTreeMap<
        crate::projection_reads::Path, Option<crate::request_environment::Domain>,
    >>,
    selected: BTreeSet<u64>,
    pub(crate) dirty: bool,
    pub(crate) value_producers_used: bool,
    pub(crate) environment_projections_used: bool,
    pub(crate) recursive_byte_sharing_used: bool,
    pub(crate) recursive_byte_sharing_disabled: bool,
    recursive_saved_exclusions: BTreeMap<u64, im_rc::HashSet<Value>>,
    recursive_saved_sharing_disabled: bool,
    pub(crate) preflights: u64,
    pub(crate) environment_batches: usize,
    pub(crate) environment_observations: usize,
    admitted: BTreeSet<u64>,
    pub(crate) local_admissions: u64,
    pub(crate) projection_retries: u64,
    pub(crate) revision: u64,
}

impl Pass {
    /// Forward requested source field paths and candidate write domains.
    /// prepare_fields reads the actual receiver, unions its initial domain,
    /// and write_cell rechecks every store. No values or proofs are imported.
    pub(crate) fn include_projection_hints(&mut self, candidate: &Self) {
        // The path sets only grow within a pass.
        let mut changed = self.fields != candidate.fields;
        self.fields.clone_from(&candidate.fields);
        // Error masks refer to indices in the originating pass's shape table.
        if self.binding_error_shapes == candidate.binding_error_shapes {
            for (&record, paths) in &candidate.field_domains {
                for (path, observed) in paths {
                    let Some(observed) = *observed else { continue };
                    let prior = self.field_domains.entry(record).or_default().entry(path.clone()).or_default();
                    let joined = prior.map_or(observed, |prior| prior.union(observed));
                    changed |= *prior != Some(joined);
                    *prior = Some(joined);
                }
            }
        }
        if changed {
            self.revision += 1;
            self.dirty = true;
        }
    }

    pub(crate) fn same_inputs(&self, other: &Self) -> bool {
        self.compact_request_methods == other.compact_request_methods
            && self.hash_copy_domains == other.hash_copy_domains
            && self.instance_contracts == other.instance_contracts
            && self.shared_saved_arrays == other.shared_saved_arrays
            && self.shared_saved_hashes == other.shared_saved_hashes
            && self.shared_saved_arrays_disabled == other.shared_saved_arrays_disabled
            && self.inlined_producer_sites == other.inlined_producer_sites
            && self.fields == other.fields
            && self.binding_error_shapes == other.binding_error_shapes
            && self.environment == other.environment
            && self.environment_callers == other.environment_callers
            && self.declined_wide_environment == other.declined_wide_environment
            && self.input_sets_disabled == other.input_sets_disabled
            && self.input_sets == other.input_sets
            && self.partitions == other.partitions
            && self.early_exception_arguments == other.early_exception_arguments
            && self.early_exception_sharing_disabled == other.early_exception_sharing_disabled
            && self.recursive_byte_sharing_disabled == other.recursive_byte_sharing_disabled
            && self.recursive_saved_sharing_disabled == other.recursive_saved_sharing_disabled
            && self.recursive_saved_exclusions == other.recursive_saved_exclusions
            && self.field_domains == other.field_domains
            && self.selected == other.selected
            && self.admitted == other.admitted
    }

    // Retain only admission answers read by this specialization. The
    // renamed copy is used for comparison, never to seed a new pass.
    pub(crate) fn relink_reads(&mut self, records: &BTreeSet<u64>, environments: &BTreeSet<u64>, links: &crate::load_hints::links::Links)
        -> Result<(), &'static str>
    {
        // Collector producers are identified by instruction position.
        // Re-derive their obligations after edits and lazy loads.
        if !self.instance_contracts.is_empty() { return Err("instance producer contracts need reanalysis"); }
        use crate::load_hints::links::rekey;
        let ids = records.iter().map(|&id| Ok((id, links.current(id)?))).collect::<Result<BTreeMap<_, _>, &'static str>>()?;
        self.fields.rekey(&ids);
        let env_ids = environments.iter().map(|&id| Ok((id, links.current(id)?)))
            .collect::<Result<BTreeMap<_, _>, &'static str>>()?;
        rekey(&mut self.environment, &env_ids);
        // Forwarding is replayed from edges actually traversed.
        self.environment_callers.clear();
        rekey(&mut self.recursive_saved_exclusions, &ids);
        rekey(&mut self.input_sets, &ids);
        rekey(&mut self.partitions, &ids);
        rekey(&mut self.early_exception_arguments, &ids);
        rekey(&mut self.field_domains, &ids);
        for set in [&mut self.selected, &mut self.admitted, &mut self.declined_wide_environment] {
            *set = set.iter().filter_map(|id| ids.get(id).copied()).collect();
        }
        self.inlined_producer_sites = self.inlined_producer_sites.iter().map(|&(owner, pc, target)| {
            Ok((links.current(owner)?, pc, links.current(target)?))
        }).collect::<Result<_, &'static str>>()?;
        self.hash_copy_domains = self.hash_copy_domains.iter().map(|(&site, &types)| {
            Ok((site.relink(links)?, types))
        }).collect::<Result<_, &'static str>>()?;
        Ok(())
    }

    pub(crate) fn satisfies_capture_reads(
        &self, recorded: &Self, records: &BTreeSet<u64>, inputs: &crate::load_hints::inputs::Inputs,
    ) -> bool {
        if self.instance_contracts != recorded.instance_contracts { return false; }
        // Relinking can renumber an unrelated shared Array. The raw
        // object rows (and the sharing choice) must match for every read.
        if !crate::symbolic::join::compatible(self, recorded, Some(inputs)) { return false; }
        // Only edges used by this transfer matter. Check that installing
        // them cannot widen a caller, including a caller outside the group.
        if !inputs.forwarding.is_empty() {
            let mut probe = self.clone();
            for &(owner, callee) in &inputs.forwarding { probe.connect_environment(owner, callee); }
            if probe.revision != self.revision || probe.environment != self.environment { return false; }
        }
        // A tag is an index into this pass's exception shape table.
        // Match every indexed shape that entered the body or a cell
        // read/write. An opaque forwarding slot pins the whole table.
        let mut tags = inputs.binding_tags;
        while tags != 0 {
            let index = tags.trailing_zeros() as usize;
            if self.binding_error_shapes.get(index) != recorded.binding_error_shapes.get(index) {
                return false;
            }
            tags &= tags - 1;
        }
        // The activation already carries its bound inputs. Only a lookup
        // during this solve depends on the environment discovery table.
        // A header policy only matters at a call that could have widened
        // a header. The group's own signature is checked at its boundary.
        inputs.header_plans.iter().all(|(rid, key, runtime)| {
            crate::recursive_methods::input_sets::runtime_header(&self.input_sets, *rid, key) == *runtime
        }) && self.satisfies_record_reads(recorded, records, &inputs.environments, true)
    }

    pub(crate) fn satisfies_reads(&self, recorded: &Self, records: &BTreeSet<u64>) -> bool {
        self.binding_error_shapes == recorded.binding_error_shapes
            && self.satisfies_summary_reads(recorded, records)
    }

    // A summary contains no arena-local error cells. An existing domain
    // names tags by bit position, so appended tags cannot affect its reads.
    pub(crate) fn satisfies_summary_reads(&self, recorded: &Self, records: &BTreeSet<u64>) -> bool {
        self.satisfies_transfer(recorded, records, None)
    }

    pub(crate) fn satisfies_transfer(&self, recorded: &Self, records: &BTreeSet<u64>,
        journal: Option<&crate::load_hints::inputs::Inputs>) -> bool {
        // Previously installed forwarding edges make the same calls no-ops.
        // A new edge elsewhere does not change a recorded method's input.
        crate::symbolic::join::compatible(self, recorded, journal)
            && self.binding_error_shapes.starts_with(&recorded.binding_error_shapes)
            && recorded.environment_callers.iter().all(|(callee, callers)| {
                self.environment_callers.get(callee).is_some_and(|actual| callers.is_subset(actual))
            })
            && self.satisfies_record_reads(recorded, records, records, false)
    }

    fn satisfies_record_reads(&self, recorded: &Self, records: &BTreeSet<u64>, environments: &BTreeSet<u64>, headers_checked: bool) -> bool {
        self.recursive_byte_sharing_disabled == recorded.recursive_byte_sharing_disabled
            && self.recursive_saved_sharing_disabled == recorded.recursive_saved_sharing_disabled
            && environments.iter().all(|id| self.environment.get(id) == recorded.environment.get(id))
            && records.iter().all(|&id| {
                self.inlines_producer_in(id) == recorded.inlines_producer_in(id)
                    && self.fields.same_record(&recorded.fields, id)
                    && self.recursive_saved_exclusions.get(&id) == recorded.recursive_saved_exclusions.get(&id)
                    && self.declined_wide_environment.contains(&id) == recorded.declined_wide_environment.contains(&id)
                    && (self.input_sets.get(&id) == recorded.input_sets.get(&id)
                        || headers_checked && crate::recursive_methods::input_sets::same_graphs(&self.input_sets, &recorded.input_sets, id))
                    && self.partitions.get(&id) == recorded.partitions.get(&id)
                    && self.early_exception_arguments.get(&id) == recorded.early_exception_arguments.get(&id)
                    && self.field_domains.get(&id) == recorded.field_domains.get(&id)
                    && self.selected.contains(&id) == recorded.selected.contains(&id)
                    && self.admitted.contains(&id) == recorded.admitted.contains(&id)
            })
    }

    pub(crate) fn observe_recursive_input(&mut self, site: ProducerSite) {
        if self.producer_site_hints.is_some() && self.dirty {
            self.observed_recursive_inputs.insert(site);
        }
    }

    /// Only change call policy between passes. All code from the sampled
    /// entry is discarded, and every inlined body goes through ordinary proof.
    pub(crate) fn inline_observed_producers(&mut self) {
        let previous = self.inlined_producer_sites.len();
        self.inlined_producer_sites.append(&mut self.observed_recursive_inputs);
        let added = self.inlined_producer_sites.len() - previous;
        if added > 0 {
            self.revision += 1;
            if let Some(count) = &self.producer_site_hints { count.update(|n| n + added); }
        }
    }

    pub(crate) fn inlines_producer_in(&self, record: u64) -> bool {
        self.inlined_producer_sites.range((record, 0, 0)..=(record, usize::MAX, u64::MAX)).next().is_some()
    }

    pub(crate) fn begin(&mut self) {
        self.graph_replay = None;
        self.observed_recursive_inputs.clear();
        self.continuation_sites.begin_pass();
        self.dirty = false;
        self.value_producers_used = false;
        self.environment_projections_used = false;
        self.recursive_byte_sharing_used = false;
        self.early_exception_sharing_used = false;
    }

    pub(crate) fn retry_without_grouping(&mut self, error: &Failure) -> Option<&'static str> {
        if self.retry_without_input_sets(error) {
            Some("disable_input_sets")
        } else if self.retry_without_early_exception_sharing(error) {
            Some("disable_early_exception_sharing")
        } else {
            None
        }
    }

    fn retry_without_input_sets(&mut self, error: &Failure) -> bool {
        if self.input_sets.is_empty() || !matches!(error, Failure::Refusal(_) | Failure::Budget(_)) {
            return false;
        }
        self.input_sets.clear();
        self.input_sets_disabled = true;
        self.revision += 1;
        true
    }

    fn retry_without_early_exception_sharing(&mut self, error: &Failure) -> bool {
        if !self.early_exception_sharing_used || self.early_exception_sharing_disabled
            || !matches!(error, Failure::Refusal(_) | Failure::Budget(_))
        {
            return false;
        }
        self.partitions.clear();
        self.early_exception_arguments.clear();
        self.early_exception_sharing_disabled = true;
        self.revision += 1;
        true
    }

    pub(crate) fn disable_shared_saved_arrays(&mut self) -> bool {
        if self.shared_saved_arrays.is_empty() {
            return false;
        }
        *self = Self {
            shared_saved_arrays_disabled: true,
            // Field paths name logical observations. Every actual is rebound
            // and every write checked again, including on the first trip.
            // The domains keep their exception-tag table, never old cells.
            fields: self.fields.clone(),
            field_domains: self.field_domains.clone(),
            binding_error_shapes: self.binding_error_shapes.clone(),
            // Source-site bounds are rechecked at every store. Keep them
            // across unrelated changes of initial Array representation.
            hash_copy_domains: self.hash_copy_domains.clone(),
            callback_input_hints: self.callback_input_hints.clone(),
            producer_site_hints: self.producer_site_hints.clone(),
            hash_merge_budget: self.hash_merge_budget.clone(),
            mixed_reference_attempts: self.mixed_reference_attempts.clone(),
            extended_continuation_joins: self.extended_continuation_joins.clone(),
            early_discovery_restart: self.early_discovery_restart,
            ..Self::default()
        };
        true
    }

    pub(crate) fn widen_hash_copy(&mut self, site: crate::runtime_hashes::CopySite, incoming: crate::expr::Types) -> bool {
        let values = self.hash_copy_domains.entry(site).or_insert(crate::expr::Types(0));
        if incoming.subset(*values) {
            return false;
        }
        *values = values.union(incoming);
        // A request is returned to the producer's owner. Its successful
        // replay closes the proof without dirtying the entire application.
        self.revision += 1;
        true
    }

    pub(crate) fn retry_without_recursive_byte_sharing(&mut self, error: &Failure) -> bool {
        if self.recursive_byte_sharing_disabled || !self.recursive_byte_sharing_used
            || !matches!(error, Failure::Refusal(_) | Failure::Budget(_))
        {
            return false;
        }
        self.recursive_byte_sharing_disabled = true;
        self.revision += 1;
        true
    }

    pub(crate) fn recursive_saved_exclusions(&self, record: u64) -> Option<&im_rc::HashSet<Value>> {
        self.recursive_saved_exclusions.get(&record)
    }

    pub(crate) fn share_recursive_saved_exclusions(
        &mut self, record: u64, previous: &im_rc::HashSet<Value>, current: &mut im_rc::HashSet<Value>,
    ) {
        if self.recursive_saved_sharing_disabled {
            return;
        }
        // Only snapshot identities are meaningful in the next analysis pass.
        if !previous.iter().chain(current.iter()).all(|value|
            matches!(value, Value::Saved(_) | Value::Class(_)))
        {
            return;
        }
        current.extend(previous.iter().cloned());
        let recorded = self.recursive_saved_exclusions.entry(record).or_default();
        if *recorded != *current {
            *recorded = current.clone();
            self.revision += 1;
            self.dirty = true;
        }
    }

    pub(crate) fn retry_without_recursive_saved_sharing(&mut self, error: &Failure) -> bool {
        if self.recursive_saved_exclusions.is_empty()
            || !matches!(error, Failure::Refusal(_) | Failure::Budget(_))
        {
            return false;
        }
        self.recursive_saved_exclusions.clear();
        self.recursive_saved_sharing_disabled = true;
        self.revision += 1;
        true
    }

    pub(crate) fn decline_wide_environment(&mut self, record: u64) {
        if self.declined_wide_environment.insert(record) {
            self.revision += 1;
            self.dirty = true;
        }
    }

    /// A nested native call forwards the same request environment. Remember
    /// the edge even if a later projection demand rolls back this call.
    pub(crate) fn forward_environment(&mut self, owner: u64, callee: u64) {
        crate::load_hints::inputs::forward_environment(owner, callee);
        self.connect_environment(owner, callee);
    }

    fn connect_environment(&mut self, owner: u64, callee: u64) {
        if owner != callee && self.environment_callers.entry(callee).or_default().insert(owner) {
            if let Some(keys) = self.environment.get(&callee).cloned() {
                self.expand_environment(owner, &keys);
            }
        }
    }

    /// Requirements grow monotonically. Propagate the whole changed contract
    /// before retrying any caller, including when callers form a cycle.
    pub(crate) fn expand_environment(&mut self, record: u64, keys: &crate::request_environment::Keys) {
        let mut pending = vec![record];
        let mut visited = BTreeSet::new();
        let mut changed = false;
        while let Some(owner) = pending.pop() {
            if !visited.insert(owner) { continue; }
            let current = self.environment.entry(owner).or_default();
            for (key, &(write, domain)) in keys {
                let before = current.get(key).copied();
                let (prior_write, prior_domain) = before.unwrap_or_default();
                let joined = match (prior_domain, domain) {
                    (Some(a), Some(b)) => Some(a.union(b)),
                    (a, b) => a.or(b),
                };
                let after = (prior_write || write, joined);
                if before != Some(after) {
                    current.insert(key.clone(), after);
                    changed = true;
                }
            }
            pending.extend(self.environment_callers.get(&owner).into_iter().flatten().copied());
        }
        if changed {
            self.revision += 1;
            self.dirty = true;
        }
    }

    pub(crate) fn learn(&mut self, demand: &crate::projection_reads::Demand) -> Result<(), Failure> {
        self.learn_binding(demand)?;
        self.dirty = true;
        Ok(())
    }

    // The failed private call has already rolled back its body. Only the
    // retried call needs this extra input. Shared cells and environment
    // contracts use learn() above because earlier users may depend on them.
    pub(crate) fn learn_binding(&mut self, demand: &crate::projection_reads::Demand) -> Result<(), Failure> {
        self.fields.learn(demand)?;
        self.projection_retries += 1;
        self.revision += 1;
        Ok(())
    }

    pub(crate) fn observe_writes(&mut self, record: u64, writes: &BTreeSet<crate::projection_reads::Path>) {
        if self.fields.observe_writes(record, writes) {
            self.revision += 1;
        }
    }

    pub(crate) fn selected(&self, record: u64) -> bool {
        self.selected.contains(&record)
    }

    // A completed inline call is already valid. A later call can choose a
    // private binding boundary with a different projection, checked against
    // that receiver and keyed by its graph. Neither choice changes earlier
    // callers. Keep the revision for dependency checks and discovery.
    pub(crate) fn select_binding(&mut self, record: u64, capture: &crate::projection_reads::Capture) {
        let changed = self.fields.observe_binding(record, capture);
        if self.selected.insert(record) || changed {
            self.revision += 1;
        }
    }

    pub(crate) fn budget(&self, error: &Failure) -> bool {
        self.dirty && matches!(error, Failure::Budget(_))
    }

    pub(crate) fn can_restart_discovery_early(&self) -> bool {
        self.dirty && !self.early_discovery_restart
    }

    /// A fallback pass already using compact boundaries can replay once after
    /// learning new inputs. This is only called on a discarded entry edge.
    pub(crate) fn defer_entry_branch(&mut self, after_fallback: bool) -> bool {
        let restart = after_fallback && self.compact_request_methods && self.can_restart_discovery_early();
        self.compact_request_methods = true;
        if restart { self.mark_early_discovery_restart(); }
        restart
    }

    pub(crate) fn mark_early_discovery_restart(&mut self) {
        self.early_discovery_restart = true;
    }

    pub(crate) fn report(&self, passes: u32) -> serde_json::Value {
        serde_json::json!({"passes": passes, "preflights": self.preflights,
            "local_admissions": self.local_admissions, "projection_retries": self.projection_retries,
            "environment_batches": self.environment_batches,
            "environment_observations": self.environment_observations,
            "shared_saved_arrays": self.shared_saved_arrays,
            "shared_saved_arrays_disabled": self.shared_saved_arrays_disabled,
            "declined_wide_environment": self.declined_wide_environment,
            "recursive_byte_sharing_used": self.recursive_byte_sharing_used,
            "recursive_byte_sharing_disabled": self.recursive_byte_sharing_disabled,
            "early_exception_sharing_used": self.early_exception_sharing_used,
            "early_exception_sharing_disabled": self.early_exception_sharing_disabled,
            "early_discovery_restart": self.early_discovery_restart,
            "recursive_saved_exclusions": self.recursive_saved_exclusions.iter()
                .map(|(&record, values)| (record, values.len())).collect::<BTreeMap<_, _>>(),
            "recursive_saved_sharing_disabled": self.recursive_saved_sharing_disabled,
            "inlined_producer_sites": self.inlined_producer_sites,
            "graph_partitions": crate::recursive_methods::input_sets::report(&self.input_sets),
            "fields": self.fields.report()})
    }

    pub(crate) fn admit(&mut self, record: u64) {
        if self.admitted.insert(record) {
            self.revision += 1;
            self.local_admissions += 1;
        }
    }
}

#[derive(Clone, Debug)]
pub(crate) struct Proof {
    record: Rc<Record>,
    body: Weak<Plan>,
    calls: Vec<usize>,
    exits: bool,
}

pub(crate) fn calls(plan: &Plan) -> Vec<usize> {
    let mut calls = BTreeSet::new();
    let mut action = |action: &Action| {
        if let Action::NativeCall { function, .. } = action {
            calls.insert(*function);
        }
    };
    for node in &plan.nodes {
        match node {
            Node::IteratorHash { action: operation, .. } => action(operation),
            Node::ArrayEach { iteration, .. } => iteration.walk_nodes(&mut |node| {
                if let EachNode::Hash { action: operation, .. } = node {
                    action(operation);
                }
            }),
            _ => {}
        }
    }
    calls.into_iter().collect()
}

impl Proof {
    pub(crate) fn new(plan: &Rc<Plan>, record: Rc<Record>) -> Self {
        let mut exits = false;
        let valid = plan.nodes.iter().all(|node| match node {
            Node::Exit(exit) => {
                exits = true;
                match &exit.completion {
                    Completion::Return(_) | Completion::Raise(_) => true,
                    Completion::Control(value) => crate::native_transfers::known_throw(value),
                }
            }
            _ => true,
        });
        Self { record, body: Rc::downgrade(plan), calls: calls(plan), exits: exits && valid }
    }
}

pub(crate) fn proven(
    first: usize, records: &im_rc::HashMap<u64, Rc<Record>>, functions: &[crate::recursive_methods::Function],
    needs_exit: bool,
) -> bool {
    check_calls(vec![first], records, functions, needs_exit.then_some(first), &BTreeSet::new())
}

// During a nested solve an earlier sibling can be awaiting its first
// iteration. Check all installed bodies up to that frontier. This is
// sufficient only to stage the group in the enclosing worklist. Calling
// it, retaining it across a load and emitting it still require proven().
pub(crate) fn stage_group(
    roots: std::ops::Range<usize>, records: &im_rc::HashMap<u64, Rc<Record>>,
    functions: &[crate::recursive_methods::Function], waiting: &BTreeSet<usize>,
) -> bool {
    if waiting.iter().any(|&id| id >= roots.start) { return false; }
    check_calls(roots.collect(), records, functions, None, waiting)
}

fn check_calls(
    mut pending: Vec<usize>, records: &im_rc::HashMap<u64, Rc<Record>>,
    functions: &[crate::recursive_methods::Function], needs_exit: Option<usize>, waiting: &BTreeSet<usize>,
) -> bool {
    let mut seen = BTreeSet::new();
    while let Some(id) = pending.pop() {
        if !seen.insert(id) {
            continue;
        }
        let Some(function) = functions.get(id) else { return false };
        if function.id != id { return false; }
        if waiting.contains(&id) {
            if function.body.is_some() || function.proof.is_some() || !records.contains_key(&function.rid) {
                return false;
            }
            continue;
        }
        let Some(proof) = &function.proof else { return false };
        if !function.body.as_ref().is_some_and(|body| proof.body.as_ptr() == Rc::as_ptr(body))
            || (needs_exit == Some(id) && !proof.exits)
            || !records.get(&function.rid).is_some_and(|record| Rc::ptr_eq(record, &proof.record))
        {
            return false;
        }
        pending.extend(&proof.calls);
    }
    true
}

/// The final plan and its bodies share one immutable source world.
pub(crate) fn verify(plan: &Plan, records: &im_rc::HashMap<u64, Rc<Record>>) -> Result<(), Failure> {
    if calls(plan).into_iter().all(|id| proven(id, records, &plan.native_functions, false)) {
        Ok(())
    } else {
        Err("native call tree has an unpublished or changed source dependency".into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ids::NodeId, plan::Exit, value::Value};

    #[test]
    fn a_summary_can_keep_old_tag_positions_but_not_renumber_them() {
        use crate::native_arguments::Shape;
        let mut recorded = Pass::default();
        recorded.binding_error_shapes.push(Shape::CallerCause);
        let mut current = recorded.clone();
        current.binding_error_shapes.push(Shape::Alternatives(Vec::new()));
        let records = BTreeSet::from([7]);
        assert!(current.satisfies_summary_reads(&recorded, &records));
        assert!(!current.satisfies_reads(&recorded, &records));
        current.binding_error_shapes.swap(0, 1);
        assert!(!current.satisfies_summary_reads(&recorded, &records));
        assert!(!Pass::default().satisfies_summary_reads(&recorded, &records));
    }

    #[test]
    fn a_relinked_body_must_preserve_the_exception_tags_it_consulted() {
        use crate::native_arguments::Shape;
        let mut recorded = Pass::default();
        recorded.binding_error_shapes = vec![Shape::CallerCause, Shape::Alternatives(Vec::new())];
        let mut current = recorded.clone();
        current.binding_error_shapes.swap(0, 1);
        let mut reads = crate::load_hints::inputs::Inputs::default();
        let records = BTreeSet::from([7]);
        assert!(current.satisfies_capture_reads(&recorded, &records, &reads));
        reads.binding_tags = 1;
        assert!(!current.satisfies_capture_reads(&recorded, &records, &reads));
        assert!(recorded.satisfies_capture_reads(&recorded, &records, &reads));
        let mut earlier = recorded.clone();
        earlier.binding_error_shapes.pop();
        assert!(recorded.satisfies_capture_reads(&earlier, &records, &reads));
        reads.binding_tags = u64::MAX;
        assert!(!recorded.satisfies_capture_reads(&earlier, &records, &reads));
    }

    #[test]
    fn only_promoted_producer_sites_change_the_next_pass() {
        let mut pass = Pass::default();
        let site = (11, 3, 42);
        pass.dirty = true;
        pass.observe_recursive_input(site);
        assert!(pass.observed_recursive_inputs.is_empty());

        let count = Rc::new(Cell::new(0));
        pass.producer_site_hints = Some(count.clone());
        pass.begin();
        pass.observe_recursive_input(site);
        assert!(pass.observed_recursive_inputs.is_empty());
        pass.dirty = true;
        pass.observe_recursive_input((12, 1, 6));
        pass.begin();
        pass.dirty = true;
        let original = pass.clone();
        pass.observe_recursive_input(site);
        assert!(!pass.inlines_producer_in(11));
        pass.inline_observed_producers();
        assert_eq!(pass.inlined_producer_sites, BTreeSet::from([site]));
        assert!(pass.inlines_producer_in(11));
        assert!(!pass.inlines_producer_in(12));
        assert!(!pass.satisfies_reads(&original, &BTreeSet::from([11])));
        assert!(pass.satisfies_reads(&original, &BTreeSet::from([12])));
        pass.observe_recursive_input(site);
        pass.inline_observed_producers();
        assert_eq!(count.get(), 1);
    }

    #[test]
    fn two_recursive_callers_share_a_proof_under_both_saved_exclusions() {
        let before = Pass::default();
        let mut admission = before.clone();
        let previous = [Value::Saved(1)].into_iter().collect();
        let mut current = [Value::Saved(2)].into_iter().collect();
        admission.share_recursive_saved_exclusions(17, &previous, &mut current);
        assert_eq!(current, [Value::Saved(1), Value::Saved(2)].into_iter().collect());
        assert_eq!(admission.recursive_saved_exclusions(17), Some(&current));
        assert!(admission.dirty);
        assert!(!admission.satisfies_reads(&before, &BTreeSet::from([17])));
        assert!(admission.satisfies_reads(&before, &BTreeSet::from([18])));

        assert!(admission.retry_without_recursive_saved_sharing(&"saved read".into()));
        let mut original = [Value::Saved(2)].into_iter().collect();
        admission.share_recursive_saved_exclusions(17, &previous, &mut original);
        assert_eq!(original, [Value::Saved(2)].into_iter().collect());
        assert!(admission.recursive_saved_exclusions(17).is_none());
        assert!(!admission.recursive_byte_sharing_disabled);
    }

    #[test]
    fn an_unread_method_can_gain_facts_without_invalidating_a_native_body() {
        let original = Pass::default();
        let mut current = original.clone();
        let observed = BTreeSet::from([12]);
        let fields = BTreeMap::from([(Rc::<str>::from("HTTP_HOST"), (false, None))]);
        current.expand_environment(20, &fields);
        assert!(current.satisfies_reads(&original, &observed));
        current.expand_environment(12, &fields);
        assert!(!current.satisfies_reads(&original, &observed));
    }

    #[test]
    fn bound_inputs_do_not_read_the_discovery_table_again() {
        let before = Pass::default();
        let mut current = before.clone();
        current.expand_environment(12, &BTreeMap::from([(Rc::<str>::from("HTTP_HOST"), (false, None))]));
        let records = BTreeSet::from([12]);
        let mut reads = crate::load_hints::inputs::Inputs::default();
        assert!(current.satisfies_capture_reads(&before, &records, &reads));
        reads.environments.insert(12);
        assert!(!current.satisfies_capture_reads(&before, &records, &reads));
        assert!(!current.satisfies_reads(&before, &records));
    }

    #[test]
    fn forwarding_can_be_reinstalled_only_when_no_caller_needs_new_keys() {
        let mut before = Pass::default();
        let keys = BTreeMap::from([(Rc::<str>::from("HTTP_HOST"), (false, None))]);
        before.expand_environment(20, &keys);
        before.forward_environment(12, 20);
        let mut current = before.clone();
        current.environment_callers.clear();
        let mut reads = crate::load_hints::inputs::Inputs::default();
        reads.forwarding.insert((12, 20));
        let records = BTreeSet::from([20]);
        assert!(current.satisfies_capture_reads(&before, &records, &reads));
        assert!(current.environment_callers.is_empty());
        current.environment.remove(&12);
        assert!(!current.satisfies_capture_reads(&before, &records, &reads));
        assert!(!current.environment.contains_key(&12));
    }

    #[test]
    fn environment_contracts_propagate_through_previous_callers_and_cycles() {
        use crate::{expr::Encoding, request_environment::Domain};
        let mut pass = Pass::default();
        pass.forward_environment(12, 20);
        pass.forward_environment(10, 12);
        pass.forward_environment(20, 10);
        let key: Rc<str> = "item".into();
        pass.expand_environment(20, &BTreeMap::from([(key.clone(), (false, None))]));
        let domain = Some(Domain::from(Encoding::Utf8));
        pass.expand_environment(12, &BTreeMap::from([(key.clone(), (true, domain))]));
        pass.forward_environment(99, 12);
        for record in [10, 12, 20, 99] {
            assert_eq!(pass.environment[&record][&key], (true, domain));
        }
        let revision = pass.revision;
        pass.begin();
        pass.expand_environment(20, &BTreeMap::from([(key, (false, None))]));
        assert_eq!(pass.revision, revision);
        assert!(!pass.dirty);
    }

    #[test]
    fn calls_inside_runtime_loops_are_part_of_the_boundary_proof() {
        let plan = Plan {
            nodes: vec![
                Node::ArrayEach {
                    iteration: Rc::new(crate::plan::ArrayEach {
                        array: Value::Nil, hash_input: false, shared_array_input: false, reverse: false,
                        in_place: None,
                        indexed: false, input_start: None, hash: None, collect: false,
                        shared_output: false, parameter: crate::ids::ExprId(0), root: NodeId(0),
                        nodes: vec![EachNode::Hash {
                            action: (Action::NativeCall {
                                event: 0, function: 3, receiver: None, writes_receiver: false,
                                args: vec![], trace: Value::Nil, allocations: vec![],
                            }).into(), next: NodeId(1),
                        }],
                    }),
                    next: NodeId(1), failures: vec![],
                },
                Node::Exit(Rc::new(Exit {
                    completion: Completion::Return(Value::Nil), state: Default::default(), effects: vec![],
                })),
            ],
            ..Plan::default()
        };
        assert_eq!(calls(&plan), [3]);
        assert!(verify(&plan, &Default::default()).is_err());
    }

    #[test]
    fn a_budget_restarts_only_after_learning() {
        let mut pass = Pass::default();
        let budget = Failure::Budget("limit".into());
        assert!(!pass.budget(&budget));
        pass.expand_environment(7, &std::collections::BTreeMap::from([("k".into(), (false, None))]));
        assert!(pass.budget(&budget));
        pass.begin();
        assert!(!pass.budget(&budget));
        pass.admit(7);
        assert!(!pass.budget(&budget));
        pass.begin();
        pass.admit(7);
        assert!(!pass.budget(&budget));
    }
}

#[cfg(test)]
mod discovery_restart_tests {
    use super::Pass;

    #[test]
    fn only_a_dirty_compact_fallback_can_shorten_discovery_once() {
        let mut pass = Pass::default();
        pass.dirty = true;
        assert!(!pass.defer_entry_branch(true));
        assert!(pass.compact_request_methods);
        assert!(!pass.defer_entry_branch(false));
        pass.begin();
        assert!(!pass.defer_entry_branch(true));
        pass.dirty = true;
        assert!(pass.defer_entry_branch(true));
        pass.begin();
        pass.dirty = true;
        assert!(!pass.defer_entry_branch(true));
    }
}
