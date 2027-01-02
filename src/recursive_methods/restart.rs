//! Reuse verified native bodies across analysis passes. After a source
//! extension, recheck dependencies and bind each group to the definitions,
//! functions and expressions of the new pass.
mod projections;
mod relocate;
pub(crate) use projections::ProjectionReads;
use crate::load_hints::{inputs::{Evidence, Inputs, Observations}, links::{Definitions, Links}};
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
    extension: Option<Inputs>,
    options: Options,
    world: Rc<serde_json::Value>,
    source: im_rc::HashMap<u64, Rc<serde_json::Value>>,
    arena: expr::ArenaCheckpoint,
    admission: Rc<native_admission::Pass>,
    speculation: Speculation,
    initial_producer_observations: u64,
    heap: heap_strings::Facts,
    rejections: Vec<RejectedProjection>,
}

#[derive(Debug)]
struct Group {
    input: Input,
    evidence: Option<Evidence>,
    links: Option<Rc<Links>>,
    joins: usize,
    arena: expr::SharedExpressions,
    registry: Option<Rc<RefCell<Registry>>>,
    records: im_rc::HashMap<u64, Rc<crate::flow::Record>>,
    end: expr::ArenaCheckpoint,
    heap: heap_strings::Facts,
    admission_flags: [bool; 5],
    rejections: Vec<RejectedProjection>,
    functions: Vec<Function>,
    previous_functions: Vec<Rc<Function>>,
    reads: Reads,
    steps: Vec<super::transitions::SavedStep>,
    producer_dependent: bool,
    visits: u64,
}

#[derive(Clone, Debug)]
pub(super) struct Reads {
    pub(super) discovered: BTreeMap<u64, bool>,
    pub(super) admission: BTreeSet<u64>,
    pub(super) array_domain: bool,
    // Same-world groups only need the representation queries. A source
    // extension instead uses its complete, relinkable journal.
    pub(super) representations: Option<Rc<Inputs>>,
}

impl Reads {
    pub(super) fn recorded(m: &Machine) -> Self {
        Self {
            representations: None,
            discovered: m.restart_reads.as_ref().expect("cache dependencies").borrow().clone(),
            admission: m.restart_admission_reads.as_ref().expect("recorded admission").borrow().clone(),
            array_domain: m.restart_array_domain_read.as_ref().is_some_and(|read| read.get()),
        }
    }

    pub(super) fn relink(&mut self, links: &Links) -> Result<(), &'static str> {
        self.admission = self.admission.iter().map(|&id| links.current(id)).collect::<Result<_, _>>()?;
        self.discovered = self.discovered.iter().map(|(&id, &yes)| Ok((links.current(id)?, yes)))
            .collect::<Result<_, &'static str>>()?;
        Ok(())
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
pub(super) fn test_function() -> Function {
    use crate::value::Value;
    Function {
        id: 0, incarnation: 1, rid: 5, lexical: None, receiver: Value::Saved(1), receiver_kind: None, projection: None,
        environment: false, source_arity: 0, environment_inputs: vec![], environment_used: Default::default(),
        assignment: None, string_producer: false, value_producer: false, transfer_targets: Default::default(),
        entry: None, kinds: vec![], active_exception: None, distinct_exception_roots: true,
        ambient_independent: true, saved_arrays: Default::default(), excluded_objects: Default::default(), snapshot_reads: Default::default(),
        parameters: vec![], arguments: vec![], trace: Value::Nil, summary: Default::default(),
        returns_by_input: Default::default(), body: None, body_entry_expression: None,
        private_string_parameters: Default::default(), cell_demands: Default::default(),
        cell_writes: None, array_writes: None, hash_writes: None, hash_insertions: None,
        postconditions: Default::default(), binding_postconditions: Default::default(), store_tag: None,
        forwarded_stores: Default::default(), proof: None, passes: 0, visits: 0,
    }
}

#[cfg(test)]
mod tests {
    use super::Options;

