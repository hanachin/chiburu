//! Reuse published native groups when a later pass reaches the same arena and ABI.
//! A replay keeps expression IDs, loop labels and native-call indices unchanged.
use super::{Function, Registry, RejectedProjection};
use crate::{expr, heap_strings, machine::Machine, native_admission};
use std::{cell::RefCell, collections::{BTreeMap, BTreeSet}, rc::Rc};

pub(super) const MIN_VISITS: u64 = 8_192;
const MAX_EXPRESSIONS: usize = 1_500_000;
const MAX_GROUPS: usize = 16;

#[derive(Debug, Default)]
pub(super) struct Cache {
    previous: Vec<Group>,
    current: Vec<Group>,
}

#[derive(Debug)]
pub(super) struct Input {
    first: usize,
    options: Options,
    world: Rc<serde_json::Value>,
    source: im_rc::HashMap<u64, Rc<serde_json::Value>>,
    arena: expr::ArenaCheckpoint,
    admission: native_admission::Pass,
    speculation: Speculation,
    initial_producer_observations: u64,
    heap: heap_strings::Facts,
    rejections: Vec<RejectedProjection>,
}

#[derive(Debug)]
struct Group {
    input: Input,
    arena: expr::SharedExpressions,
    registry: Option<Rc<RefCell<Registry>>>,
    records: im_rc::HashMap<u64, Rc<crate::flow::Record>>,
    end: expr::ArenaCheckpoint,
    heap: heap_strings::Facts,
    admission_flags: [bool; 5],
    rejections: Vec<RejectedProjection>,
    functions: Vec<Function>,
    previous_functions: Vec<Function>,
    reads: Reads,
    producer_dependent: bool,
    visits: u64,
}

#[derive(Clone, Debug)]
pub(super) struct Reads {
    pub(super) discovered: BTreeMap<u64, bool>,
    pub(super) admission: BTreeSet<u64>,
    pub(super) array_domain: bool,
}

impl Reads {
    pub(super) fn recorded(m: &Machine) -> Self {
        Self {
            discovered: m.restart_reads.as_ref().expect("cache dependencies").borrow().clone(),
            admission: m.restart_admission_reads.as_ref().expect("recorded admission").borrow().clone(),
            array_domain: m.restart_array_domain_read.as_ref().is_some_and(|read| read.get()),
        }
    }

    // A larger solve containing a restored group inherits its dependencies.
    pub(super) fn forward(&self, m: &Machine) {
        if let Some(outer) = &m.restart_reads {
            outer.borrow_mut().extend(&self.discovered);
        }
        if let Some(outer) = &m.restart_admission_reads {
            outer.borrow_mut().extend(&self.admission);
        }
        if let Some(read) = &m.restart_array_domain_read {
            read.set(read.get() || self.array_domain);
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Options {
    budgets: (u64, usize),
    work_window: Option<u64>,
    rack_binary: bool,
    nested_arrays: bool,
    projections: bool,
    value_producers: bool,
    compact_request_methods: bool,
}

#[cfg(test)]
mod tests {
    use super::Options;

    #[test]
    fn array_domain_change_requires_a_proof_of_independence() {
        let old = Options {
            budgets: (10, 20),
            work_window: None,
            rack_binary: false,
            nested_arrays: false,
            projections: true,
            value_producers: true,
            compact_request_methods: true,
        };
        let mut new = Options { nested_arrays: true, ..old.clone() };
        assert_eq!(old.mismatch(new.clone(), false, false), Some("analysis_options"));
        assert_eq!(old.mismatch(new.clone(), true, true), Some("array_domain_dependency"));
        assert_eq!(old.mismatch(new.clone(), false, true), None);
        assert_eq!(old.mismatch(old.clone(), true, true), None);

        new.value_producers = false;
        assert_eq!(old.mismatch(new, false, true), Some("value_producer_mode"));

        let discovery = Options { compact_request_methods: false, ..old.clone() };
        assert_eq!(discovery.mismatch(old, false, true), Some("analysis_options"));
    }

    #[test]
    fn a_smaller_pass_limit_only_reuses_a_group_that_fits_the_remaining_windowed_budget() {
        let original = Options {
            budgets: (100, 20), work_window: Some(50), rack_binary: false, nested_arrays: false,
            projections: true, value_producers: true, compact_request_methods: true,
        };
        let compatible = |nodes, branches, window, spent, visits| {
            let mut later = Options { budgets: (nodes, branches), work_window: window, ..original.clone() };
            later.account_for_remaining_budget(&original, spent, visits);
            original.mismatch(later, false, false).is_none()
        };
        assert!(compatible(60, 20, Some(50), 20, 40));
        assert!(!compatible(60, 20, Some(50), 20, 41));
        assert!(!compatible(60, 20, Some(50), 61, 0));
        assert!(!compatible(60, 10, Some(50), 20, 40));
        assert!(!compatible(60, 20, Some(45), 20, 40));
        assert!(!compatible(60, 20, None, 20, 40));
        assert!(!compatible(101, 20, Some(50), 20, 40));
    }
}

impl Options {
    pub(super) fn current(m: &Machine) -> Self {
        Self {
            budgets: (m.node_budget, m.branch_budget),
            work_window: m.request_work.as_ref().map(|work| work.borrow().window),
            rack_binary: m.rack_binary,
            nested_arrays: m.nested_shared_arrays,
            projections: m.environment_projections,
            value_producers: m.value_producers,
            compact_request_methods: m.native_admission.borrow().compact_request_methods,
        }
    }

    // A plain native activation installs its own node and branch limits.
    // The compact policy only affects discovery of projected boundaries.
    pub(super) fn for_body(m: &Machine) -> Self {
        Self {
            budgets: (super::PLAIN_BODY_LIMIT, super::BODY_BRANCH_LIMIT),
            compact_request_methods: false,
            ..Self::current(m)
        }
    }

    /// During windowed analysis the remaining cumulative allowance shrinks
    /// between passes. Closed native bodies keep their own per-body limits.
    /// Keep every other option and require enough room for the original solve.
    fn account_for_remaining_budget(&mut self, original: &Self, spent: u64, body_visits: u64) {
        if self.work_window.is_some() && self.work_window == original.work_window
            && self.budgets.0 < original.budgets.0
            && self.budgets.0.checked_sub(spent).is_some_and(|left| body_visits <= left)
        {
            self.budgets.0 = original.budgets.0;
        }
    }

    fn mismatch(&self, mut current: Self, recorded_array_read: bool, reuse_array_independent: bool) -> Option<&'static str> {
        if self.nested_arrays != current.nested_arrays && reuse_array_independent {
            if recorded_array_read {
                return Some("array_domain_dependency");
            }
            current.nested_arrays = self.nested_arrays;
        }
        if self.value_producers != current.value_producers {
            Some("value_producer_mode")
        } else if self.projections != current.projections {
            Some("environment_projection_mode")
        } else {
            (self != &current).then_some("analysis_options")
        }
    }
}

pub(super) fn admission_flags(pass: &native_admission::Pass) -> [bool; 5] {
    [pass.value_producers_used, pass.environment_projections_used, pass.recursive_byte_sharing_used,
        pass.early_exception_sharing_used, pass.used_discovery_inlining]
}

// A continuation join is not a budget. Its counter asks the owner
// to retry without sharing if representation later fails. A published
// body can be reused within that attempt while the original joins
// remain accounted for. Never transfer it into a separate-path replay.
#[derive(Debug)]
pub(super) struct Speculation {
    budgets: [Option<usize>; 2],
    joins: Option<(Rc<std::cell::Cell<usize>>, usize)>,
}

impl Speculation {
    pub(super) fn capture(pass: &native_admission::Pass) -> Self {
        Self {
            budgets: [pass.hash_merge_budget.as_ref().map(|(_, count)| count.get()),
                pass.mixed_reference_attempts.as_ref().map(|count| count.get())],
            joins: pass.extended_continuation_joins.as_ref().map(|cell| (cell.clone(), cell.get())),
        }
    }

    pub(super) fn accounted_for(&self, pass: &native_admission::Pass) -> bool {
        match (&self.joins, &pass.extended_continuation_joins) {
            (None, None) => true,
            (Some((owner, count)), Some(now)) => Rc::ptr_eq(owner, now) && now.get() >= *count,
            _ => false,
        }
    }

    pub(super) fn seal(&mut self, pass: &native_admission::Pass) -> bool {
        let end = Self::capture(pass);
        if self.budgets != end.budgets || !self.accounted_for(pass) { return false; }
        *self = end;
        true
    }
}

pub(super) fn same_inputs(first: &Function, second: &Function) -> bool {
    first.id == second.id && same_contract(first, second)
}

pub(super) fn same_contract(first: &Function, second: &Function) -> bool {
    macro_rules! equal {
        ($($field:ident),+ $(,)?) => { $(first.$field == second.$field)&&+ };
    }
    equal!(
        rid, entry, kinds, receiver, receiver_kind, projection, environment,
        source_arity, environment_inputs, assignment, string_producer, value_producer, throw_targets, active_exception,
        distinct_exception_roots, ambient_independent, excluded_objects,
    )
}

fn same_signature(first: &Function, second: &Function) -> bool {
    same_inputs(first, second) && first.parameters == second.parameters
        && first.arguments == second.arguments && first.trace == second.trace
}

fn same_published(first: &Function, second: &Function) -> bool {
    same_signature(first, second)
        && first.summary == second.summary
        && first.cell_demands == second.cell_demands
        && first.postconditions == second.postconditions
        && first.environment_used == second.environment_used
        && first.forwarded_stores == second.forwarded_stores
        && first.body.is_some() == second.body.is_some()
}

impl Input {
    pub(super) fn new(m: &Machine, first: usize) -> Result<Self, &'static str> {
        // A source outline can open the same independent native solve as the
        // entry queue. analyze_body builds a fresh frame and resets its
        // region materializations before binding the native arguments.
        if !m.at_entry()
            || !m.world.dispatch_unchanged()
            || m.region_materializations.is_some() && (first != 0 || m.source_loop.is_some())
        {
            return Err("outside analysis entry");
        }
        let registry = m.recursive_methods.borrow();
        let function = registry.functions.get(first).ok_or("missing root")?;
        let arena = m.expressions.borrow();
        if registry.solving || registry.functions.len() != first + 1 { return Err("nested solve"); }
        if !function.environment && function.projection.is_none() { return Err("outside selected boundary kinds"); }
        if arena.nodes.len() > MAX_EXPRESSIONS { return Err("arena capacity"); }
        let admission = m.native_admission.borrow();
        Ok(Self {
            first,
            options: Options::current(m),
            world: m.world.snapshot.clone(),
            source: m.world.records.clone(),
            arena: arena.checkpoint(),
            admission: admission.clone(),
            speculation: Speculation::capture(&admission),
            initial_producer_observations: registry.value_producer_observations,
            heap: m.heap_strings.borrow().clone(),
            rejections: registry.rejected_projections.clone(),
        })
    }
}

impl Cache {
    pub(super) fn has_completed_groups(&self) -> bool {
        !self.current.is_empty()
    }