    #[test]
    fn staging_a_nested_group_does_not_prove_its_pending_sibling() {
        use super::{Function, initial_result, native_admission::{Proof, proven, stage_group}};
        use crate::{flow::Record, ids::NodeId, plan::{Node, Plan}, runtime_hashes::Action, value::Value};
        use std::{collections::BTreeSet, rc::Rc};

        let record: Rc<Record> = Rc::new(serde_json::from_value(serde_json::json!({
            "id": 5, "nregs": 1, "ilen": 0, "instructions": []
        })).unwrap());
        let records = im_rc::hashmap![5 => record.clone()];
        let mut sibling = super::test_function();
        assert!(initial_result(&sibling));
        sibling.passes = 1;
        assert!(!initial_result(&sibling));
        sibling.passes = 0;
        let plan = Rc::new(Plan {
            nodes: vec![Node::IteratorHash {
                action: Rc::new(Action::NativeCall {
                    event: 1, function: 0, receiver: None, writes_receiver: false,
                    args: vec![], trace: Value::Nil, allocations: vec![],
                }),
                next: NodeId(1),
            }],
            ..Default::default()
        });
        let child = Function {
            id: 1, incarnation: 2, proof: Some(Proof::new(&plan, record.clone())), body: Some(plan),
            ..sibling.clone()
        };
        let mut functions = [sibling, child];
        let waiting = BTreeSet::from([0]);
        assert!(stage_group(1..2, &records, &functions, &waiting));
        assert!(!stage_group(1..2, &records, &functions, &BTreeSet::new()));
        assert!(!stage_group(0..2, &records, &functions, &waiting));
        assert!(!proven(1, &records, &functions, false));
        let body = Rc::new(Plan::default());
        functions[0].proof = Some(Proof::new(&body, record));
        functions[0].body = Some(body);
        assert!(!stage_group(1..2, &records, &functions, &waiting));
        assert!(proven(1, &records, &functions, false));
        functions[0].body = Some(Rc::new(Plan::default()));
        assert!(!proven(1, &records, &functions, false));
    }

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
    fn a_changed_pass_limit_only_reuses_a_group_that_fits_the_remaining_windowed_budget() {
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
        assert!(compatible(101, 20, Some(50), 20, 40));
        assert!(!compatible(101, 20, Some(50), 80, 40));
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

    fn effective(m: &Machine) -> Self {
        let mut options = Self::current(m);
        options.nested_arrays |= m.method_resume.as_ref().is_some_and(|resume| resume.active());
        options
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

    /// The cumulative work allowance can shrink on retries or grow when
    /// linking more source. The window determines the per-body limits.
    /// Keep every other option and require enough room for the original solve.
    fn account_for_remaining_budget(&mut self, original: &Self, spent: u64, body_visits: u64) {
        if self.work_window.is_some() && self.work_window == original.work_window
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
        rid, lexical, entry, kinds, receiver, receiver_kind, projection, environment,
        source_arity, environment_inputs, assignment, string_producer, value_producer, transfer_targets, active_exception,
        distinct_exception_roots, ambient_independent, excluded_objects, saved_arrays,
    )
}

// A plain, as yet unscheduled function has exactly the bottom summary.
// No projection cells, stores or return facts may have been learned. Its
// formal expression numbers are private to the callee.
pub(super) fn initial_result(f: &Function) -> bool {
    f.body.is_none() && f.passes == 0 && f.visits == 0 && f.proof.is_none()
        && !f.environment && f.projection.is_none() && !f.string_producer && !f.value_producer
        && f.summary == super::Summary::default() && f.cell_demands == Default::default()
        && f.environment_used.is_empty() && f.forwarded_stores.is_empty()
        && matches!(f.receiver, crate::value::Value::Saved(_) | crate::value::Value::Class(_))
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
        Self::capture(m, first, false)
    }

    fn capture(m: &Machine, first: usize, extension: bool) -> Result<Self, &'static str> {
        // A source outline can open the same independent native solve as the
        // entry queue. analyze_body builds a fresh frame and resets its
        // region materializations before binding the native arguments.
        if !m.state.array_contents.is_empty() { return Err("borrowed array inputs"); }
        if !extension && !m.at_entry()
            || !m.world.dispatch_unchanged()
            || !extension && m.region_materializations.is_some() && (first != 0 || m.source_loop.is_some())
        {
            return Err("outside analysis entry");
        }
        let registry = m.recursive_methods.borrow();
        let function = registry.functions.get(first).ok_or("missing root")?;
        let arena = m.expressions.borrow();
        if !extension && registry.solving || registry.functions.len() != first + 1 { return Err("nested solve"); }
        if !extension && !function.environment && function.projection.is_none() { return Err("outside selected boundary kinds"); }
        if arena.nodes.len() > MAX_EXPRESSIONS { return Err("arena capacity"); }
        let admission = m.native_admission.borrow();
        Ok(Self {
            first,
            extension: extension.then(Inputs::default),
            options: if extension { Options::effective(m) } else { Options::current(m) },
            world: if extension { Rc::default() } else { m.world.snapshot.clone() },
            source: if extension { Default::default() } else { m.world.records.clone() },
            arena: arena.checkpoint(),
            admission: Rc::new(admission.clone()),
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
        if input.extension.is_none() && visits < MIN_VISITS { return "below retention threshold"; }
        if self.current.len() >= MAX_GROUPS && input.extension.is_none() { return "group capacity"; }
        if arena.nodes.len() > MAX_EXPRESSIONS { return "arena capacity"; }
        let joins = input.speculation.joins.as_ref().map_or(0, |(owner, initial)| owner.get().saturating_sub(*initial));
        if input.extension.is_some() && input.options.nested_arrays != Options::effective(m).nested_arrays {
            return "mixed_array_domain";
        }
        if !input.speculation.seal(&admission) { return "changed speculative decisions"; }
        if !input.admission.same_inputs(&admission) || input.admission.dirty != admission.dirty
            || input.admission.revision != admission.revision
        {
            return "changed admission inputs";
        }
        if !arena.replayable_since(&input.arena) { return "changed arena prefix"; }
        let functions = &registry.functions[input.first..];
        if let Some(deps) = &mut input.extension {
            let keys = deps.projections.keys();
            deps.records.extend(keys.map(|key| key.record));
            for arg in functions.iter().flat_map(|f| &f.environment_inputs)
                .chain(deps.projections.keys().flat_map(|k| &k.environment_inputs))
            {
                use crate::request_environment::Input;
                deps.binding_tags |= match arg {
                    Input::Cell(_, domain, _) => domain.exception_tags(),
                    Input::ExceptionSlot(_) => u64::MAX,
                    _ => 0,
                };
            }
        }
        if functions.iter().any(|function| function.body.is_none()) {
            return "unpublished native bodies";
        }
        let before = admission_flags(&input.admission);
        let after = admission_flags(&admission);
        // Consecutive boundaries usually have the same published prefix.
        // It serves only the exact-replay check, so share a slot precisely
        // when every fact tested by that check is identical.
        let prior = self.current.last();
        // The deltas above are per solve. After sealing, only admission
        // inputs are queried. Share an identical snapshot until relinking
        // projects it onto the reads of one surviving group.
        if let Some(previous) = prior.filter(|g| g.input.admission.same_inputs(&input.admission)) {
            input.admission = previous.input.admission.clone();
        }
        let previous_functions = registry.functions[..input.first].iter().enumerate().map(|(i, f)| {
            prior.and_then(|g| g.previous_functions.get(i))
                .filter(|old| same_published(old, f)).cloned().unwrap_or_else(|| Rc::new(f.clone()))
        }).collect();
        let steps = if input.extension.is_some() {
            m.restart_reuse.as_ref().map(|cache| cache.borrow().transitions.steps(functions)).unwrap_or_default()
        } else { vec![] };
        self.current.push(Group {
            steps,
            evidence: None, links: None, joins,
            end: arena.checkpoint(),
            registry: Some(m.recursive_methods.clone()),
            records: m.records.clone(),
            arena: m.expressions.clone(),
            heap: m.heap_strings.borrow().clone(),
            admission_flags: std::array::from_fn(|index| after[index] && !before[index]),
            rejections: registry.rejected_projections.clone(),
            functions: functions.to_vec(),
            previous_functions,
            reads,
            producer_dependent: !registry.independent_of_value_producers_since(input.initial_producer_observations),
            visits,
            input,
        });
        if self.current.last().unwrap().input.extension.is_none() { registry.reuse.restart_groups_stored += 1; }
        "retained"
    }

    pub(super) fn restore(&self, m: &Machine, first: usize) -> Option<(u64, Reads, bool)> {
        let rid = m.recursive_methods.borrow().functions[first].rid;
        let reuse_array_independent = std::env::var("CHIBURU_TRIAL_ARRAY_DOMAIN_DEPENDENCIES").as_deref() == Ok("1");
        for group in self.previous.iter().filter(|group| group.input.first == first && group.functions[0].rid == rid) {
            match group.restore(m, first, reuse_array_independent, &Publications::default()) {
                Ok(_) => return Some((group.visits, group.reads.clone(), group.input.options.nested_arrays != m.nested_shared_arrays)),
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
    // Rebind source dependencies once per extension, including inline
    // callees absent from the published plan. Relink all record-indexed
    // facts in parallel before comparing them with the new pass.
    fn link(&mut self, world: &crate::world::World, links: &Rc<Links>, batch: &mut Observations<'_>) -> Result<(), &'static str> {
        let deps = self.input.extension.as_mut().unwrap();
        self.evidence.as_ref().unwrap().check(&deps.observe_in(batch)?)?;
        let rebind = |f: &mut Function| -> Result<(), &'static str> {
            f.rid = links.current(f.rid)?;
            if let Some(env) = &mut f.lexical { env.relink(links)?; }
            Ok(())
        };
        for f in &mut self.functions { rebind(f)?; }
        // Once definition numbers move, only relocation is possible.
        // Its imports name verified publications, never a caller prefix.
        if links.moved() {
            for &id in deps.pending.keys() {
                let f = Rc::make_mut(&mut self.previous_functions[id]);
                rebind(f)?;
            }
            if deps.pending.is_empty() { self.previous_functions.clear(); }
        }
        for r in self.input.rejections.iter_mut().chain(&mut self.rejections) {
            r.record = links.current(r.record)?;
        }
        self.input.heap.relink(links)?;
        self.heap.relink(links)?;
        self.input.arena.relink(links)?;
        self.end.relink(links)?;
        Rc::make_mut(&mut self.input.admission).relink_reads(&self.reads.admission, &deps.environments, links)?;
        self.reads.relink(links)?;
        deps.translate(links)?;
        self.steps.retain_mut(|step| step.relink(links).is_ok());
        self.input.world = world.snapshot.clone();
        self.input.source = world.records.clone();
        self.links = Some(links.clone());
        self.evidence = None;
        Ok(())
    }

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
        if let Some(deps) = &self.input.extension {
            for (&id, &incarnation) in &deps.pending {
                if !initial_result(&self.previous_functions[id]) || registry.functions[id].incarnation != incarnation
                    || !native_admission::proven(id, &self.records, &registry.functions, false)
                { return Err("discarded pending callee"); }
            }
        }
        ids.into_iter().all(|id| native_admission::proven(id, &self.records, &registry.functions, false))
            .then_some(()).ok_or("discarded unproven callee")
    }

    fn restore(&self, m: &Machine, first: usize, reuse_array_independent: bool, published: &Publications) -> Result<bool, &'static str> {
        use std::ops::Range;
        let ids: Range<usize> = first..first + self.functions.len();
        if Rc::ptr_eq(&self.arena, &m.expressions) || !m.world.dispatch_unchanged() {
            return Err("source_world");
        }
        if !Rc::ptr_eq(&self.input.world, &m.world.snapshot) || !self.input.source.ptr_eq(&m.world.records) {
            return Err("source_world");
        }
        let mut options = if self.input.extension.is_some() { Options::effective(m) } else { Options::current(m) };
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
        // Discovery and the final pass can use different inline limits.
        // Only the affected call sites consult this policy. A callee
        // restored from another group has already checked its own reads.
        if self.input.extension.as_ref().is_some_and(|deps| !deps.inline_policy) {
            options.compact_request_methods = self.input.options.compact_request_methods;
        }
        if let Some(reason) = self.input.options.mismatch(options, self.reads.array_domain, reuse_array_independent) {
            return Err(reason);
        }
        // An extension enters a fresh attempt. Transfer the number of joins
        // so that a later representation failure still triggers rollback.
        if self.input.extension.is_some() {
            if self.input.speculation.joins.is_some() != m.native_admission.borrow().extended_continuation_joins.is_some() {
                return Err("continuation_mode");
            }
        } else if !self.input.speculation.accounted_for(&m.native_admission.borrow()) {
            return Err("continuation_replay");
        }
        let admission = m.native_admission.borrow();
        let valid = if let Some(inputs) = &self.input.extension {
            admission.satisfies_capture_reads(&self.input.admission, &self.reads.admission, inputs)
        } else if let Some(queries) = &self.reads.representations {
            admission.binding_error_shapes == self.input.admission.binding_error_shapes
                && admission.satisfies_transfer(&self.input.admission, &self.reads.admission, Some(queries))
        } else {
            admission.satisfies_reads(&self.input.admission, &self.reads.admission)
        };
        drop(admission);
        if !valid {
            return Err("admission_facts");
        }
        // Reapply this group’s stores without inheriting unrelated facts.
        // A query of a mutable domain or frozen state pins the full input.
        let heap = if *m.heap_strings.borrow() == self.input.heap {
            self.heap.clone()
        } else {
            let inputs = self.input.extension.as_ref().ok_or("heap_facts")?;
            let mut merged = m.heap_strings.borrow().clone();
            if !merged.replay_bounded(&self.input.heap, &self.heap, inputs) {
                return Err("heap_facts");
            }
            merged
        };
        if self.reads.discovered.iter().any(|(rid, found)| m.discovered_native_methods.contains(rid) != *found) {
            return Err("discovered_methods");
        }
        // Each pass parses the same immutable source into its own Records.
        // Sealing checked the old proofs. Republish the copied bodies against
        // the equivalent records in the current pass.
        let mut registry = m.recursive_methods.borrow_mut();
        let [function] = registry.functions.get(first..).unwrap_or_default() else { return Err("native_signatures") };
        let mut external = BTreeMap::new();
        let mut waiting = BTreeSet::new();
        if let Some(inputs) = &self.input.extension {
            for &id in inputs.pending.keys() {
                let prior = &self.previous_functions[id];
                let mut matches = registry.functions[..first].iter().filter(|f| same_contract(prior, f) && initial_result(f));
                let current = matches.next().ok_or("pending_callee")?;
                // Only a new sibling after the enclosing worklist's
                // current frame qualifies. Never assume an ancestor, an
                // intermediate result or an ambiguous match is fresh.
                if !registry.solving || m.native_frame.as_ref().is_none_or(|frame| frame.function >= current.id)
                    || matches.next().is_some() || !waiting.insert(current.id)
                { return Err("pending_callee"); }
                external.insert(id, current.id);
            }
            for (&id, prior) in &inputs.external {
                let current = published.find(prior, &registry).ok_or("external_callee")?;
                if current >= first { return Err("external_callee"); }
                external.insert(id, current);
            }
        }
        let old = self.arena.borrow();
        let mut arena = m.expressions.borrow_mut();
        if old.nodes.len() < self.end.len { return Err("arena_prefix"); }
        let same = first == self.input.first && first == self.previous_functions.len()
            && same_signature(function, &self.functions[0])
            && registry.rejected_projections == self.input.rejections
            && registry.functions[..first].iter().zip(&self.previous_functions)
                .all(|(current, cached)| same_published(current, cached));
        let exact = same && self.links.as_ref().is_none_or(|links| !links.moved())
            && external.iter().all(|(old, new)| old == new) && arena.matches_checkpoint(&old, &self.input.arena);
        let relocated = if exact && (self.input.extension.is_some() || !registry.solving) {
            None
        } else if self.input.extension.is_some() {
            Some(self.rebind(&registry, function, &old, &arena, &external)?)
        } else {
            return Err(if same && !registry.solving { "arena_prefix" } else { "native_signatures" });
        };
        let mut functions = registry.functions[..first].to_vec();
        let mut incarnation = registry.next_incarnation;
        let (bodies, tail) = match relocated {
            Some(image) => (image.functions, Some((image.tail, image.rejections))),
            None => (self.functions.clone(), None),
        };
        for mut function in bodies {
            let record = m.records.get(&function.rid).ok_or("missing_record")?;
            let plan = function.body.as_mut().expect("published native plan");
            Rc::make_mut(plan).expressions = m.expressions.clone();
            function.proof = Some(native_admission::Proof::new(plan, record.clone()));
            function.incarnation = incarnation;
            incarnation += 1;
            functions.push(function);
        }
        if !native_admission::stage_group(ids, &m.records, &functions, &waiting) {
            return Err("callee_proofs");
        }
        if let Some(inputs) = &self.input.extension {
            if !m.world.literal_regexp.borrow_mut().restore(&inputs.regexps) { return Err("regexp_definition"); }
        }
        let moved = first != self.input.first || self.input.arena.len != arena.nodes.len();
        if let Some((tail, rejections)) = tail {
            tail.install(&mut arena);
            registry.rejected_projections.extend(rejections);
        } else {
            arena.replay_tail(&old, &self.end);
            registry.rejected_projections.clone_from(&self.rejections);
        }
        *m.heap_strings.borrow_mut() = heap;
        let mut admission = m.native_admission.borrow_mut();
        let [producer, projection, byte_sharing, exception_sharing, discovery] = self.admission_flags;
        admission.value_producers_used |= producer;
        admission.environment_projections_used |= projection;
        admission.recursive_byte_sharing_used |= byte_sharing;
        admission.early_exception_sharing_used |= exception_sharing;
        admission.used_discovery_inlining |= discovery;
        registry.next_incarnation = incarnation;
        registry.functions = functions;
        if self.producer_dependent {
            registry.value_producer_observations += 1;
        }
        if let Some(inputs) = &self.input.extension {
            if let Some(count) = &admission.extended_continuation_joins {
                count.update(|n| n + self.joins);
            }
            for &(owner, callee) in &inputs.forwarding {
                admission.forward_environment(owner, callee);
            }
            for &id in external.values() {
                super::retry::observe_call(&registry, id);
            }
            inputs.forward();
            if let Some(cache) = &m.restart_reuse {
                cache.borrow_mut().transitions.install_steps(&self.steps, m, &registry, &admission, first);
            }
        } else {
            crate::load_hints::inputs::opaque();
        }
        registry.reuse.restored_group_visits += self.visits;
        registry.reuse.restart_hits += 1;
        registry.reuse.instruction_visits_saved += self.visits;
        Ok(moved)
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

// The compiler process outlives a Box extension. An interrupted pass can
// donate only published groups, never its entry graph or a provisional summary.
// An external dependency must have been revalidated and installed by
// this pass. Weak handles prevent a rolled-back slot from matching a new
// function even when its signature and numeric index happen to coincide.
type Published = std::rc::Weak<crate::plan::Plan>;
#[derive(Default)]
struct Publications(Vec<(Published, usize, Published)>);

impl Publications {
    fn find(&self, prior: &Published, registry: &Registry) -> Option<usize> {
        self.0.iter().rev().find_map(|(old, id, installed)| {
            if !prior.ptr_eq(old) { return None; }
            let actual = registry.functions.get(*id)?.body.as_ref()?;
            installed.ptr_eq(&Rc::downgrade(actual)).then_some(*id)
        })
    }
}

#[derive(Default)]
struct Session {
    published: Publications,
    groups: Cache,
    previous_pass: Vec<Group>,
    enabled: bool,
    image: Option<crate::world::World>,
    definitions: Option<Definitions>,
    decisions: BTreeMap<&'static str, usize>,
    saved: u64,
    restored: BTreeMap<u64, u64>,
}

impl Session {
    // The cheap restart cache expects the same arena prefix and function
    // numbers. Keep relocation evidence for costly solves and their callees
    // when discovery changes call order without changing the source image.
    fn retain_pass(&mut self, world: &crate::world::World) {
        self.previous_pass.clear();
        let current = std::mem::take(&mut self.groups.current);
        if !self.enabled || !self.image.as_ref().is_some_and(|old|
            Rc::ptr_eq(&old.snapshot, &world.snapshot) && old.records.ptr_eq(&world.records))
        { return; }
        let links = Rc::new(Links::default());
        let mut needed = BTreeSet::new();
        // An external dependency must have been published before its caller.
        for mut group in current.into_iter().rev() {
            if group.visits < MIN_VISITS && !group.functions.iter().any(|f|
                f.body.as_ref().is_some_and(|body| needed.contains(&Rc::as_ptr(body))))
            { continue; }
            if group.seal().is_err() { continue; }
            let inputs = group.input.extension.as_ref().unwrap();
            needed.extend(inputs.external.values().map(Published::as_ptr));
            group.input.world = world.snapshot.clone();
            group.input.source = world.records.clone();
            group.links = Some(links.clone());
            group.records.clear();
            self.previous_pass.push(group);
        }
        self.previous_pass.reverse();
    }
}

thread_local! {
    static SESSION: RefCell<Session> = RefCell::default();
}

pub(crate) fn begin_pass(enabled: bool, world: &crate::world::World) {
    SESSION.with_borrow_mut(|s| {
        s.enabled = enabled && super::native_reuse_enabled() && crate::load_hints::tracking(world);
        if let Some(definitions) = s.definitions.take() {
            let links = Rc::new(definitions.link(world));
            let mut batch = Observations::new(world, &links);
            s.groups.previous.retain_mut(|group| match group.link(world, &links, &mut batch) {
                Ok(()) => true,
                Err(reason) => {
                    *s.decisions.entry(reason).or_default() += 1;
                    false
                }
            });
        }
        s.retain_pass(world);
        s.image = s.enabled.then(|| world.clone());
        crate::pure_summaries::capture::enable(s.enabled);
        s.published.0.clear();
    });
}

pub(crate) fn extend() {
    SESSION.with_borrow_mut(|s| {
        let mut completed = std::mem::take(&mut s.groups.current);
        // Do not serialize a body’s inputs on every admission pass. Most
        // candidates are superseded or never cross a load at all.
        let Some(image) = s.image.take() else { return };
        let links = Links::default();
        let mut batch = Observations::new(&image, &links);
        completed.retain_mut(|group| {
            let proof = group.seal().and_then(|_| group.input.extension.as_ref().unwrap().observe_in(&mut batch));
            match proof {
                Ok(proof) => {
                    group.evidence = Some(proof);
                    group.records.clear();
                    true
                }
                Err(reason) => {
                    *s.decisions.entry(reason).or_default() += 1;
                    false
                }
            }
        });
        s.definitions = (!completed.is_empty()).then(|| Definitions::capture(&image));
        *s.decisions.entry("sealed").or_default() += completed.len();
        s.groups.previous = completed;
    });
}

pub(crate) fn restored() -> bool {
    SESSION.with_borrow(|s| s.saved != 0) || crate::pure_summaries::capture::restored()
}

pub(crate) fn report(reporter: Option<crate::analysis_log::Reporter>) {
    SESSION.with_borrow_mut(|s| {
        if let Some(reporter) = reporter {
            if !s.decisions.is_empty() {
                reporter.event("capture_bodies", serde_json::json!({
                    "decisions": s.decisions, "instruction_visits_saved": s.saved, "visits_saved_by_record": s.restored,
                }));
            }
        }
        *s = Session::default();
    });
}

pub(super) struct Extension(Option<Input>);

impl Extension {
    pub(super) fn begin(m: &Machine, first: usize) -> Option<Self> {
        if !SESSION.with_borrow(|s| s.enabled) { return None; }
        let reject = |reason| {
            SESSION.with_borrow_mut(|s| *s.decisions.entry(reason).or_default() += 1);
            None
        };
        if !crate::projection_reads::dependencies::stable_dispatch(m) { return reject("request_dispatch"); }
        let input = match Input::capture(m, first, true) {
            Ok(input) => input,
            Err(reason) => return reject(reason),
        };
        crate::load_hints::inputs::start(m.recursive_methods.borrow().functions[first].rid, first);
        Some(Self(Some(input)))
    }

    pub(super) fn restore(&mut self, m: &Machine, first: usize) -> bool {
        SESSION.with_borrow_mut(|s| {
            let rid = m.recursive_methods.borrow().functions[first].rid;
            for group in s.groups.previous.iter().chain(&s.previous_pass) {
                let cached = &group.functions[0];
                if cached.rid != rid { continue; }
                // Discard other specializations before replaying source lookups.
                {
                    let registry = m.recursive_methods.borrow();
                    let current = &registry.functions[first];
                    if current.entry != cached.entry || current.kinds != cached.kinds
                        || current.projection != cached.projection || current.environment_inputs != cached.environment_inputs
                    {
                        if group.visits >= MIN_VISITS {
                            m.profile_run.restart_build(rid, "different specialization", 0);
                        }
                        continue;
                    }
                }
                match group.restore(m, first, true, &s.published) {
                    Ok(relocated) => {
                        if group.input.extension.as_ref().is_some_and(|deps| !deps.pending.is_empty()) {
                            *s.decisions.entry("staged_siblings").or_default() += 1;
                        }
                        if group.input.extension.as_ref().is_some_and(|deps| !deps.external.is_empty()) {
                            *s.decisions.entry("rebound_callees").or_default() += 1;
                        }
                        if relocated {
                            *s.decisions.entry("relocated").or_default() += 1;
                            if group.input.first != first {
                                *s.decisions.entry("renumbered_functions").or_default() += 1;
                            }
                        }
                        {
                            let registry = m.recursive_methods.borrow();
                            for (old, new) in group.functions.iter().zip(&registry.functions[first..]) {
                                s.published.0.push((Rc::downgrade(old.body.as_ref().unwrap()), new.id,
                                    Rc::downgrade(new.body.as_ref().unwrap())));
                            }
                        }
                        if group.visits >= MIN_VISITS { m.profile_run.restart_build(rid, "relinked", group.visits); }
                        group.reads.forward(m);
                        s.saved += group.visits;
                        *s.restored.entry(rid).or_default() += group.visits;
                        *s.decisions.entry("restored").or_default() += 1;
                        // Keep the checked group available if a subsequent
                        // constant read suspends the new pass as well.
                        let reads = group.reads.clone();
                        let visits = group.visits;
                        let dependencies = crate::load_hints::inputs::finish();
                        let mut input = self.0.take().unwrap();
                        input.extension = Some(dependencies);
                        s.groups.store(m, input, visits, reads);
                        return true;
                    }
                    Err(reason) => {
                        if group.visits >= MIN_VISITS { m.profile_run.restart_build(rid, reason, 0); }
                        *s.decisions.entry(reason).or_default() += 1;
                    },
                }
            }
            false
        })
    }

    pub(super) fn end(mut self, m: &Machine, visits: u64, complete: bool) {
        let inputs = crate::load_hints::inputs::finish();
        if !complete || !crate::projection_reads::dependencies::stable_dispatch(m) { return; }
        if inputs.opaque {
            SESSION.with_borrow_mut(|s| *s.decisions.entry("opaque_dependency").or_default() += 1);
            return;
        }
        let mut input = self.0.take().unwrap();
        input.extension = Some(inputs);
        SESSION.with_borrow_mut(|s| {
            let reason = s.groups.store(m, input, visits, Reads::recorded(m));
            *s.decisions.entry(reason).or_default() += 1;
        });
    }
}