    pub(super) fn advance(&mut self, profile: &crate::analysis_profile::Run) {
        self.previous = std::mem::take(&mut self.current);
        // The old pass is finished. Check the published bodies while its
        // registry is available, then release the unrelated bodies and any
        // expressions allocated after the last retained group.
        self.previous.retain_mut(|group| match group.seal() {
            Ok(()) => true,
            Err(reason) => {
                profile.restart_build(group.functions[0].rid, reason, 0);
                false
            }
        });
        if let Some(last) = self.previous.iter().max_by_key(|group| group.end.len) {
            debug_assert!(self.previous.iter().all(|group| Rc::ptr_eq(&last.arena, &group.arena)));
            last.arena.borrow_mut().retain_replay_prefix(last.end.len);
        }
    }

    pub(super) fn store(&mut self, m: &Machine, mut input: Input, visits: u64, reads: Reads) -> &'static str {
        let admission = m.native_admission.borrow();
        let mut registry = m.recursive_methods.borrow_mut();
        let arena = m.expressions.borrow();
        if visits < MIN_VISITS { return "below retention threshold"; }
        if self.current.len() >= MAX_GROUPS { return "group capacity"; }
        if arena.nodes.len() > MAX_EXPRESSIONS { return "arena capacity"; }
        if !input.speculation.seal(&admission) { return "changed speculative decisions"; }
        if !input.admission.same_inputs(&admission) || input.admission.dirty != admission.dirty
            || input.admission.revision != admission.revision
        {
            return "changed admission inputs";
        }
        if !arena.replayable_since(&input.arena) { return "changed arena prefix"; }
        let functions = &registry.functions[input.first..];
        if functions.iter().any(|function| function.body.is_none()) {
            return "unpublished native bodies";
        }
        let before = admission_flags(&input.admission);
        let after = admission_flags(&admission);
        self.current.push(Group {
            end: arena.checkpoint(),
            registry: Some(m.recursive_methods.clone()),
            records: m.records.clone(),
            arena: m.expressions.clone(),
            heap: m.heap_strings.borrow().clone(),
            admission_flags: std::array::from_fn(|index| after[index] && !before[index]),
            rejections: registry.rejected_projections.clone(),
            functions: functions.to_vec(),
            previous_functions: registry.functions[..input.first].to_vec(),
            reads,
            producer_dependent: !registry.independent_of_value_producers_since(input.initial_producer_observations),
            visits,
            input,
        });
        registry.reuse.restart_groups_stored += 1;
        "retained"
    }

    pub(super) fn restore(&self, m: &Machine, first: usize) -> Option<(u64, Reads, bool)> {
        let rid = m.recursive_methods.borrow().functions[first].rid;
        let reuse_array_independent = std::env::var("CHIBURU_TRIAL_ARRAY_DOMAIN_DEPENDENCIES").as_deref() == Ok("1");
        for group in self.previous.iter().filter(|group| group.input.first == first && group.functions[0].rid == rid) {
            match group.restore(m, reuse_array_independent) {
                Ok(()) => return Some((group.visits, group.reads.clone(), group.input.options.nested_arrays != m.nested_shared_arrays)),
                Err(reason) => {
                    let mut registry = m.recursive_methods.borrow_mut();
                    m.profile_run.restart_build(rid, reason, 0);
                    if let Some(census) = &m.profile_run.methods {
                        if let Some(record) = m.records.get(&rid) {
                            census.borrow_mut().decision(record, reason);
                        }
                    }
                    *registry.reuse.restart_misses.entry(reason).or_default() += 1;
                }
            }
        }
        None
    }
}

impl Group {
    fn seal(&mut self) -> Result<(), &'static str> {
        let registry = self.registry.take().expect("current cache group");
        let registry = registry.borrow();
        let ids = self.input.first..self.input.first + self.functions.len();
        let survivors = registry.functions.get(ids.clone()).ok_or("discarded removed bodies")?;
        if !survivors.iter().zip(&self.functions).all(|(current, cached)| {
            current.incarnation == cached.incarnation
                && current.body.as_ref().zip(cached.body.as_ref()).is_some_and(|(lhs, rhs)| Rc::ptr_eq(lhs, rhs))
        }) {
            return Err("discarded replaced body");
        }
        ids.into_iter().all(|id| native_admission::proven(id, &self.records, &registry.functions, false))
            .then_some(()).ok_or("discarded unproven callee")
    }

    fn restore(&self, m: &Machine, reuse_array_independent: bool) -> Result<(), &'static str> {
        use std::ops::Range;
        let first = self.input.first;
        let ids: Range<usize> = first..first + self.functions.len();
        if Rc::ptr_eq(&self.arena, &m.expressions)
            || !Rc::ptr_eq(&self.input.world, &m.world.snapshot) || !m.world.dispatch_unchanged()
            || !self.input.source.ptr_eq(&m.world.records)
        {
            return Err("source_world");
        }
        let mut options = Options::current(m);
        if options.budgets.0 != self.input.options.budgets.0 {
            let outer = m.request_work.as_ref().map_or(0, |work| work.borrow().outer_visits());
            let spent = outer.saturating_add(m.recursive_methods.borrow().visits);
            options.account_for_remaining_budget(&self.input.options, spent, self.visits);
        }
        // A disabled specialization cannot introduce a new candidate. An enabled
        // solve that never used the option remains valid after disabling it.
        if self.input.options.value_producers && !options.value_producers && !self.producer_dependent {
            options.value_producers = true;
        }
        if self.producer_dependent && self.input.admission.inlined_producer_sites != m.native_admission.borrow().inlined_producer_sites {
            return Err("value_producer_call_sites");
        }
        if let Some(reason) = self.input.options.mismatch(options, self.reads.array_domain, reuse_array_independent) {
            return Err(reason);
        }
        if !self.input.speculation.accounted_for(&m.native_admission.borrow()) {
            return Err("continuation_replay");
        }
        if !m.native_admission.borrow().satisfies_reads(&self.input.admission, &self.reads.admission) {
            return Err("admission_facts");
        }
        if *m.heap_strings.borrow() != self.input.heap {
            return Err("heap_facts");
        }
        if self.reads.discovered.iter().any(|(rid, found)| m.discovered_native_methods.contains(rid) != *found) {
            return Err("discovered_methods");
        }
        // Each pass parses the same immutable source into its own Records.
        // Sealing checked the old proofs. Republish the copied bodies against
        // the equivalent records in the current pass.
        let mut registry = m.recursive_methods.borrow_mut();
        let [function] = registry.functions.get(first..).unwrap_or_default() else { return Err("native_signatures") };
        if registry.solving || !same_signature(function, &self.functions[0])
            || registry.rejected_projections != self.input.rejections
            || !registry.functions[..first].iter().zip(&self.previous_functions)
                .all(|(current, cached)| same_published(current, cached))
        {
            return Err("native_signatures");
        }
        let old = self.arena.borrow();
        let mut arena = m.expressions.borrow_mut();
        if old.nodes.len() < self.end.len || !arena.matches_checkpoint(&old, &self.input.arena) {
            return Err("arena_prefix");
        }
        let mut functions = registry.functions[..first].to_vec();
        let mut incarnation = registry.next_incarnation;
        for cached in &self.functions {
            let record = m.records.get(&cached.rid).ok_or("missing_record")?;
            let mut function = cached.clone();
            let mut plan = function.body.as_deref().expect("published native plan").clone();
            plan.expressions = m.expressions.clone();
            let plan = crate::sealed_body::publish(plan);
            function.proof = Some(native_admission::Proof::new(&plan, record.clone()));
            function.body = Some(plan);
            function.incarnation = incarnation;
            incarnation += 1;
            functions.push(function);
        }
        if !ids.clone().all(|id| native_admission::proven(id, &m.records, &functions, false)) {
            return Err("callee_proofs");
        }
        arena.replay_tail(&old, &self.end);
        *m.heap_strings.borrow_mut() = self.heap.clone();
        let mut admission = m.native_admission.borrow_mut();
        let [producer, projection, byte_sharing, exception_sharing, discovery] = self.admission_flags;
        admission.value_producers_used |= producer;
        admission.environment_projections_used |= projection;
        admission.recursive_byte_sharing_used |= byte_sharing;
        admission.early_exception_sharing_used |= exception_sharing;
        admission.used_discovery_inlining |= discovery;
        registry.next_incarnation = incarnation;
        registry.functions = functions;
        registry.rejected_projections.clone_from(&self.rejections);
        if self.producer_dependent {
            registry.value_producer_observations += 1;
        }
        registry.reuse.restored_group_visits += self.visits;
        registry.reuse.restart_hits += 1;
        registry.reuse.instruction_visits_saved += self.visits;
        Ok(())
    }
}

#[cfg(test)]
mod speculative_tests {
    use super::*;
    use std::cell::Cell;

    #[test]
    fn retained_joins_are_tied_to_one_attempt_and_survive_only_while_counted() {
        let mut pass = native_admission::Pass::default();
        let owner = Rc::new(Cell::new(0));
        pass.extended_continuation_joins = Some(owner.clone());
        let mut proof = Speculation::capture(&pass);
        owner.set(2);
        assert!(proof.seal(&pass));
        owner.set(3);
        assert!(proof.accounted_for(&pass));
        owner.set(1);
        assert!(!proof.accounted_for(&pass));
        pass.extended_continuation_joins = Some(Rc::new(Cell::new(3)));
        assert!(!proof.accounted_for(&pass));
        pass.extended_continuation_joins = None;
        assert!(!proof.accounted_for(&pass));

        let mixed = Rc::new(Cell::new(0));
        pass.mixed_reference_attempts = Some(mixed.clone());
        let mut proof = Speculation::capture(&pass);
        mixed.set(1);
        assert!(!proof.seal(&pass));
    }
}
