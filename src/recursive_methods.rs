//! Source-derived recursive functions. A body is emitted only after its normal
//! and exceptional result domains stop growing. No request observations enter
//! either the signature or the fixed point.
use crate::{
    builtins::Failure,
    expr::{self, Encoding, Expr, Types},
    heap_strings::{self, Slot},
    ids::{ExprId, NodeId},
    instance_projection::{Binding, Projection},
    machine::{Call, Completion, Machine},
    plan::{Node, Plan},
    request_environment::{self, Input},
    runtime_hashes::{Action, Allocation},
    value::Value,
};
use std::{cell::RefCell, collections::{BTreeMap, BTreeSet}, rc::Rc};

mod callback_inputs;
mod cell_demands;
mod dependencies;
pub(crate) mod input_sets;
pub(crate) use callback_inputs::entry_key;
pub(crate) mod partitions;
pub(crate) mod restart;
mod transitions;
pub(crate) mod saved_fields;
mod retry;
mod lexical;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Kind {
    // The owning loop may widen a row after an earlier recursive body
    // was analyzed. The row id alone cannot certify that body's reads.
    TreeCollection(Types, crate::arrays::objects::live::Shape, Option<Rc<crate::arrays::objects::Layout>>,
        Rc<crate::heap_regions::Regions>),
    RuntimeInstance(crate::arrays::objects::live::Shape, Rc<crate::arrays::objects::Layout>, Rc<[(crate::expr::FieldKey, Types)]>),
    Bytes { types: Types, encoding: Encoding },
    ProjectedBytes { types: Types, encoding: Encoding, valid: bool },
    LiteralBytes { encoding: Encoding, bytes: Rc<Vec<u8>> },
    BytesWithRuntimeEncoding { types: Types, valid: bool, non_binary: bool },
    RetaggableBytes(Types),
    // Known ASCII content with the original, possibly aliased encoding header.
    BorrowedText(Rc<Vec<u8>>),
    Int,
    FiniteInt(crate::projection_reads::inputs::Values),
    ProjectedInt { types: Types, low: i64, high: i64 },
    Bool,
    LiteralBool(bool),
    LiteralSymbol(Rc<str>),
    LiteralClass(Rc<str>),
    SavedArgument(u64),
    // Index in the receiver/arguments graph, never a caller allocation ID.
    InstanceArgument(usize),
    ExceptionClass(usize),
    Params,
    Heap(Types, Option<Types>),
    FreshHeap(Types, crate::heap_regions::Regions),
    Exception(crate::native_arguments::Argument),
    ExceptionArray(crate::native_arguments::Argument),
}

impl Kind {
    pub(crate) fn collection(&self) -> bool {
        matches!(self, Self::Params | Self::Heap(..) | Self::FreshHeap(..) | Self::TreeCollection(..))
    }

    pub(crate) fn bytes(&self) -> Option<Types> {
        match self {
            Self::Bytes { types, .. } | Self::ProjectedBytes { types, .. } => Some(*types),
            Self::LiteralBytes { .. } | Self::BorrowedText(_) => Some(Types::BYTES),
            Self::BytesWithRuntimeEncoding { types, .. } | Self::RetaggableBytes(types) => Some(*types),
            _ => None,
        }
    }

    fn accepts_exception_encoding(&self, actual: &Self) -> bool {
        match (self, actual) {
            (Self::Exception(formal), Self::Exception(actual))
            | (Self::ExceptionArray(formal), Self::ExceptionArray(actual)) => {
                formal.alias == actual.alias && formal.status == actual.status
                    && formal.shape.accepts(&actual.shape)
            }
            _ => self == actual,
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Summary {
    pub types: u16,
    pub encoding: Option<Encoding>,
    literal: Option<Rc<Vec<u8>>>,
    constant: Option<Value>,
    exact: crate::native_results::ResultFact,
    returns_receiver: bool,
    writes_receiver: bool,
    writes_lexical_match: bool,
    hash_values: Option<Types>,
    hash_keys: Option<crate::hash_read_facts::Keys>,
    array_values: Option<Types>,
    array_shape: Option<crate::array_facts::Shape>,
    heap_regions: Option<crate::heap_regions::Regions>,
    unknown_collection_result: bool,
    dense_array: bool,
    fresh_string: bool,
    keeps_string_arguments_private: bool,
    normal_causes: Vec<Vec<crate::shared_exceptions::CauseWrite>>,
    pub errors: Vec<Raised>,
    last_error_status: u32,
    errors_by_input: bool,
    throws: crate::native_transfers::Throws,
}

impl Summary {
    pub(crate) fn returns_only_status_zero(&self) -> bool {
        // Several normal exits can carry different cause updates, which
        // still require distinct status codes at the call site.
        self.types != 0 && self.normal_causes.len() == 1
            && self.errors.is_empty() && self.throws.cases().next().is_none()
    }

    // The caller observes (input tag, returned status). Two logical
    // outcomes can use one status when their possible inputs are disjoint
    // and the payload has the same alias. Keep the full rows for analysis.
    // Group only singleton inputs, so first-fit needs exactly the maximum
    // number of outcomes for any one input within each alias group.
    fn share_error_status(&mut self) {
        if self.errors.len() < 2 || self.errors.iter().any(|e| !e.cause_writes.is_empty()) { return; }
        let mut groups = Vec::<(u32, Option<usize>, BTreeSet<u32>)>::new();
        for error in &mut self.errors {
            let Some(tags) = &error.input_tags else { continue };
            if tags.len() != 1 { continue; }
            if let Some((code, _, occupied)) = groups.iter_mut().find(|(_, argument, seen)|
                *argument == error.argument && seen.is_disjoint(tags))
            {
                occupied.extend(tags.iter().copied());
                error.status = *code;
                self.errors_by_input = true;
            } else {
                groups.push((error.status, error.argument, tags.clone()));
            }
        }
    }

    // Share class statuses across methods when this body needs only one
    // result contract for that class. All other contracts stay private.
    fn assign_error_statuses(&mut self, classes: &std::collections::HashMap<String, u32>) {
        self.errors_by_input = false;
        let mut counts = BTreeMap::<Rc<str>, usize>::new();
        for error in &self.errors {
            *counts.entry(error.class.clone()).or_default() += 1;
        }
        let mut next = classes.len() as u32 + 1;
        for error in &mut self.errors {
            error.status = if let Some(&code) = classes.get(error.class.as_ref())
                .filter(|_| counts[&error.class] == 1)
            {
                code
            } else {
                let code = next;
                next += 1;
                code
            };
            self.last_error_status = self.last_error_status.max(error.status);
        }
    }

    pub(crate) fn normal_status(&self, index: usize) -> u32 {
        if index == 0 { 0 } else { self.last_error_status + index as u32 }
    }

    pub(crate) fn status_for_return(&self, writes: &[crate::shared_exceptions::CauseWrite]) -> Option<u32> {
        self.normal_causes.iter().position(|case| case == writes).map(|index| self.normal_status(index))
    }

    fn throws(&self) -> impl Iterator<Item = (u32, &crate::native_transfers::Exit, &crate::native_transfers::Payload)> {
        let first = self.last_error_status + self.normal_causes.len().saturating_sub(1) as u32 + 1;
        self.throws.cases().enumerate().map(move |(index, (tag, payload))| (first + index as u32, tag, payload))
    }

    pub(crate) fn status_for_throw(&self, tag: &crate::native_transfers::Exit) -> Option<u32> {
        self.throws().find_map(|(status, known, _)| (known == tag).then_some(status))
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Raised {
    pub(crate) status: u32,
    pub class: Rc<str>,
    encoding: Option<Encoding>,
    private_message: bool,
    frozen_message: Option<bool>,
    pub(crate) cause: Option<Box<crate::native_arguments::Shape>>,
    pub(crate) cause_writes: Vec<crate::shared_exceptions::CauseWrite>,
    pub(crate) argument: Option<usize>,
    // A cause proven to be an existing argument keeps its alias at callers.
    cause_argument: Option<usize>,
    // Input exception tags which can reach this output. None leaves the
    // outcome available to callers with any input exception.
    input_tags: Option<BTreeSet<u32>>,
}

#[derive(Clone, Debug)]
pub(crate) struct Function {
    pub id: usize,
    incarnation: u64,
    lexical: Option<lexical::Environment>,
    pub rid: u64,
    saved_arrays: crate::symbolic::join::SavedArrays,
    pub receiver: Value,
    receiver_kind: Option<Kind>,
    projection: Option<Projection>,
    pub(crate) environment: bool,
    source_arity: usize,
    environment_inputs: Vec<Input>,
    environment_used: std::collections::BTreeSet<Rc<str>>,
    assignment: Option<crate::assignment_prefix::Prefix>,
    string_producer: bool,
    value_producer: bool,
    transfer_targets: crate::native_transfers::Targets,
    pub entry: Option<String>,
    kinds: Vec<Kind>,
    active_exception: Option<usize>,
    distinct_exception_roots: bool,
    ambient_independent: bool,
    excluded_objects: im_rc::HashSet<Value>,
    snapshot_reads: crate::state::snapshot::Reads,
    pub parameters: Vec<ExprId>,
    pub arguments: Vec<Value>,
    pub trace: Value,
    pub summary: Summary,
    returns_by_input: std::cell::OnceCell<Option<Rc<partitions::Returns>>>,
    pub body: Option<Rc<Plan>>,
    pub(crate) body_entry_expression: Option<usize>,
    pub(crate) private_string_parameters: BTreeSet<usize>,
    cell_demands: cell_demands::Demands,
    pub(crate) cell_writes: Option<crate::argument_writes::Writes>,
    pub(crate) array_writes: Option<crate::argument_writes::Writes>,
    pub(crate) hash_writes: Option<crate::argument_writes::Writes>,
    pub(crate) hash_insertions: Option<crate::hash_read_facts::Insertions>,
    postconditions: crate::native_postconditions::Writes,
    binding_postconditions: crate::binding_postconditions::Summary,
    // All writes of the sole forwarded exception share one tag parameter.
    // Its value is supplied at the call site, never part of the signature.
    store_tag: Option<ExprId>,
    forwarded_stores: BTreeSet<Rc<str>>,
    pub(crate) proof: Option<crate::native_admission::Proof>,
    pub passes: usize,
    pub visits: u64,
}

#[derive(Clone, Debug, Default)]
pub(crate) struct Registry {
    pub functions: Vec<Function>,
    pub(crate) input_samples: input_sets::Samples,
    pub(crate) branch_forks: u64,
    pub(crate) body_analyses: u64,
    pub(crate) loop_demands: crate::source_while::Demands,
    pub visits: u64,
    pub budget: u64,
    // Monotone evidence across the whole solve, including unsuccessful probes.
    pub(crate) value_producer_observations: u64,
    solving: bool,
    rejected_projections: Vec<RejectedProjection>,
    pub(crate) rack_rejections: std::collections::BTreeMap<String, usize>,
    pub(crate) reuse: ReuseStats,
    next_incarnation: u64,
    retries: Vec<retry::Scope>,
}

impl Registry {
    pub(crate) fn independent_of_value_producers_since(&self, observations: u64) -> bool {
        self.value_producer_observations == observations && !self.functions.iter().any(|f| f.value_producer)
    }
}

#[derive(Clone, Debug, Default, serde::Serialize)]
pub(crate) struct RetryStats {
    pub(crate) hits: u64,
    pub(crate) later_hits: u64,
    pub(crate) recorded_visits: u64,
    pub(crate) misses: BTreeMap<&'static str, u64>,
}

#[derive(Clone, Debug, Default, serde::Serialize)]
pub(crate) struct ReuseStats {
    hits: u64,
    restart_hits: u64,
    transition_hits: u64,
    transition_visits: u64,
    #[serde(skip)]
    pub(crate) retry: RetryStats,
    restart_groups_stored: u64,
    pub(crate) restored_group_visits: u64,
    restart_misses: BTreeMap<&'static str, u64>,
    invalidations: u64,
    changed_summaries: u64,
    dependency_edges: u64,
    instruction_visits_saved: u64,
}

// Plans require matching arena and function IDs. A discarded recursive
// iteration can instead reuse just the summary and its heap effects.
#[derive(Debug, Default)]
pub(crate) struct RestartCache {
    pub(crate) declined_outlines: BTreeSet<crate::return_region::DeclinedOutline>,
    pub(crate) outline_work: BTreeMap<(crate::return_region::DeclinedOutline, &'static str), u64>,
    // An optional field projection cannot export changes to borrowed Strings.
    // Retain the decision to try the inline path; it still analyzes the source.
    declined_borrowed_writes: BTreeSet<BorrowedWriteSite>,
    entry: Option<RestartEntry>,
    groups: restart::Cache,
    transitions: transitions::Cache,
    pub(crate) observed_exception_arguments: ExceptionGroups,
}

impl RestartCache {
    pub(crate) fn change_headers(&mut self) {
        self.entry = None;
        self.declined_outlines.clear();
        self.outline_work.clear();
        self.declined_borrowed_writes.clear();
        self.observed_exception_arguments.clear();
    }

    pub(crate) fn advance_pass(&mut self, profile: &crate::analysis_profile::Run) {
        self.groups.advance(profile);
        self.transitions.advance();
    }

    pub(crate) fn has_completed_groups(&self) -> bool {
        self.groups.has_completed_groups()
    }
}

#[derive(Debug, PartialEq, Eq, PartialOrd, Ord)]
struct BorrowedWriteSite {
    record: u64,
    owner: String,
    arity: usize,
    nested_arrays: bool,
    writes: bool,
    retags: bool,
    pin_copies: bool,
    freeze: bool,
}

impl BorrowedWriteSite {
    fn new(m: &Machine, record: u64, projection: &Projection, arity: usize) -> Self {
        let arena = m.expressions.borrow();
        Self {
            record, owner: projection.class.clone(), arity, nested_arrays: m.nested_array_domain(),
            writes: arena.shared_string_writes, retags: arena.shared_string_retags, pin_copies: arena.pin_string_copies,
            freeze: arena.shared_collection_freeze,
        }
    }
}

#[derive(Debug)]
struct RestartEntry {
    world: Rc<serde_json::Value>,
    record: u64,
    entry: Option<String>,
    receiver: Value,
    kinds: Vec<Kind>,
    excluded_objects: im_rc::HashSet<Value>,
    transfer_targets: crate::native_transfers::Targets,
    limits: (u64, usize),
    nested_arrays: bool,
    heap: heap_strings::Facts,
    discovered: BTreeMap<u64, bool>,
    before: expr::Expressions,
    after: expr::Expressions,
    functions: Vec<Function>,
    visits: u64,
    byte_sharing_used: bool,
}

const MAX_RESTART_INPUT_EXPRESSIONS: usize = 256;
const MAX_RESTART_OUTPUT_EXPRESSIONS: usize = 1024;

impl RestartEntry {
    fn begin(caller: &Machine) -> Option<Self> {
        let registry = caller.recursive_methods.borrow();
        let [function] = registry.functions.as_slice() else { return None };
        let arena = caller.expressions.borrow();
        if registry.solving || registry.visits != 0 || !caller.world.dispatch_unchanged() || !function.saved_arrays.is_empty()
            || arena.nodes.len() > MAX_RESTART_INPUT_EXPRESSIONS
            || function.lexical.is_some() || function.environment || function.projection.is_some()
            || function.string_producer || function.value_producer || function.assignment.is_some()
            || function.receiver_kind.is_some() || function.active_exception.is_some()
            || !function.ambient_independent || function.kinds.iter().any(|kind| matches!(kind, Kind::Exception(_)))
            || caller.native_admission.borrow().revision != 0
        {
            return None;
        }
        Some(Self {
            world: caller.world.snapshot.clone(),
            record: function.rid,
            entry: function.entry.clone(),
            receiver: function.receiver.clone(),
            kinds: function.kinds.clone(),
            excluded_objects: function.excluded_objects.clone(),
            transfer_targets: function.transfer_targets.clone(),
            limits: (caller.node_budget, caller.branch_budget),
            nested_arrays: caller.nested_shared_arrays,
            heap: caller.heap_strings.borrow().clone(),
            discovered: BTreeMap::new(),
            before: arena.clone(),
            after: expr::Expressions::default(),
            functions: Vec::new(),
            visits: 0,
            byte_sharing_used: false,
        })
    }

    fn restore(&self, caller: &Machine) -> bool {
        if !Rc::ptr_eq(&self.world, &caller.world.snapshot) || !caller.world.dispatch_unchanged()
            || self.limits != (caller.node_budget, caller.branch_budget)
            || self.nested_arrays != caller.nested_shared_arrays
            || caller.native_admission.borrow().revision != 0
            || self.heap != *caller.heap_strings.borrow()
            || self.discovered.iter().any(|(rid, found)| caller.discovered_native_methods.contains(rid) != *found)
        {
            return false;
        }
        let mut registry = caller.recursive_methods.borrow_mut();
        let [function] = registry.functions.as_slice() else { return false };
        if registry.solving || registry.visits != 0 || !registry.rejected_projections.is_empty()
            || function.rid != self.record
            || !matches!(function.receiver, Value::Saved(_) | Value::Class(_))
            || function.active_exception.is_some() || !function.ambient_independent
            || function.lexical.is_some() || function.environment || function.projection.is_some()
            || function.string_producer || function.value_producer || function.assignment.is_some() || function.receiver_kind.is_some()
            || self.entry != function.entry || self.receiver != function.receiver
            || self.kinds != function.kinds || self.excluded_objects != function.excluded_objects || !function.saved_arrays.is_empty()
            || self.transfer_targets != function.transfer_targets
            || self.before != *caller.expressions.borrow()
        {
            return false;
        }
        let mut functions = self.functions.clone();
        for function in &mut functions {
            let plan = function.body.as_ref().expect("cached completed body");
            let mut plan = plan.as_ref().clone();
            plan.expressions = caller.expressions.clone();
            let plan = crate::sealed_body::publish(plan);
            let Some(record) = caller.records.get(&function.rid) else { return false };
            function.proof = Some(crate::native_admission::Proof::new(&plan, record.clone()));
            function.body = Some(plan);
        }
        if !(0..functions.len()).all(|id|
            crate::native_admission::proven(id, &caller.records, &functions, false))
        {
            return false;
        }
        *caller.expressions.borrow_mut() = self.after.clone();
        registry.next_incarnation = functions.iter().map(|f| f.incarnation).max().unwrap_or_default() + 1;
        registry.functions = functions;
        registry.reuse.restart_hits += 1;
        registry.reuse.instruction_visits_saved += self.visits;
        caller.native_admission.borrow_mut().recursive_byte_sharing_used |= self.byte_sharing_used;
        true
    }

    fn finish(mut self, caller: &Machine, discovered: BTreeMap<u64, bool>) -> Option<Self> {
        let registry = caller.recursive_methods.borrow();
        let arena = caller.expressions.borrow();
        if self.heap != *caller.heap_strings.borrow() || caller.native_admission.borrow().revision != 0
            || arena.nodes.len() > MAX_RESTART_OUTPUT_EXPRESSIONS || !registry.rejected_projections.is_empty()
            || !registry.rack_rejections.is_empty()
            || registry.functions.iter().any(|f| f.environment || f.projection.is_some()
                || f.string_producer || f.value_producer || f.assignment.is_some()
                || f.body.is_none() || f.kinds.iter().any(|kind| matches!(kind, Kind::Exception(_)))
                || f.body.as_ref().is_some_and(|body| body.nodes.len() > MAX_RESTART_OUTPUT_EXPRESSIONS))
            || !(0..registry.functions.len()).all(|id|
                crate::native_admission::proven(id, &caller.records, &registry.functions, false))
        {
            return None;
        }
        self.after = arena.clone();
        self.discovered = discovered;
        self.visits = registry.visits;
        self.byte_sharing_used = caller.native_admission.borrow().recursive_byte_sharing_used;
        self.functions = registry.functions.clone();
        // The cached plans own disjoint read-only expression storage and do
        // not retain the source pass's live arena.
        let saved = Rc::new(RefCell::new(expr::Expressions::default()));
        for function in &mut self.functions {
            let mut plan = function.body.as_ref()?.as_ref().clone();
            plan.expressions = saved.clone();
            function.body = Some(crate::sealed_body::publish(plan));
            function.proof = None;
        }
        Some(self)
    }
}

pub(crate) fn native_reuse_enabled() -> bool {
    !std::env::var("CHIBURU_STATIC_NATIVE_REUSE")
        .is_ok_and(|value| matches!(value.to_ascii_lowercase().as_str(), "0" | "false" | "no"))
}

fn discovered(m: &Machine, record: u64) -> bool {
    let selected = m.discovered_native_methods.contains(&record);
    if let Some(reads) = &m.restart_reads {
        reads.borrow_mut().insert(record, selected);
    }
    selected
}

pub(crate) fn observe_restart_admission(m: &Machine, record: u64) {
    if let Some(reads) = &m.restart_admission_reads {
        reads.borrow_mut().insert(record);
    }
}

// Bindings and store obligations are also part of the answer seen by a
// provisional caller, even if the return type itself did not change.
#[derive(Clone, Debug, PartialEq, Eq)]
struct ObservedResult {
    summary: Summary,
    environment: BTreeSet<Rc<str>>,
    stores: BTreeSet<Rc<str>>,
    cells: cell_demands::Demands,
}

impl ObservedResult {
    fn of(f: &Function) -> Self {
        Self {
            summary: f.summary.clone(), environment: f.environment_used.clone(),
            stores: f.forwarded_stores.clone(),
            cells: f.cell_demands.snapshot(),
        }
    }

    fn matches(&self, f: &Function) -> bool {
        self.summary == f.summary && self.environment == f.environment_used
            && self.stores == f.forwarded_stores
            && self.cells == f.cell_demands
    }
}

// Only provisional bodies in this solve are reused. Completed bodies, proofs,
// and their expression arena already share the lifetime of the registry.
#[derive(Clone, Debug, Default)]
pub(crate) struct BodyReads {
    published_call: bool,
    projected_inline: bool,
    writes: Option<BTreeSet<Slot>>,
    pending: BTreeMap<usize, ObservedResult>,
    heap: BTreeMap<heap_strings::Query, heap_strings::Answer>,
    unstable: bool,
}

impl BodyReads {
    pub(crate) fn note_store(&mut self, slot: Slot) {
        if let Some(writes) = &mut self.writes { writes.insert(slot); }
    }

    pub(crate) fn note_heap(&mut self, query: heap_strings::Query, answer: heap_strings::Answer) {
        self.unstable |= *self.heap.entry(query).or_insert(answer) != answer;
    }

    fn note(&mut self, id: usize, function: &Function) {
        let old = self.pending.entry(id).or_insert_with(|| ObservedResult::of(function));
        self.unstable |= !old.matches(function);
    }

    fn valid(&self, registry: &Registry) -> bool {
        !self.unstable && self.pending.iter().all(|(&id, value)| {
            registry.functions.get(id).is_some_and(|function| {
                function.body.is_none() && value.matches(function)
            })
        })
    }
}

struct PendingBody {
    plan: Plan,
    entry_expression: usize,
    reuse: Option<BodyConditions>,
}

impl PendingBody {
    // Account only after the round has finished. A reader scheduled late
    // by an earlier callee still runs in that same round.
    fn count_skips(&self, caller: &Machine, registry: &mut Registry, id: usize, through: usize) {
        let function = &registry.functions[id];
        let count = (through - function.passes) as u64;
        registry.reuse.hits += count;
        registry.reuse.instruction_visits_saved += count * self.plan.instruction_visits;
        if caller.profile_run.methods.is_some() {
            for _ in 0..count {
                caller.profile_shortcut(function.rid, "native fixed point cache hit");
            }
        }
    }
}

struct BodyConditions {
    reads: BodyReads,
    prefix_end: ExprId,
    prefix: expr::PrefixFacts,
    heap: heap_strings::Facts,
    admission: u64,
    rejected: usize,
    functions: Vec<BodyStamp>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct BodyStamp {
    incarnation: u64,
    published: bool,
}

impl BodyStamp {
    fn of(function: &Function) -> Self {
        Self {
            incarnation: function.incarnation,
            published: function.body.is_some(),
        }
    }
}

impl BodyConditions {
    fn snapshot(caller: &Machine) -> Self {
        let arena = caller.expressions.borrow();
        let registry = caller.recursive_methods.borrow();
        let prefix_end = ExprId(arena.nodes.len() as u32);
        Self {
            reads: BodyReads::default(),
            prefix_end,
            prefix: arena.prefix_facts(prefix_end),
            heap: caller.heap_strings.borrow().clone(),
            admission: caller.native_admission.borrow().revision,
            rejected: registry.rejected_projections.len(),
            functions: registry.functions.iter().map(BodyStamp::of).collect(),
        }
    }

    fn invalidation(&self, caller: &Machine, registry: &Registry) -> Option<&'static str> {
        if !self.reads.valid(registry) { return Some("native: callee summary changed"); }
        if !self.functions.iter().copied().eq(
            registry.functions.iter().take(self.functions.len()).map(BodyStamp::of),
        ) { return Some("native: function identity changed"); }
        if self.rejected != registry.rejected_projections.len() { return Some("native: rejected projections changed"); }
        if self.admission != caller.native_admission.borrow().revision { return Some("native: admission revision changed"); }
        let current = caller.heap_strings.borrow();
        if !current.includes(&self.heap) {
            return Some("native: heap facts changed");
        }
        (self.prefix != caller.expressions.borrow().prefix_facts(self.prefix_end))
            .then_some("native: expression facts changed")
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct RejectedProjection {
    record: u64,
    saved_arrays: crate::symbolic::join::SavedArrays,
    entry: Option<String>,
    projection: Option<Projection>,
    environment_receiver: Option<Value>,
    environment: bool,
    source_arity: usize,
    environment_inputs: Vec<Input>,
    assignment: Option<crate::assignment_prefix::Prefix>,
    string_producer: bool,
    value_producer: bool,
    transfer_targets: crate::native_transfers::Targets,
    arguments: Vec<Kind>,
    active_exception: Option<usize>,
    distinct_exception_roots: bool,
    ambient_independent: bool,
    excluded_objects: im_rc::HashSet<Value>,
}

impl Function {
    // The projected receiver has no implicit writeback. Any new storage
    // required at the call must be visible as a checked argument.
    pub(crate) fn projected_tree_inputs(&self, args: &[Value], allocations: &[Allocation]) -> bool {
        if self.projection.is_none() || self.kinds.len() != args.len()
            || !self.kinds.iter().any(|kind| matches!(kind, Kind::TreeCollection(..))) { return false; }
        allocations.iter().all(|allocation| {
            let (event, tree) = match allocation {
                Allocation::Array { event, items, frozen: false } if items.is_empty() => (*event, true),
                Allocation::Binding { event, .. } => (*event, false),
                _ => return false,
            };
            self.kinds.iter().zip(args).any(|(kind, value)| {
                matches!(value, Value::Dynamic { id, .. } if id.0 == event)
                    && (!tree || matches!(kind, Kind::TreeCollection(Types::ARRAY, ..)))
            })
        })
    }

    // Projected recursion cannot assume one exact object on every
    // return. A Symbol has a runtime value and can share the result
    // channel with nil, including a status returned by catch.
    pub(crate) fn opaque_return(&self, value: &Value) -> bool {
        crate::native_results::opaque(value)
            && !(self.projection.is_some() && !self.environment && matches!(value, Value::Symbol(_)))
    }

    pub(crate) fn whole_source(&self, record: u64) -> bool {
        self.rid == record && self.assignment.is_none()
    }

    pub(crate) fn projected_object_inputs(&self) -> bool {
        self.environment && self.projection.as_ref().is_some_and(|p| p.object_inputs)
    }

    pub(crate) fn stores_captured_arrays(&self) -> bool {
        self.lexical.as_ref().is_some_and(lexical::Environment::stores_arrays)
    }

    pub(crate) fn shares_receiver_fields(&self) -> bool {
        self.environment && self.projection.as_ref().is_some_and(|p| p.field.is_none())
    }

    pub(crate) fn byte_arguments(&self) -> impl Iterator<Item = crate::native_byte_facts::Argument> + '_ {
        self.kinds.iter().enumerate().filter_map(|(index, kind)| {
            crate::native_byte_facts::Argument::bytes(self.id, index, kind.bytes()?)
        })
    }

    pub(crate) fn report(&self, classes: &crate::runtime_classes::RuntimeClasses) -> serde_json::Value {
        let mut report = serde_json::json!({"id": self.id, "record": self.rid, "entry": self.entry,
            "arguments": self.kinds.iter().map(|kind| match kind {
                Kind::Bytes { types: Types::BYTES, .. } => "bytes",
                Kind::Bytes { types: Types::NIL, .. } => "nil",
                Kind::Bytes { .. } => "optional_bytes",
                Kind::FiniteInt(_) => "finite_integer",
                Kind::Int | Kind::ProjectedInt { .. } => "bounded_integer",
                Kind::ProjectedBytes { .. } => "projected_bytes",
                Kind::LiteralBytes { .. } => "literal_bytes",
                Kind::BorrowedText(_) => "borrowed_text",
                Kind::BytesWithRuntimeEncoding { .. } => "bytes_with_runtime_encoding",
                Kind::RetaggableBytes(_) => "retaggable_string",
                Kind::Bool | Kind::LiteralBool(_) => "boolean", Kind::Params => "shared_params",
                Kind::LiteralSymbol(_) => "literal_symbol",
                Kind::LiteralClass(_) => "literal_class",
                Kind::SavedArgument(_) => "saved_argument",
                Kind::RuntimeInstance(..) => "runtime_instance",
                Kind::InstanceArgument(_) => "instance_argument",
                Kind::ExceptionClass(_) => "exception_class",
                Kind::Heap(..) | Kind::FreshHeap(..) | Kind::TreeCollection(..) => "shared_heap",
                Kind::Exception(_) => "shared_exception",
                Kind::ExceptionArray(_) => "exception_array",
            }).collect::<Vec<_>>(),
            "receiver": self.receiver_kind.as_ref().map(|_| classes.class(&self.receiver)),
            "fixed_point_passes": self.passes, "instruction_visits": self.visits,
            "return_types": self.summary.types,
            "exceptions": self.summary.errors.iter().map(|error| &error.class).collect::<Vec<_>>(),
            "stable": self.body.is_some()});
        if let Some(index) = self.kinds.iter().position(|kind| matches!(kind,
            Kind::Exception(arg) | Kind::ExceptionArray(arg) if arg.shape.depends_on_caller()))
        {
            report["forwarded_exception_cause"] = index.into();
        }
        if self.summary.errors_by_input {
            report["exception_statuses"] = self.summary.errors.iter().map(|e| e.status).collect::<BTreeSet<_>>().len().into();
        }
        if !self.forwarded_stores.is_empty() {
            report["forwarded_exception_stores"] = serde_json::json!(self.forwarded_stores);
        }
        for kind in &self.kinds {
            if let Kind::ExceptionArray(crate::native_arguments::Argument {
                shape: crate::native_arguments::Shape::Alternatives(cases), ..
            }) = kind {
                report["input_partitions"] = cases.len().into();
            }
        }
        if let Some(Some(result)) = self.returns_by_input.get() {
            report["return_partitions"] = serde_json::json!(&result.rows);
        }
        if let Some(result) = self.summary.exact.description() {
            report["exact_result"] = result.into();
        }
        let writes = self.postconditions.report(self.receiver_kind.is_some(), classes);
        if !writes.is_empty() {
            report["normal_hash_writes"] = serde_json::json!(writes);
        }
        if let Some(projection) = &self.projection {
            report["instance_projection"] = serde_json::json!({
                "class": projection.class,
                "reads": projection.graph.fields().collect::<Vec<_>>(),
                "write": projection.field,
            });
            if !projection.graph.parameters.is_empty() {
                report["instance_projection"]["field_parameters"] = projection.graph.parameters.len().into();
            }
        }
        if self.environment {
            report["source_environment"] = true.into();
            let keys: Vec<_> = self.environment_inputs.iter()
                .filter(|input| !matches!(input, Input::Presence(_))).map(Input::key).collect();
            report["environment_dependencies"] = serde_json::json!(keys);
            let shared: Vec<_> = self.environment_inputs.iter()
                .filter(|input| matches!(input, Input::Cell(..) | Input::ExceptionSlot(..))).map(Input::key).collect();
            if !shared.is_empty() {
                report["environment_cells"] = serde_json::json!(shared);
            }
        }
        if let Some(prefix) = self.assignment {
            report["assignment_continuation"] = serde_json::json!(prefix.end);
        }
        if self.string_producer {
            report["source_string_producer"] = serde_json::json!(true);
        }
        if self.value_producer {
            report["source_value_producer"] = serde_json::json!(true);
        }
        let throws: Vec<_> = self.summary.throws().map(|(_, tag, _)| tag).collect();
        if !throws.is_empty() {
            report["throws"] = serde_json::json!(throws);
        }
        report
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Frame {
    pub function: usize,
    pub(crate) cell_demands: cell_demands::Demands,
    pub receiver: Option<Value>,
    pub arguments: Vec<Value>,
    pub distinct_exception_roots: bool,
    pub trace: Value,
    pub(crate) first_local: u64,
    pub(crate) first_expression: usize,
    exception_arrays: Vec<(Value, Value)>,
    pub(crate) projection: Option<(crate::projection_reads::Formal, Projection)>,
    pub(crate) environment: bool,
    pub(crate) tree_learning: Option<crate::arrays::objects::tree::Discovery>,
    pub(crate) environment_learning: Option<Rc<RefCell<request_environment::DemandBatch>>>,
    pub(crate) string_producer: bool,
    pub(crate) value_producer: bool,
    pub(crate) transfer_targets: crate::native_transfers::Targets,
    pub(crate) assignment: Option<(crate::assignment_prefix::Prefix, Value)>,
}

impl Frame {
    pub(crate) fn batch_reads(
        &self, reader: &crate::machine::Activation, pc: usize, demand: &mut crate::projection_reads::Demand,
    ) {
        if demand.argument.is_some() || demand.writable || demand.path.len() != 1 { return; }
        let Some((formal, projection)) = &self.projection else { return };
        let Some(saved) = &projection.graph.saved else { return };
        if !formal.owns(demand) || !formal.is_root(&reader.receiver) { return; }
        demand.reader = Some((reader.record.id, pc));
        demand.following = crate::projection_reads::following(reader, pc).into_iter()
            .filter(|key| !saved.synthetic_read(key)).map(|key| vec![key]).collect();
    }
}

pub(crate) struct Invocation {
    pub reload: Vec<(u64, usize, Value, request_environment::Domain)>,
    pub action: Option<Action>,
    pub result: Option<Value>,
    pub first_normal_status: Option<Value>,
    pub errors: Vec<(Value, Value, Vec<(Value, Value)>)>,
    pub throws: Vec<(Value, Value)>,
    pub normal_causes: Vec<(Option<Value>, Vec<(Value, Value)>)>,
    pub normal_binding_writes: Vec<(Value, crate::binding_postconditions::Stored)>,
    pub normal_hash_writes: Vec<(Value, crate::native_postconditions::Key, Types)>,
    pub binding: Option<Binding>,
    pub assignment: Option<crate::assignment_prefix::Prefix>,
}

#[derive(Clone)]
struct EnvironmentCall {
    inputs: Vec<Input>,
    arguments: Vec<(Kind, Value)>,
    seeds: Vec<(usize, Rc<str>, Value, request_environment::Domain)>,
}

pub(crate) type ExceptionGroups = BTreeMap<u64, Vec<ExceptionArgumentSharing>>;

#[derive(Clone, Debug, PartialEq, Eq)]
struct ExceptionProjection {
    projection: Projection,
    environment_inputs: Vec<Input>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ExceptionArgumentSharing {
    index: usize,
    other: Vec<Kind>,
    context: ExceptionProjection,
    cases: BTreeSet<crate::exception_union::ArgumentCase>,
}

impl ExceptionArgumentSharing {
    fn same_context(&self, other: &Self) -> bool {
        self.index == other.index && self.other == other.other && self.context == other.context
    }
}

pub(crate) fn remember_exception_arguments(known: &mut ExceptionGroups, observed: ExceptionGroups) {
    for (record, groups) in observed {
        let existing = known.entry(record).or_default();
        for group in groups {
            if let Some(prior) = existing.iter_mut().find(|prior| prior.same_context(&group)) {
                if prior.cases.union(&group.cases).count() <= 16 {
                    prior.cases.extend(group.cases);
                }
            } else {
                existing.push(group);
            }
        }
    }
}

fn exception_argument_sharing(before: &Function, after: &Function) -> Option<ExceptionArgumentSharing> {
    use crate::exception_union::ArgumentCase;
    let mut differences = before.kinds.iter().zip(&after.kinds).enumerate()
        .filter(|(_, (left, right))| left != right);
    let (index, (Kind::Exception(left), Kind::Exception(right))) = differences.next()? else { return None };
    if differences.next().is_some() || index >= before.source_arity
        || left.alias != 0 || right.alias != 0
        || before.kinds.iter().filter(|kind| matches!(kind, Kind::Exception(_) | Kind::ExceptionArray(_))).count() != 1
    {
        return None;
    }
    // Only concrete exceptions with the same projection can share a domain.
    let cases = [ArgumentCase::from_concrete(&left.shape, 0)?, ArgumentCase::from_concrete(&right.shape, 0)?]
        .into_iter().collect();
    let mut other = before.kinds.clone();
    other.remove(index);
    let context = ExceptionProjection {
        projection: before.projection.clone()?,
        environment_inputs: before.environment_inputs.clone(),
    };
    Some(ExceptionArgumentSharing { index, other, context, cases })
}

pub(crate) fn observed_exception_arguments(registry: &Registry) -> ExceptionGroups {
    let functions = &registry.functions;
    let mut sharing = ExceptionGroups::new();
    let mut by_record = BTreeMap::<u64, Vec<_>>::new();
    for function in functions.iter().filter(|f| f.environment && f.projection.is_some() && f.body.is_some()) {
        if !function.kinds.iter().any(|kind| matches!(kind,
            Kind::Exception(crate::native_arguments::Argument { shape: crate::native_arguments::Shape::Concrete { .. }, .. })
        )) {
            continue;
        }
        by_record.entry(function.rid).or_default().push(function);
    }
    for narrow in functions.iter().filter(|f| f.environment && f.projection.is_some() && f.body.is_some()) {
        let Some(projected) = by_record.get(&narrow.rid) else { continue };
        for wide in projected.iter().copied().filter(|wide| wide.id != narrow.id) {
            if wide.entry != narrow.entry || wide.projection != narrow.projection
                || wide.environment_inputs != narrow.environment_inputs
                || wide.source_arity != narrow.source_arity || wide.kinds.len() != narrow.kinds.len()
                || wide.receiver_kind != narrow.receiver_kind || wide.active_exception != narrow.active_exception
                || wide.distinct_exception_roots != narrow.distinct_exception_roots
                || wide.ambient_independent != narrow.ambient_independent || wide.transfer_targets != narrow.transfer_targets
                || !narrow.excluded_objects.is_subset(&wide.excluded_objects)
            {
                continue;
            }
            if let Some(group) = exception_argument_sharing(narrow, wide) {
                let groups = sharing.entry(narrow.rid).or_default();
                if let Some(existing) = groups.iter_mut().find(|existing| existing.same_context(&group)) {
                    existing.cases.extend(group.cases);
                } else {
                    groups.push(group);
                }
            }
        }
    }
    sharing.retain(|_, groups| {
        groups.retain(|group| (2..=16).contains(&group.cases.len()));
        !groups.is_empty()
    });
    sharing
}

fn share_exception_argument(
    groups: &[ExceptionArgumentSharing], projection: &Projection, inputs: &[Input],
    kinds: &mut [Kind], statuses: &mut Vec<Value>,
) -> bool {
    for group in groups {
        let Some(Kind::Exception(argument)) = kinds.get(group.index) else { continue };
        if argument.alias != 0 || &group.context.projection != projection || group.context.environment_inputs != inputs
            || !kinds.iter().take(group.index).chain(&kinds[group.index + 1..]).eq(&group.other)
        {
            continue;
        }
        let Some(actual) = crate::exception_union::ArgumentCase::from_concrete(&argument.shape, 0) else { continue };
        let Some(index) = group.cases.iter().position(|case| *case == actual) else { continue };
        let tag = Value::int(index as i64 + 1);
        let slot = if let Some(slot) = argument.status {
            statuses[slot] = tag;
            slot
        } else {
            statuses.push(tag);
            statuses.len() - 1
        };
        let cases = group.cases.iter().enumerate().map(|(index, case)|
            case.with_code(index as u32 + 1)).collect();
        let Kind::Exception(argument) = &mut kinds[group.index] else { unreachable!() };
        argument.shape = crate::native_arguments::Shape::Alternatives(cases);
        argument.status = Some(slot);
        return true;
    }
    false
}

pub(crate) fn note_environment(m: &Machine, key: &[u8]) {
    let Some(frame) = &m.native_frame else { return };
    let mut registry = m.recursive_methods.borrow_mut();
    let function = &mut registry.functions[frame.function];
    if let Some(input) = function.environment_inputs.iter().find(|input| input.key().as_bytes() == key) {
        function.environment_used.insert(input.key().into());
    }
}

/// Only the original formal can use the caller's tag. A new exception
/// wrapping the same cause has a different layout and needs its own proof.
pub(crate) fn exception_store_tag(m: &Machine, key: &[u8], value: &Value) -> Result<Value, Failure> {
    let frame = m.native_frame.as_ref().ok_or("exception store outside a native call")?;
    let mut registry = m.recursive_methods.borrow_mut();
    let function = &mut registry.functions[frame.function];
    let id = function.store_tag.ok_or("missing exception tag parameter")?;
    if !matches!(value, Value::Error { cause, .. } if crate::native_arguments::caller_cause(cause))
        || !function.arguments[..function.source_arity].contains(value)
    {
        return Err("exception store needs the unmodified exception argument".into());
    }
    let key = std::str::from_utf8(key).map_err(|_| "exception binding key is not UTF-8")?;
    function.forwarded_stores.insert(key.into());
    Ok(Value::Dynamic { id, types: Types::INT })
}

fn header_kind(m: &Machine, value: &Value) -> Option<Kind> {
    string_kind(m, value, false)
}

fn string_kind(m: &Machine, value: &Value, runtime_encoding: bool) -> Option<Kind> {
    let types = expr::types(value).filter(|types| types.subset(Types::OPTIONAL_BYTES))?;
    let arena = m.expressions.borrow();
    if crate::return_region::frozen_result(&arena, value, &m.state) {
        return None;
    }
    let valid = arena.known_valid(value);
    match if types == Types::NIL { Some(Encoding::Utf8) } else { arena.encoding(value) } {
        Some(encoding) => Some(Kind::ProjectedBytes { types, encoding, valid }),
        None if runtime_encoding || arena.shared_string_retags => Some(Kind::BytesWithRuntimeEncoding {
            types, valid, non_binary: false,
        }),
        None => None,
    }
}

fn presence_kind(present: &Value) -> Kind {
    match present {
        Value::Bool(value) => Kind::LiteralBool(*value),
        _ => Kind::Bool,
    }
}

fn independent(m: &Machine, call: &Call) -> bool {
    crate::control_context::active(&m.stack) == Value::Nil && independent_source(m, call)
}

fn independent_source(m: &Machine, call: &Call) -> bool {
    call.block == Value::Nil
        && call.closure == Value::Nil
        && call.keywords.is_empty()
        && (matches!(call.receiver, Value::Saved(_) | Value::Class(_))
            || crate::runtime_hashes::native_receiver(m, &call.receiver).is_some())
        && call.entry.as_deref().is_some_and(|entry| {
            m.world.snapshot["core_methods"][entry].as_u64() != Some(call.rid)
        })
}

fn direct_self_call(m: &Machine, call: &Call) -> bool {
    let Some((_, name)) = call.entry.as_deref().and_then(|entry| entry.rsplit_once('#')) else {
        return false;
    };
    matches!(call.receiver, Value::Saved(_) | Value::Class(_)) && m.records.get(&call.rid).is_some_and(|r| {
        r.instructions.iter().any(|ins| {
            matches!(
                ins.op,
                crate::opcode::Opcode::SendSelf | crate::opcode::Opcode::SendSelfZero
            ) && ins
                .args
                .get(1)
                .and_then(|index| r.symbols.get(*index as usize))
                .is_some_and(|s| s == name)
        })
    })
}

// An iterator splits the analysis stacks of the method and its block.
// If a block calls the enclosing method on self, try the projected entry
// on a represented row before visiting the other branches of the method.
// The bytecode name is only a scheduling hint. Receiver reads, rewritten
// calls, exceptions and writes still have to satisfy the normal proof.
fn recursive_block_call(m: &Machine, call: &Call) -> bool {
    use crate::opcode::Opcode;
    // In a projected solve a complete native proof is already required.
    // At an ordinary call site keep the inline traversal of exact inputs.
    if call.closure != Value::Nil || m.native_frame.as_ref().is_none_or(|frame| frame.projection.is_none())
        || m.source_loop.is_none()
    {
        return false;
    }
    let Some((_, name)) = call.entry.as_deref().and_then(|s| s.rsplit_once('#')) else { return false };
    let Some(record) = m.records.get(&call.rid) else { return false };
    record.instructions.iter().filter(|ins| ins.op == Opcode::Block).any(|ins| {
        let Some(child) = ins.args.get(1).and_then(|&i| record.children.get(i as usize))
            .and_then(|id| m.records.get(id)) else { return false };
        child.instructions.iter().any(|ins| ins.op == Opcode::SendSelf
            && ins.args.get(1).and_then(|&i| child.symbols.get(i as usize)).is_some_and(|s| s == name))
    })
}

/// Detect a source cycle when its next call depends on a runtime value. Loop
/// callbacks have separate analysis stacks, so their suspended callers also count.
fn discover(m: &Machine, call: &Call) -> bool {
    if !call.args.iter().any(|v| matches!(v, Value::Dynamic { .. })
        || crate::native_arguments::exception(v)
        || crate::runtime_hashes::native_receiver(m, v).is_some_and(|(_, represented)| represented))
    {
        return false;
    }
    m.suspended_methods.iter().any(|(rid, owner)| {
        *rid == call.rid && m.world.owner(&call.receiver, &m.state).as_ref() == Ok(owner)
    }) || m.stack.iter().any(|frame| {
        frame.record.id == call.rid
            && (frame.receiver == call.receiver || (
                crate::runtime_hashes::native_receiver(m, &call.receiver).is_some()
                    && m.world.owner(&frame.receiver, &m.state) == m.world.owner(&call.receiver, &m.state)
            ))
    })
}

// The exact snapshot identity is part of the signature. Its contents
// still have to satisfy ordinary saved reads and the exit write contract.
fn saved_empty_array(m: &Machine, value: &Value) -> Option<u64> {
    let array = |id| {
        let object = m.world.objects.get(&id)?;
        (object["kind"] == "Array" && object.get("class").is_none_or(|class| class == "Array")
            && object["singleton_class"].is_null()
            && object["elements"].as_array().is_some_and(Vec::is_empty)
            && !m.state.forbidden_saved_reads.contains(&Value::Saved(id))
            && !m.state.world_ivars.contains_key(&Value::Saved(id))).then_some(id)
    };
    if let Value::Saved(id) = value {
        if m.resolve(value) == *value {
            return array(*id);
        }
    }
    let value = m.resolve(value);
    let local = value.local().ok()?;
    if m.state.runtime_arrays.contains_key(&local) || m.state.escaped_arrays.contains(&local) {
        return None;
    }
    let id = m.state.aliases.iter().filter_map(|(key, actual)| match key {
        Value::Saved(id) if actual == &value && m.saved_unchanged(*id) => array(*id),
        _ => None,
    }).min()?;
    Some(id)
}

fn saved_argument(m: &Machine, value: &Value) -> Option<u64> {
    if let Some(id) = saved_empty_array(m, value) {
        return Some(id);
    }
    let Value::Saved(id) = value else { return None; };
    let object = m.world.objects.get(id)?;
    let represents_snapshot = match object["kind"].as_str()? {
        "Instance" => true,
        // A closed native body starts from the initialized Cell values.
        // Check all restored cells, as a callback can invoke other closures.
        "Closure" => m.state.capture_cells.iter().all(|(cell, value)|
            m.world.objects.get(cell)
                .and_then(|object| m.world.decode(&object["value"]).ok()).as_ref() == Some(value)),
        _ => false,
    };
    (represents_snapshot && object["singleton_class"].is_null()
        && m.resolve(value) == *value && !m.state.forbidden_saved_reads.contains(value)
        && !m.state.world_ivars.contains_key(value)).then_some(*id)
}

/// Admit at most four distinct integer constants per Ruby argument. A
/// previously admitted constant remains eligible when the limit is reached.
fn admit_integer_constant<'a>(value: i64, previous: impl Iterator<Item = &'a Kind>) -> bool {
    let mut constants = BTreeSet::new();
    for kind in previous {
        if let Kind::ProjectedInt { types: Types::INT, low, high } = kind {
            if low == high {
                if *low == value { return true; }
                constants.insert(*low);
            }
        }
    }
    constants.len() < 4
}

// Passing a heap reference through a projected receiver is equivalent
// to passing it directly. Its logical schema remains attached to the
// formal, including when another argument aliases the same instance.
fn runtime_instance(m: &Machine, value: &Value) -> Option<Kind> {
    if expr::types(value) != Some(Types::INSTANCE) { return None; }
    let arena = m.expressions.borrow();
    let shape = crate::arrays::objects::live::shape(&arena, value)?;
    let layout = arena.object_rows.get(&shape.rows)?.clone();
    let fields = crate::arrays::objects::tree::input_fields(m, value, shape, &layout);
    Some(Kind::RuntimeInstance(shape, layout, fields))
}

fn argument(m: &mut Machine, value: &Value, projected_slot: Option<(u64, usize)>) -> Result<(Kind, Value, Vec<Allocation>), Failure> {
    let mut value = m.resolve(value);
    if let Some(kind) = runtime_instance(m, &value) {
        return Ok((kind, value, vec![]));
    }
    if crate::runtime_hashes::native_receiver(m, &value).is_some() {
        return heap_argument(m, &value);
    }
    if let Value::Local(id) = value {
        // A previously promoted Array still has a local identity at the call
        // site. Pass its existing header so writes are visible to every alias.
        if !m.state.frozen.contains(&id) && m.state.heap.get(&id).is_some_and(|object|
            object.kind == "Array" && object.class == "Array" && object.ivars.is_empty())
            && m.world.owner(&value, &m.state)? == "Array"
        {
            if let Some(pointer) = crate::runtime_hashes::shared_array(m, &value) {
                return heap_argument(m, &pointer);
            }
        }
        if m.state.object(&value).is_ok_and(|object|
            object.class == object.kind && matches!(object.kind.as_str(), "Array" | "Hash"))
        {
            if let Some((pointer, mut allocations)) = crate::fresh_result::share(m, &value)? {
                let (kind, value, nested) = heap_argument(m, &pointer)?;
                allocations.extend(nested);
                return Ok((kind, value, allocations));
            }
        }
        value = m.materialize(&value)?;
    }
    let types = expr::types(&value).ok_or_else(|| {
        let owner = m.world.owner(&value, &m.state).unwrap_or_else(|_| "unknown".into());
        let storage = match value {
            Value::Local(_) => "local",
            Value::Saved(_) => "saved",
            _ => "scalar",
        };
        Failure::Refusal(format!("recursive argument has no native representation: {owner} ({storage})"))
    })?;
    let kind = if types == Types::QUERY_PARAMS {
        Kind::Params
    } else if types.subset(Types::OPTIONAL_BYTES) {
        let arena = m.expressions.borrow();
        if types == Types::NIL {
            Kind::Bytes { types, encoding: Encoding::Utf8 }
        } else if let Some(encoding) = arena.encoding(&value) {
            Kind::Bytes { types, encoding }
        } else if !arena.shared_string_retags && heap_strings::tracked(&arena, &value)
            && !matches!(&value, Value::Dynamic { id, .. } if matches!(
                arena.nodes[id.0 as usize],
                Expr::HandlerValue { shared_heap_read: true, .. } | Expr::Parameter { .. }
            ))
        {
            drop(arena);
            return heap_argument(m, &value);
        } else {
            // An unknown incoming encoding needs a runtime tag on this
            // parameter. It is not evidence of a write to an escaped header.
            // The first actual tag-changing operation requests replay.
            Kind::BytesWithRuntimeEncoding { types, valid: arena.known_valid(&value), non_binary: false }
        }
    } else if types == Types::INT {
        let range = m
            .expressions
            .borrow()
            .integer_interval(&value, 64)
            .ok_or("recursive Integer argument needs a proven bounded representation")?;
        if range.0 < -(1i128 << 60) || range.1 >= 1i128 << 60 {
            return Err("recursive Integer argument exceeds native signature range".into());
        }
        // Keep a singleton interval across a projected call. Limit distinct
        // constants per method argument so varying input cannot create an
        // unbounded series of native signatures.
        if range.0 == range.1 && projected_slot.is_some_and(|(rid, slot)| {
            let registry = m.recursive_methods.borrow();
            let previous = registry.functions.iter().filter(|f| f.rid == rid && f.environment)
                .filter_map(|f| f.kinds.get(slot));
            admit_integer_constant(range.0 as i64, previous)
        }) {
            Kind::ProjectedInt { types, low: range.0 as i64, high: range.1 as i64 }
        } else { Kind::Int }
    } else if types == Types::INT.union(Types::NIL) {
        let (kind, _) = projected_field(m, &value)
            .ok_or("recursive optional Integer needs a proven bounded representation")?;
        kind
    } else if types == Types::BOOL {
        Kind::Bool
    } else if types.subset(crate::runtime_hashes::NATIVE_COLLECTION_VALUE)
        || m.expressions.borrow().heap_regions(&value).is_some()
    {
        return heap_argument(m, &value);
    } else {
        return Err(format!("recursive argument needs a finite native signature: {types:?}").into());
    };
    Ok((kind, value, vec![]))
}

fn heap_argument(m: &mut Machine, value: &Value) -> Result<(Kind, Value, Vec<Allocation>), Failure> {
    let actual;
    let value = if !m.state.array_contents.is_empty() && expr::types(value) == Some(Types::ARRAY) {
        let arena = m.expressions.borrow();
        crate::array_contents::check_access(m, value)?;
        actual = m.state.array_contents.read(&arena, value).clone();
        &actual
    } else { value };
    if let Value::Local(id) = value {
        if m.iterator_local_start.is_some_and(|start| *id < start)
            && m.iterator_append_target != Some(*id)
            && !m.state.runtime_hashes.contains_key(id)
            && m.state.object(value).is_ok_and(|object| object.kind == "Hash")
        {
            // Materialize a captured Hash once at the loop boundary. A
            // per-iteration promotion would replace the caller's identity.
            return Err(Failure::NeedHashPromotion(*id, None));
        }
    }
    if let Some(domains) = m.expressions.borrow().heap_regions(value) {
        let types = expr::types(value).ok_or("fresh collection argument type missing")?;
        if types.contains(crate::heap_regions::COLLECTIONS) {
            return Ok((Kind::FreshHeap(types, domains.clone()), value.clone(), vec![]));
        }
    }
    let (value, allocations) = if let Some((shared, allocation)) = crate::structured_lower::promote_split(m, value) {
        (shared, vec![allocation])
    } else if let Some((_, hash)) = crate::runtime_hashes::identity(m, value) {
        let hash = match (crate::runtime_hashes::native_receiver(m, value), hash) {
            (Some((types, _)), Value::Dynamic { id, .. }) => Value::Dynamic { id, types },
            (_, hash) => hash,
        };
        (hash, vec![])
    } else {
        crate::runtime_hashes::native_value(m, value).map_err(|error| {
            if let Failure::Refusal(reason) = error {
                let origin = match value {
                    Value::Dynamic { id, .. } => format!("{:?}", m.expressions.borrow().nodes[id.0 as usize]),
                    _ => format!("{} {:?}", m.world.owner(value, &m.state).unwrap_or_default(), value),
                };
                Failure::Refusal(format!("native heap argument {origin}: {reason}"))
            } else { error }
        })?
    };
    let types = expr::types(&value).ok_or("recursive heap argument is unrepresented")?;
    let kind = match types {
        Types::QUERY_PARAMS => Kind::Params,
        Types::HASH | Types::INDIFFERENT_HASH => Kind::Heap(types, Some(crate::runtime_hashes::value_domain(&m.expressions.borrow(), &value))),
        Types::ARRAY => Kind::Heap(types, Some(crate::runtime_hashes::array_domain(m, &value))),
        _ => Kind::Heap(types, None),
    };
    Ok((kind, value, allocations))
}

/// Describe a receiver leaf without materializing or promoting the caller heap.
pub(crate) fn projected_field(m: &Machine, input: &Value) -> Option<(Kind, Value)> {
    let value = m.resolve(input);
    let value = match &value {
        Value::Local(id) => {
            if m.state.frozen.contains(id) || m.state.heap.get(id).is_some_and(|o| o.default != Value::Nil) {
                return None;
            }
            m.state.runtime_arrays.get(id).or_else(|| m.state.runtime_hashes.get(id))?.clone()
        }
        _ => value,
    };
    let value = if !m.state.array_contents.is_empty() && expr::types(&value) == Some(Types::ARRAY) {
        let arena = m.expressions.borrow();
        crate::array_contents::check_access(m, &value).ok()?;
        m.state.array_contents.read(&arena, &value).clone()
    } else { value };
    if let Value::Dynamic { id, types: Types::ARRAY } = &value {
        let arena = m.expressions.borrow();
        if let Some(shape) = arena.instance_refs.get(id) {
            let layout = arena.object_rows.get(&shape.rows)?.clone();
            if arena.heap_regions(&value)?.whole.writes(Types::ARRAY) != Types::INSTANCE { return None; }
            return Some((Kind::TreeCollection(Types::ARRAY, *shape, Some(layout), arena.shared_regions(*id)?), value));
        }
    }
    if let Value::Dynamic { id, types: Types::HASH } = &value {
        let arena = m.expressions.borrow();
        if arena.heap_regions(&value).is_some_and(|r| r.is_dictionary() || r.columns().is_some()
            || r.whole.values(Types::HASH) == Some(Types::INSTANCE.union(Types::NIL))
                && arena.instance_refs.contains_key(id)) {
            let owner = arena.instance_refs.get(id).copied().unwrap_or(
                crate::arrays::objects::live::Shape { rows: *id, member: 0 });
            let layout = arena.object_rows.get(&owner.rows).cloned();
            return Some((Kind::TreeCollection(Types::HASH, owner, layout, arena.shared_regions(*id)?), value));
        }
    }
    if let Some(domains) = m.expressions.borrow().heap_regions(&value) {
        let types = expr::types(&value)?;
        if types.subset(crate::heap_regions::COLLECTIONS) {
            return Some((Kind::FreshHeap(types, domains.clone()), value));
        }
    }
    if crate::runtime_hashes::collection_origin(m, &value) {
        let types = expr::types(&value)?;
        let kind = match types {
            Types::QUERY_PARAMS => Some(Kind::Params),
            Types::HASH | Types::INDIFFERENT_HASH => Some(Kind::Heap(types, Some(
                crate::runtime_hashes::value_domain(&m.expressions.borrow(), &value),
            ))),
            Types::ARRAY => Some(Kind::Heap(types, Some(crate::runtime_hashes::array_domain(m, &value)))),
            _ => None,
        };
        if let Some(kind) = kind {
            return Some((kind, value));
        }
    }
    let types = expr::types(&value)?;
    let kind = if types == Types::NIL {
        Kind::Bytes { types, encoding: Encoding::Utf8 }
    } else if types.subset(Types::OPTIONAL_BYTES) {
        let arena = m.expressions.borrow();
        // A field can hold the original String from either side of a
        // join. Pass its runtime tag just as for a direct argument.
        match arena.encoding(&value) {
            Some(encoding) => Kind::ProjectedBytes { types, encoding, valid: arena.known_valid(&value) },
            // A join can lose the static encoding without changing any
            // String. Borrow its header, just as for a runtime-encoded
            // argument. Only a retagging write needs a policy restart.
            None => Kind::BytesWithRuntimeEncoding { types, valid: arena.known_valid(&value), non_binary: false },
        }
    } else if types.subset(Types::INT.union(Types::NIL)) {
        // Unlike the general integer helper this probe must not allocate an expression.
        let present = match value {
            Value::Dynamic { id, .. } => Value::Dynamic { id, types: Types::INT },
            _ => value.clone(),
        };
        let (low, high) = m.expressions.borrow().integer_interval(&present, 64)?;
        if low < crate::integer_limits::MINIMUM || high > crate::integer_limits::MAXIMUM {
            return None;
        }
        Kind::ProjectedInt { types, low: low as i64, high: high as i64 }
    } else if types == Types::BOOL {
        Kind::Bool
    } else {
        return None;
    };
    Some((kind, value))
}

const SOURCE_SIGNATURE_LIMIT: usize = 128;

fn formal(m: &Machine, kind: &Kind) -> (ExprId, Value) {
    let mut arena = m.expressions.borrow_mut();
    let (encoding, valid) = match kind {
        Kind::Bytes { encoding, .. } => (Some(*encoding), false),
        Kind::ProjectedBytes { encoding, valid, .. } => (Some(*encoding), *valid),
        Kind::LiteralBytes { encoding, .. } => (Some(*encoding), true),
        Kind::BytesWithRuntimeEncoding { valid, .. } => (None, *valid),
        _ => (None, false),
    };
    let types = match kind {
        Kind::Bytes { types, .. } | Kind::ProjectedBytes { types, .. } => *types,
        Kind::LiteralBytes { .. } | Kind::BorrowedText(_) => Types::BYTES,
        Kind::BytesWithRuntimeEncoding { types, .. } | Kind::RetaggableBytes(types) => *types,
        Kind::Int | Kind::FiniteInt(_) => Types::INT,
        Kind::ProjectedInt { types, .. } => *types,
        Kind::Bool | Kind::LiteralBool(_) => Types::BOOL,
        Kind::LiteralSymbol(_) | Kind::LiteralClass(_) | Kind::ExceptionClass(_) | Kind::SavedArgument(_) | Kind::InstanceArgument(_) => Types::NIL,
        Kind::RuntimeInstance(..) => Types::INSTANCE,
        Kind::TreeCollection(types, ..) => *types,
        Kind::Params => Types::QUERY_PARAMS,
        Kind::Heap(types, _) | Kind::FreshHeap(types, _) => *types,
        Kind::Exception(_) | Kind::ExceptionArray(_) => Types(0),
    };
    let id = ExprId(arena.nodes.len() as u32);
    let parameter = match kind {
        Kind::Heap(Types::HASH | Types::INDIFFERENT_HASH | Types::ARRAY, Some(values)) => Expr::HeapParameter { values: *values },
        _ => Expr::Parameter { encoding, valid, pair: None, private_pair: false },
    };
    let value = arena.fresh(parameter, types);
    if let Kind::TreeCollection(_, shape, _, regions) = kind {
        crate::arrays::objects::live::bind(&mut arena, &value, *shape);
        arena.set_heap_regions(&value, (**regions).clone());
    }
    if let Kind::RuntimeInstance(shape, ..) = kind {
        crate::arrays::objects::live::bind(&mut arena, &value, *shape);
    }
    if matches!(kind, Kind::RetaggableBytes(_) | Kind::BorrowedText(_)) {
        // The formal borrows the caller's String header even on the discovery pass.
        // Recording it here lets a real mutation request a retag-aware replay.
        arena.borrow_string_parameter(id);
    }
    let value = if let Kind::LiteralBool(value) = kind {
        Value::Bool(*value)
    } else if let Kind::LiteralSymbol(symbol) = kind {
        Value::Symbol(symbol.clone())
    } else if let Kind::LiteralClass(class) = kind {
        Value::Class(class.clone())
    } else if let Kind::SavedArgument(id) = kind {
        Value::Saved(*id)
    } else if types == Types::NIL {
        Value::Nil
    } else if *kind == Kind::Int {
        arena.apply(
            expr::PureOp::BoundedInteger {
                low: -(1i64 << 60),
                high: (1i64 << 60) - 1,
            },
            vec![value],
            types,
        )
    } else if let Kind::FiniteInt(values) = kind {
        crate::integer_limits::IntegerDomain::Finite(*values).annotate(&mut arena, value, types)
    } else if let Kind::ProjectedInt { low, high, .. } = kind {
        arena.apply(expr::PureOp::BoundedInteger { low: *low, high: *high }, vec![value], types)
    } else if let Kind::LiteralBytes { encoding, bytes } = kind {
        arena.fresh(Expr::KnownBytes { value, bytes: bytes.clone(), encoding: *encoding }, types)
    } else {
        value
    };
    (id, value)
}

fn string_producer(m: &Machine, call: &Call) -> Option<Target> {
    let [argument] = call.args.as_slice() else { return None };
    if !matches!(call.receiver, Value::Saved(_) | Value::Class(_)) || !independent_source(m, call)
        || m.stack.iter().any(|frame| frame.record.id == call.rid)
    {
        return None;
    }
    // A branchy conversion that edits an intermediate String can be expensive
    // to inline. This only schedules a probe. Each exit must still prove a
    // private result (or nil) and leave the caller's String unchanged.
    let record = m.records.get(&call.rid)?;
    let mut creates = false;
    let mut edits = false;
    let mut branches = false;
    for row in &record.instructions {
        use crate::opcode::Opcode::*;
        branches |= crate::flow::conditional(&row.op);
        if matches!(row.op, Send | SendZero) {
            let name = record.symbols.get(*row.args.get(1)? as usize)?.as_str();
            creates |= matches!(name, "split" | "dup" | "b" | "encode" | "byteslice" | "slice" | "gsub" | "sub");
            edits |= name.ends_with('!') && name != "!" || name == "force_encoding";
        }
    }
    if !creates || !edits || !branches { return None; }
    let value = m.resolve(argument);
    let kind = string_kind(m, &value, true)?;
    (matches!(value, Value::Dynamic { .. }) && m.expressions.borrow().literal_bytes(&value).is_none()
        && crate::request_environment::known_ascii(m, &value).is_none())
        .then_some(Target::StringProducer(kind, value))
}

#[derive(Clone, Copy, Debug)]
pub(crate) enum ProducerShape { Collection, ArrayWithCallback }

fn producer_shape(record: &crate::flow::Record) -> Option<ProducerShape> {
    use crate::opcode::Opcode;
    let builds_array = record.instructions.iter().any(|ins| matches!(ins.op, Opcode::Array | Opcode::Array2))
        && record.instructions.iter().any(|ins| matches!(ins.op, Opcode::Block | Opcode::Lambda));
    // An array built with a callback can be expensive even without local branches.
    if builds_array { return Some(ProducerShape::ArrayWithCallback); }
    if record.instructions.len() < 128 && !record.instructions.iter().any(|ins| crate::flow::conditional(&ins.op)) {
        return None;
    }
    // This source hint only admits preflight. Analyzed exits establish the actual result.
    record.instructions.iter().any(|ins| match ins.op {
        Opcode::Array | Opcode::Array2 | Opcode::Hash => true,
        Opcode::Send | Opcode::SendZero | Opcode::SendSelf | Opcode::SendSelfZero =>
            ins.args.get(1).and_then(|index| record.symbols.get(*index as usize))
                .is_some_and(|name| name == "split"),
        _ => false,
    }).then_some(ProducerShape::Collection)
}

fn value_producer(m: &Machine, call: &Call) -> Option<Target> {
    if !m.value_producers || !matches!(call.receiver, Value::Saved(_) | Value::Class(_)) {
        return None;
    }
    // The splat consumes the individual objects, including their aliases.
    // A runtime collection signature would erase the element layout and
    // force the entire entry to retry without collection producers.
    if m.stack.last().is_some_and(|frame| {
        frame.record.instructions.get(frame.pc + 1).is_some_and(|next| {
            next.op == crate::opcode::Opcode::ArrayConcat
                && next.args.first().is_some_and(|&base| base + 1 == call.destination as i64
                    && !frame.packs_shared_array(frame.pc + 1, base as usize))
        })
    }) {
        return None;
    }
    let record = m.records.get(&call.rid)?;
    let flow = m.flow_for(record);
    let shape = flow.producer_shape.get_or_init(|| producer_shape(record)).as_ref()?;
    let builds_array = matches!(shape, ProducerShape::ArrayWithCallback);
    if m.array_callback_depth != if builds_array { u8::from(m.native_frame.is_some()) } else { 0 }
        || !independent(m, call) || m.stack.iter().any(|frame| frame.record.id == call.rid)
        || direct_self_call(m, call) || discovered(m, call.rid)
    {
        return None;
    }
    // From this point, the enabled path can inspect the argument representation
    // or propose a specialized native body. Record it even if the probe fails.
    m.recursive_methods.borrow_mut().value_producer_observations += 1;
    if m.stack.last().is_some_and(|frame| m.native_admission.borrow()
        .inlined_producer_sites.contains(&(frame.record.id, frame.pc, call.rid)))
    {
        return None;
    }
    // A one-byte separator is fixed by the source call. Analyze the
    // remaining String over its runtime header so encoding and validity
    // facts at separate call sites do not clone the producer's whole loop.
    let share_input = builds_array && m.expressions.borrow().shared_string_retags
        && call.args.get(1).is_some_and(|value| literal_string_argument(m, std::slice::from_ref(value))
            .is_some_and(|(kind, _)| matches!(kind, Kind::LiteralBytes { bytes, .. } if bytes.len() == 1)));
    let mut dynamic = false;
    let mut arguments = Vec::with_capacity(call.args.len());
    for (index, argument) in call.args.iter().enumerate() {
        let value = m.resolve(argument);
        dynamic |= matches!(value, Value::Dynamic { .. });
        let kind = match expr::types(&value)? {
            Types::INT => {
                let (low, high) = m.expressions.borrow().integer_interval(&value, 64)?;
                let (low, high) = (i64::try_from(low).ok()?, i64::try_from(high).ok()?);
                if low < crate::integer_limits::MINIMUM as i64 || high > crate::integer_limits::MAXIMUM as i64 {
                    return None;
                }
                Kind::ProjectedInt { types: Types::INT, low, high }
            }
            Types::BYTES if share_input && index == 0 && matches!(value, Value::Dynamic { .. }) =>
                Kind::BytesWithRuntimeEncoding { types: Types::BYTES, valid: false, non_binary: false },
            types if types.subset(Types::OPTIONAL_BYTES) => {
                let separator = builds_array.then(|| literal_string_argument(m, std::slice::from_ref(&value)))
                    .flatten().filter(|(kind, _)| matches!(kind, Kind::LiteralBytes { bytes, .. } if bytes.len() == 1));
                match separator {
                    Some((kind, _)) => kind,
                    None => header_kind(m, &value)?,
                }
            }
            _ => return None,
        };
        arguments.push((kind, value));
    }
    dynamic.then_some(Target::ValueProducer(arguments))
}

fn literal_string_argument(m: &Machine, arguments: &[Value]) -> Option<(Kind, Value)> {
    let [argument] = arguments else { return None };
    let value = m.resolve(argument);
    let arena = m.expressions.borrow();
    if heap_strings::tracked(&arena, &value)
        || crate::string_encoding::known_frozen(&arena, &value, &m.state)
    {
        return None;
    }
    let (bytes, encoding) = arena.literal_content(&value)?;
    (!bytes.is_empty() && bytes.len() <= 128 && bytes.is_ascii())
        .then_some((Kind::LiteralBytes { encoding, bytes: bytes.into() }, value))
}

// A recursive call can borrow an aliased String. Keep only the spelling
// of a known encoding name, independently of its own encoding or validity.
// Restrict the extra signatures to the same names as saved arguments.
fn retaggable_argument(m: &Machine, value: &Value, types: Types) -> Kind {
    if types != Types::BYTES { return Kind::RetaggableBytes(types); }
    let text = crate::request_environment::known_ascii(m, value).or_else(|| {
        let (Kind::LiteralBytes { bytes, .. }, _) = literal_string_argument(m, std::slice::from_ref(value))?
            else { return None };
        Some(bytes)
    });
    text.filter(|bytes| crate::string_encoding::encoding_name(bytes))
        .map_or(Kind::RetaggableBytes(types), Kind::BorrowedText)
}

pub(crate) fn exception_argument_case(m: &Machine, call: &Call) -> Option<Value> {
    if !call.args.iter().any(crate::native_arguments::exception)
        || !independent_source(m, call)
        || !(discovered(m, call.rid) || direct_self_call(m, call))
    {
        return None;
    }
    call.args.iter().find_map(|value| crate::shared_exceptions::nested_case(m, value))
}

/// A plain, unrepresented one-element Array can transport its exception
/// pointer. The isolated callee must keep the temporary Array private.
fn exception_array<'a>(m: &'a Machine, arguments: &[Value], index: usize) -> Option<&'a Value> {
    let value = &arguments[index];
    let id = value.local().ok()?;
    if arguments.iter().filter(|candidate| *candidate == value).count() != 1
        || m.state.runtime_arrays.contains_key(&id) || m.state.escaped_arrays.contains(&id)
        || m.state.frozen.contains(&id) || m.state.aliases.values().any(|alias| alias == value)
    {
        return None;
    }
    let array = m.state.object(value).ok()?;
    let [error] = array.data.as_slice() else { return None; };
    (array.class == "Array" && array.kind == "Array" && array.ivars.is_empty()
        && crate::native_arguments::exception(error)).then_some(error)
}

fn active_exception_argument(m: &Machine, args: &[Value], active: &Value) -> Option<usize> {
    if !crate::native_arguments::exception(active) {
        return None;
    }
    args.iter().enumerate().position(|(index, value)|
        value == active || exception_array(m, args, index) == Some(active))
}

/// Build an isolated boundary by retrying only when a source operation
/// requests an additional header or a shared mutable binding.
fn learned_environment(m: &mut Machine, call: &Call) -> Result<Option<Invocation>, Failure> {
    if request_environment::has_overlay(m) { return Ok(None); }
    use crate::opcode::Opcode;
    let Some(record) = m.records.get(&call.rid) else { return Ok(None) };
    let active = crate::control_context::active(&m.stack);
    let writes_receiver = record.instructions.iter().any(|ins| ins.op == Opcode::SetIvar);
    let eligible = m.environment_projections
        && call.closure == Value::Nil && call.block == Value::Nil && call.keywords.is_empty()
        && (active == Value::Nil || active_exception_argument(m, &call.args, &active).is_some());
    let receiver = m.state.object(&call.receiver).ok().filter(|object| object.kind == "Instance");
    let inputs = receiver.filter(|object| eligible && m.native_frame.is_none()
        && record.instructions.len() <= 256
        && call.args.iter().chain(object.ivars.values()).any(|v| crate::projection_reads::instance(&m.state, v)))
        .and_then(|_| crate::projection_reads::callees::plan(m, call));
    // A wrapper need not read the environment itself. Its methods can
    // select between several other readers, on different branches.
    // Analyze such choices once, even for a short forwarding method, and
    // discover the actual fields from the sends made on each path.
    // A reader built inside another request method can have the same
    // environment as an entry-level wrapper. Forward missing inputs to
    // the parent signature just like the other projected readers below.
    let delegated = eligible && call.args.is_empty() && !writes_receiver
        // Unrelated cached fields need not cross the boundary. The same
        // demand and exit checks apply if a callee actually touches one.
        && receiver.is_some_and(|o| o.ivars.values().any(|v| v == &Value::Environment))
        && (record.instructions.iter().filter(|i| i.op == Opcode::SendSelfZero).nth(1).is_some()
            && record.instructions.iter().any(|i| crate::flow::conditional(&i.op))
            // A composed reader like parse(authority)[0] can fan out in
            // either callee before reducing the result to a single field.
            // The ordinary isolated-body proof still checks every effect.
            || record.instructions.windows(2).any(|pair| {
                pair[0].op == Opcode::SendSelfZero && pair[1].op == Opcode::SendSelf
                    && matches!(pair[1].args.as_ref(), [base, _, 1]
                        if pair[0].args.first().is_some_and(|slot| *slot == base + 1))
            }));
    // A request reader may take the environment as its sole argument
    // instead of retaining it in an instance variable. Preserve the
    // implicit argument in the projection signature, without passing
    // a heap object or any fields the body does not read.
    let reader = eligible && receiver.is_some() && !writes_receiver
        && call.args == [Value::Environment] && record.instructions.len() > 8
        && !record.instructions.iter().any(|ins| ins.op == Opcode::GetIvar)
        && record.instructions.iter().any(|ins| matches!(ins.op, Opcode::GetIndex | Opcode::GetIndexZero)
            || ins.op == Opcode::Send && matches!(ins.args.as_ref(), [_, method, 1]
                if record.symbols.get(*method as usize).is_some_and(|s| s == "[]")));
    let delegated = delegated || reader;
    let repeated = eligible && receiver.is_some() && !writes_receiver && inputs.is_none()
        && m.native_frame.is_none() && m.array_callback_depth == 0
        && crate::projection_reads::callees::repeated_reader(m, call, record);
    let projected = eligible && (delegated || repeated || inputs.is_some() || receiver.is_some_and(|object| {
        Projection::array_result(m, call, record, object)
            || record.instructions.iter()
                .filter(|ins| ins.op == Opcode::GetIvar)
                .filter_map(|ins| ins.args.get(1).and_then(|index| record.symbols.get(*index as usize)))
                .any(|name| object.ivars.get(name) == Some(&Value::Environment))
            || call.args.is_empty() && object.ivars.values().any(|value| value == &Value::Environment)
                && (writes_receiver || record.instructions.iter().any(|ins| ins.op == Opcode::Super))
    }) || m.native_frame.as_ref().is_some_and(|frame| {
        frame.projection.as_ref().is_some_and(|(formal, _)| formal.contains(&call.receiver))
    }));
    // A delegate receiving the caller's borrowed objects is part of that
    // proof. It needs no separate runtime entry for a single forwarded call.
    if projected && m.native_frame.as_ref().is_some_and(|frame| frame.projection.as_ref()
        .is_some_and(|(formal, p)| p.object_inputs && call.args.iter().any(|a| formal.contains(a))))
    {
        return Ok(None);
    }
    // An isolated handler can rebuild its callees for each new request
    // binding. Inline short protected methods with the caller's actual
    // bindings, retaining normal Ruby rescue and ensure handling.
    if projected && inputs.is_none() && !writes_receiver && !delegated && record.instructions.len() > 8 {
        crate::load_hints::inputs::inline_policy();
        if let Some(reads) = &m.native_dependencies {
            reads.borrow_mut().projected_inline = true;
        }
    }
    let inline_limit = if m.native_admission.borrow().compact_request_methods {
        8
    } else if record.catch_handlers.is_empty() {
        16
    } else {
        64
    };
    if projected && inputs.is_none() && !writes_receiver && !delegated && record.instructions.len() <= inline_limit {
        if record.instructions.len() > 8 {
            m.native_admission.borrow_mut().used_discovery_inlining = true;
        }
        return Ok(None);
    }
    let saved = matches!(call.receiver, Value::Saved(_) | Value::Class(_))
        && call.args == [Value::Environment] && independent(m, call);
    if !(projected || saved) || m.array_callback_depth != u8::from(m.native_frame.is_some())
        || m.native_frame.as_ref().is_some_and(|frame| !frame.environment)
        || m.stack.iter().any(|frame| frame.record.id == call.rid)
    {
        return Ok(None);
    }
    if saved && m.native_frame.is_some() && m.stack.len() == 1
        && m.world.delegate_reads(&m.stack[0].record).is_some_and(|s| s.small_edit)
        && m.world.delegate_reads(record).is_some_and(|s| s.small_edit) {
        return Ok(None);
    }
    let max_instructions = if saved { 128 } else { 256 };
    if record.instructions.len() > max_instructions || (saved && !record.children.is_empty())
        || !record.instructions.iter().any(|ins| matches!(ins.op,
            Opcode::Send | Opcode::SendZero | Opcode::SendSelf | Opcode::SendSelfZero | Opcode::Super | Opcode::GetIndex))
    {
        return Ok(None);
    }
    // Even though native bodies use fresh activation stacks, an in-flight
    // signature for this record marks a cycle that this boundary cannot close.
    if m.recursive_methods.borrow().functions.iter().any(|f| f.rid == call.rid && f.body.is_none()) {
        return Ok(None);
    }
    // After value-producer fallback, an already-seen read may also need a
    // writable binding. Discover it together with the supplied callback's
    // request inputs before building the projected body again.
    if projected && writes_receiver && (!m.value_producers || m.native_admission.borrow().inlines_producer_in(call.rid)) {
        callback_inputs::observe(m, call, record);
    }
    let small_reader = projected && !writes_receiver && call.args.is_empty() && record.instructions.len() <= 32;
    if saved && m.native_frame.is_none() {
        crate::middleware_reads::seed(m, call);
    }
    let object_inputs = inputs.is_some();
    if let Some(inputs) = inputs { inputs.seed(m, call.rid); }
    observe_restart_admission(m, call.rid);
    if let Some(frame) = &m.native_frame {
        let owner = m.recursive_methods.borrow().functions[frame.function].rid;
        m.native_admission.borrow_mut().forward_environment(owner, call.rid);
    }
    crate::load_hints::inputs::environment(call.rid);
    let (mut keys, mut field_domains) = {
        let admission = m.native_admission.borrow();
        (admission.environment.get(&call.rid).cloned().unwrap_or_default(),
            admission.field_domains.get(&call.rid).cloned().unwrap_or_default())
    };
    // A delegating method can consume resources and shared state through
    // its callees. Prove the complete contract on an isolated caller copy.
    let shared_environment = projected || (saved && m.environment_projections);
    // An initialized receiver has actual values available at the call site.
    // A projected receiver already carries shared fields across the boundary.
    let mut retained_child = None;
    let mut widened = false;
    for _ in 0..64 {
        // Read-only keys add inputs. A mutable key can also force repeated
        // solves as its write domain grows. Charge for both in a projected
        // call, keeping the ten-key limit for an all-mutable contract.
        // Saved receivers keep their separate, smaller search budget.
        let writes = keys.values().filter(|(writable, _)| *writable).count();
        let over_budget = if saved { keys.len() > 8 } else { keys.len() + writes > 20 };
        if writes != 0 && over_budget {
            return Ok(None);
        }
        let declined = shared_environment && saved
            && m.native_admission.borrow().declined_wide_environment.contains(&call.rid);
        if declined && keys.values().any(|(_, domain)| domain.is_some_and(request_environment::Domain::broad_exception_domain)) {
            return Ok(None);
        }
        let mut candidate = shared_environment.then(|| m.clone());
        let mut pending_allocations = vec![];
        let mut out = EnvironmentCall { inputs: vec![], arguments: vec![], seeds: vec![] };
        for (key, &(writable, observed)) in &keys {
            let name = Value::text(key);
            if shared_environment {
                if let Some(resource) = crate::request_resources::Resource::for_key(key) {
                    let Some(reference) = m.state.env.get(&name) else {
                        if m.native_frame.is_some() {
                            return Err(request_environment::demand(m, key.as_bytes(), writable));
                        }
                        return Ok(None);
                    };
                    if writable { return Ok(None); }
                    let candidate = candidate.as_mut().expect("projected request caller");
                    let (pointer, pending) = match resource.transport(candidate, reference) {
                        Ok(payload) => payload,
                        Err(Failure::Refusal(_)) => return Ok(None),
                        Err(error) => return Err(error),
                    };
                    pending_allocations.extend(pending);
                    let kind = if resource == crate::request_resources::Resource::Input {
                        request_environment::Domain::cursor().kind()
                    } else {
                        Kind::Bytes { types: Types::NIL, encoding: Encoding::Utf8 }
                    };
                    out.inputs.push(Input::Resource(resource));
                    out.arguments.push((kind, pointer));
                    continue;
                }
            }
            // The slot has no input type. Keep a nested access in the
            // current proof so it cannot reinterpret the cell as a value.
            if m.state.env.get(&name).and_then(request_environment::exception_slot).is_some() {
                return Ok(None);
            }
            if let Some((pointer, domain)) = m.state.env.get(&name).and_then(request_environment::shared) {
                if declined && domain.broad_exception_domain() { return Ok(None); }
                if let Some(observed) = observed.filter(|observed| domain.union(*observed) != domain) {
                    if let Some(frame) = &m.native_frame {
                        return Err(Failure::NeedEnvironment(request_environment::Demand {
                            function: frame.function, key: key.clone(), writable: true, domain: Some(observed),
                        }));
                    }
                    return Ok(None);
                }
                let non_nil = m.iterator_hash_reads.binding_non_nil(pointer);
                out.inputs.push(Input::Cell(key.clone(), domain, non_nil));
                out.arguments.push((domain.kind(), pointer.clone()));
                continue;
            }
            if let Some(frame) = &m.native_frame {
                if writable || !m.state.env.contains_key(&name) {
                    return Err(Failure::NeedEnvironment(request_environment::Demand {
                        function: frame.function, key: key.clone(), writable, domain: observed,
                    }));
                }
            }
            let value = m.resolve(&request_environment::value(m, key.as_bytes()));
            let value = if let Some(candidate) = candidate.as_mut() {
                match request_environment::represented(candidate, &value) {
                    Ok((value, pending)) => {
                        pending_allocations.extend(pending);
                        value
                    }
                    Err(Failure::Refusal(_)) => return Ok(None),
                    Err(error) => return Err(error),
                }
            } else {
                value
            };
            let input = candidate.as_ref().unwrap_or(m);
            let header = header_kind(input, &value);
            if writable {
                let domain = if shared_environment {
                    let Some(initial) = request_environment::Domain::of(input, &value) else { return Ok(None) };
                    observed.map_or(initial, |observed| initial.union(observed))
                } else {
                    let Some(Kind::ProjectedBytes { encoding, .. }) = header else { return Ok(None) };
                    encoding.into()
                };
                let non_nil = value.nil_known() == Some(false);
                out.seeds.push((out.arguments.len(), key.clone(), value, domain));
                out.inputs.push(Input::Cell(key.clone(), domain, non_nil));
                out.arguments.push((domain.kind(), Value::Nil));
            } else {
                let kind = header.or_else(|| shared_environment.then(|| projected_field(input, &value).map(|(kind, _)| kind)).flatten());
                let Some(kind) = kind else { return Ok(None) };
                let present = request_environment::presence(input, &name, &value);
                let field = request_environment::header_input(input, key.clone(), &value);
                // A separate String result would lose the field's known bytes.
                // Inline short read-only helpers while that fact is still valid.
                if small_reader && keys.values().all(|(writable, _)| !writable)
                    && matches!(field, Input::Header(_, Some(_)))
                {
                    return Ok(None);
                }
                out.inputs.extend([field, Input::Presence(key.clone())]);
                out.arguments.extend([(kind, value), (presence_kind(&present), present)]);
            }
        }
        let target = if let Some(candidate) = candidate.as_mut().filter(|_| projected) {
            let admission = m.native_admission.borrow();
            let mut paths = admission.fields.paths(call.rid).cloned().collect::<BTreeSet<_>>();
            // While a compact-boundary replay is already due, expose the exact
            // nil and request-environment bindings on small receivers. These
            // values require no Wasm argument. The compact pass uses the
            // learned read set, including ordinary discovery of omitted fields.
            crate::load_hints::inputs::inline_policy();
            if admission.used_discovery_inlining && !admission.compact_request_methods {
                if let Ok(object) = candidate.state.object(&call.receiver) {
                    if object.ivars.len() <= 4 {
                        paths.extend(object.ivars.iter()
                            .filter(|(_, value)| matches!(value, Value::Environment | Value::Nil))
                            .map(|(name, _)| vec![name.clone()]));
                    }
                }
            }
            for path in admission.fields.writable(call.rid) {
                field_domains.entry(path.clone()).or_insert(None);
            }
            drop(admission);
            let mut fresh = Vec::new();
            match crate::instance_projection::prepare_fields(candidate, &call.receiver, &paths, &mut fresh, &field_domains) {
                Ok(pending) => pending_allocations.extend(pending),
                Err(Failure::Refusal(error)) => {
                    let reason = format!("{}: source field transport: {error}", call.entry.as_deref().unwrap_or("request projection"));
                    *m.recursive_methods.borrow_mut().rack_rejections.entry(reason).or_default() += 1;
                    return Ok(None);
                }
                Err(error) => return Err(error),
            }
            let Some((projection, fields)) = Projection::shared(candidate, call, &paths, object_inputs) else {
                let reason = format!("{}: unrepresented field inputs {paths:?}", call.entry.as_deref().unwrap_or("request projection"));
                *m.recursive_methods.borrow_mut().rack_rejections.entry(reason).or_default() += 1;
                return Ok(None);
            };
            if m.restart_reuse.as_ref().is_some_and(|cache| native_reuse_enabled()
                && cache.borrow().declined_borrowed_writes.contains(
                    &BorrowedWriteSite::new(m, call.rid, &projection, call.args.len())))
            {
                if let Some(trace) = &m.trace_log {
                    trace.native_call(m, call, "inline_after_field_write_proof_decline");
                }
                return Ok(None);
            }
            if candidate.expressions.borrow().shared_string_retags {
                let admission = m.native_admission.borrow();
                for (input, (kind, _)) in out.inputs.iter().zip(&mut out.arguments) {
                    if let Input::Header(key, _) = input {
                        input_sets::apply_header(&admission.input_sets, call.rid, key, kind);
                    }
                }
            }
            Target::ProjectedEnvironment(projection, out, fields, fresh)
        } else {
            Target::LearnedEnvironment(out)
        };
        let function = m.recursive_methods.borrow().functions.len();
        let cache = shared_environment && native_reuse_enabled();
        if cache {
            let start = m.expressions.borrow().nodes.len();
            m.recursive_methods.borrow_mut().retries.push(retry::Scope::new(function, start, retained_child.take()));
        }
        let result = invoke_with_shared_exceptions(candidate.as_mut().unwrap_or(m), call, target)
            .map_err(|error| match error {
                Failure::NeedEnvironment(demand) if demand.function == function =>
                    Failure::NeedEnvironmentBatch(request_environment::DemandBatch::single(demand)),
                other => other,
            });
        if cache {
            retained_child = m.recursive_methods.borrow_mut().retries.pop().unwrap().take();
        }
        match result {
            Err(Failure::NeedProjection(demand)) if projected && demand.function == function => {
                if let Some(domain) = demand.domain {
                    let new_write = !m.native_admission.borrow().fields.writable(call.rid).any(|path| path == &demand.path);
                    if new_write { m.native_admission.borrow_mut().learn(&demand)?; }
                    let prior = field_domains.get(&demand.path).copied().flatten();
                    let domain = prior.map_or(domain, |prior| prior.union(domain));
                    if !new_write && prior == Some(domain) {
                        return Ok(None);
                    }
                    field_domains.insert(demand.path, Some(domain));
                    let mut admission = m.native_admission.borrow_mut();
                    admission.field_domains.insert(call.rid, field_domains.clone());
                    admission.revision += 1;
                    widened = true;
                } else {
                    m.native_admission.borrow_mut().learn(&demand)?;
                }
            }
            Err(Failure::NeedEnvironmentBatch(batch)) if batch.function == function => {
                let mut admission = m.native_admission.borrow_mut();
                admission.expand_environment(call.rid, &batch.keys);
                let next = &admission.environment[&call.rid];
                if next == &keys {
                    if let Some(trace) = &m.trace_log {
                        trace.native_rejection(call, || format!("environment contract did not advance: {batch:?}"));
                    }
                    admission.dirty |= widened;
                    return Ok(None);
                }
                keys = next.clone();
                admission.environment_batches += 1;
                admission.environment_observations += batch.observations;
                widened = true;
            }
            Ok(Some(mut invocation)) if projected || !keys.is_empty() => {
                if let Some(candidate) = candidate {
                    if let Some(Action::NativeCall { allocations, .. }) = &mut invocation.action {
                        allocations.splice(0..0, pending_allocations);
                    }
                    *m = candidate;
                    m.native_admission.borrow_mut().environment_projections_used = true;
                }
                for key in keys.keys() {
                    note_environment(m, key.as_bytes());
                }
                return Ok(Some(invocation));
            }
            Err(Failure::Refusal(reason)) if shared_environment => {
                if let Some(trace) = &m.trace_log {
                    trace.native_rejection(call, || reason);
                }
                m.native_admission.borrow_mut().dirty |= widened;
                return Ok(None);
            }
            Ok(None) => {
                m.native_admission.borrow_mut().dirty |= widened;
                return Ok(None);
            }
            result => return result,
        }
    }
    m.native_admission.borrow_mut().dirty |= widened;
    Ok(None)
}


// Once the first path has exposed a recursive edge, siblings on this
// receiver can request its normal projection at the outer call too. This
// is only a scheduling hint. The full signature still has to match.
fn queued_tree_call(m: &Machine, call: &Call) -> bool {
    let Some(frame) = &m.native_frame else { return false };
    let Some((formal, projection)) = &frame.projection else { return false };
    if !formal.is_root(&call.receiver) { return false; }
    let registry = m.recursive_methods.borrow();
    if !registry.solving { return false; }
    // An outlined helper has no suspended Ruby caller on its own stack.
    // A call back to the owner of its borrowed frame closes the same
    // cycle even after that owner has completed a provisional round.
    let owner = projection.graph.saved.as_ref().is_some_and(|s| s.record == call.rid)
        && registry.functions[frame.function].rid != call.rid;
    registry.functions.iter().rev().take_while(|f| owner || f.id > frame.function).any(|f|
        f.rid == call.rid && f.entry == call.entry && f.projection.is_some()
            && (f.passes == 0 || owner && f.body.is_none())
            && !f.environment && f.kinds.iter().any(|k| matches!(k, Kind::RuntimeInstance(..))))
}

pub(crate) fn invoke(m: &mut Machine, call: &Call) -> Result<Option<Invocation>, Failure> {
    if m.world.request_dispatch_changed {
        return Ok(None);
    }
    // A helper borrowing the recursive caller's projected arguments must
    // read them in the same proof. Do not specialize the partial objects
    // as complete values. A recursive edge still needs its own entry.
    if m.native_frame.as_ref().and_then(|frame| frame.projection.as_ref()).is_some_and(|(formal, p)|
        p.graph.saved.as_ref().is_some_and(|s| s.record != call.rid)
            && formal.is_root(&call.receiver) && call.args.iter().any(|arg| formal.borrowed_operand(arg)))
    {
        return Ok(None);
    }
    if let Some(retry) = crate::arrays::objects::tree::Schema::recursive_input(m, call) {
        return Err(retry);
    }
    // Only recursive boundaries rebind changed Array contracts.
    if !m.state.array_contents.is_empty() {
        return invoke_recursive(m, call);
    }
    // Keep path provenance only long enough to see the actual argument of a
    // recursive call. The next pass receives source locations, never ExprIds.
    if let Some((id, site)) = m.last_collection_producer {
        if m.native_frame.is_none() && m.discovered_native_methods.contains(&call.rid)
            && call.args.iter().any(|arg| matches!(m.resolve(arg), Value::Dynamic { id: actual, .. } if id == actual))
        {
            m.native_admission.borrow_mut().observe_recursive_input(site);
        }
    }
    if let Some(invocation) = learned_environment(m, call)? {
        return Ok(Some(invocation));
    }
    while let Some((projection, binding, fields)) = Projection::candidate(m, call) {
        let value = m.resolve(&call.args[0]);
        let signature = header_kind(m, &value).filter(|_| {
            m.expressions.borrow().literal_bytes(&value).is_none()
        });
        if let Some(kind) = signature {
            m.native_admission.borrow_mut().preflights += 1;
            match invoke_with(m, call, Target::Instance(projection, binding, kind, value, fields)) {
                Err(Failure::NeedProjection(demand)) if demand.record == call.rid => {
                    m.native_admission.borrow_mut().learn_binding(&demand)?;
                    if demand.writable {
                        return Ok(None);
                    }
                    continue;
                }
                Ok(Some(invocation)) => {
                    m.native_admission.borrow_mut().admit(call.rid);
                    return Ok(Some(invocation));
                }
                result => return result,
            }
        }
        break;
    }
    if let Some((prefix, formal)) = crate::assignment_prefix::Prefix::candidate(m, call) {
        if let Some((kind, value)) = literal_string_argument(m, &call.args) {
            return invoke_with(m, &formal, Target::Assignment(prefix, kind, value));
        }
    }
    if let Some(target) = string_producer(m, call) {
        return invoke_with(m, call, target);
    }
    if let Some(target) = value_producer(m, call) {
        if let Some(invocation) = invoke_with(m, call, target)? {
            let mut pass = m.native_admission.borrow_mut();
            pass.value_producers_used = true;
            let observe_producer = pass.producer_site_hints.is_some() && pass.dirty && m.native_frame.is_none();
            if observe_producer { crate::load_hints::inputs::inline_policy(); }
            if observe_producer && !pass.compact_request_methods {
                if let (Some(frame), Some(Value::Dynamic { id, types })) = (m.stack.last(), &invocation.result) {
                    if types.contains(Types::NIL) && types.contains(crate::heap_regions::COLLECTIONS) {
                        m.last_collection_producer = Some((*id, (frame.record.id, frame.pc, call.rid)));
                    }
                }
            }
            return Ok(Some(invocation));
        }
    }
    invoke_recursive(m, call)
}

fn invoke_recursive(m: &mut Machine, call: &Call) -> Result<Option<Invocation>, Failure> {
    // An instance-local recursive call can close over a checked projection
    // of the receiver. Require the same read and exit contract as for any
    // other projected body. Keep the inline outer call on its exact inputs.
    let closed = matches!(call.closure, Value::Block { .. })
        && discover(m, call) && lexical::capture(m, call).is_some();
    let projected = call.block == Value::Nil && (call.closure == Value::Nil || closed)
        && call.keywords.iter().all(|(name, _)| matches!(name, Value::Symbol(_)))
        && crate::control_context::active(&m.stack) == Value::Nil
        && m.state.object(&call.receiver).is_ok_and(|o| o.kind == "Instance");
    let mut reads = crate::projection_reads::ArgumentReads::new();
    let mut pending = Vec::new();
    let mut frozen_inputs = BTreeSet::new();
    if projected && (
        m.source_loop.is_some() && m.stack.iter().any(|f| f.record.id == call.rid && f.receiver == call.receiver)
        || !m.suspended_methods.is_empty() && m.native_frame.as_ref().and_then(|f| f.projection.as_ref()).is_some_and(|(f, p)|
            f.is_root(&call.receiver) && p.graph.saved.as_ref().is_some_and(|saved| saved.record == call.rid))
        || m.suspended_methods.iter().any(|(record, owner)| *record == call.rid
            && m.world.owner(&call.receiver, &m.state).as_ref() == Ok(owner))
    ) && saved_fields::Frame::capture(m, call).is_some() {
        use crate::arrays::objects::tree::Schema;
        for (pos, arg) in call.args.iter().enumerate() {
            // A caller can retain the node in a live register as well
            // as a capture. Ignore temporaries that die at this call.
            if m.suspended_methods.is_empty() && !Schema::retained_argument(m, arg) { continue; }
            let Some((field, id, shape)) = Schema::local_children(m, &call.receiver, arg) else { continue };
            if !m.state.runtime_arrays.contains_key(&id) {
                let schema = Schema::same_layout(shape);
                if m.source_loop.as_ref().is_none_or(|outer| id < outer.first_local)
                    || m.iterator_local_start.is_some_and(|first| id < first)
                { return Err(Failure::NeedTreePromotion(Value::Local(id), Box::new(schema))); }
                for action in crate::host_each::Changes::tree(id, schema).prepare_collections(m)? {
                    let Action::Materialize { allocations } = action else {
                        return Err("recursive child array has non-local inputs".into());
                    };
                    pending.extend(allocations);
                }
            }
            reads.entry(pos).or_default().insert(vec![field]);
        }
    }
    if projected && (!reads.is_empty() || (call.args.iter().any(|value| expr::types(value) == Some(Types::INSTANCE))
        && (discover(m, call) || queued_tree_call(m, call) || recursive_block_call(m, call))))
    {
        // A recursive group is solved after the calls creating its
        // specializations have returned. A read discovered on a local
        // argument of an inner call must follow that argument on replay,
        // even when the entry itself received a runtime row.
        if let Some(learned) = m.native_admission.borrow().fields.arguments(call.rid) {
            for (pos, fields) in learned {
                reads.entry(*pos).or_default().extend(fields.iter().cloned());
            }
        }
        let mut paths: BTreeSet<_> = m.native_admission.borrow().fields.paths(call.rid).cloned().collect();
        let saved = saved_fields::Frame::capture(m, call).or_else(|| saved_fields::Frame::inherit(m, call));
        let inherited = m.native_frame.as_ref().and_then(|f| f.projection.as_ref())
            .is_some_and(|(formal, _)| formal.is_root(&call.receiver));
        // A recursive edge may be solved after this activation has left
        // the stack. Forward the same constant inputs on that edge.
        if let Some((formal, projection)) = m.native_frame.as_ref().and_then(|f| f.projection.as_ref()) {
            frozen_inputs.extend(formal.frozen_inputs(call.rid, &projection.graph));
        }
        if let Some(record) = m.records.get(&call.rid) {
            for row in record.instructions.iter().filter(|ins| ins.op == crate::opcode::Opcode::GetIvar) {
                let field = &record.symbols[row.args[1] as usize];
                // Ignore synthetic reads made by the save itself. Keep
                // actual reads discovered by the body on an earlier pass.
                if saved.as_ref().is_some_and(|frame| frame.synthetic_read(field)) { continue; }
                // Only seed directly representable reads. A closure or other
                // unprojectable object on a dead branch need not cross the
                // boundary. A live read still raises NeedProjection below.
                // A partial parent has no evidence for an omitted field.
                // Ask for it on an actual read, not a speculative scan of
                // a branch that might never execute in this activation.
                if m.state.object(&call.receiver)?.ivars.get(field)
                    .map_or(!inherited, |value| !matches!(value, Value::Block { .. }))
                {
                    paths.insert(vec![field.clone()]);
                }
            }
        }
        // A mutually recursive helper can borrow the same projected
        // receiver without pushing another tuple itself. Carry the known
        // scalar keys through that edge, including established misses.
        if saved.is_some() || inherited {
            crate::projection_reads::scalar_keys(&m.state, &call.receiver, &mut paths);
        }
        if saved.is_some() || m.source_loop.is_some() {
            let receiver = m.state.object(&call.receiver)?;
            let (helpers, indirect) = crate::projection_reads::callees::helper_fields(m, call);
            // A reflective send has no lexical callee to preflight. Seed
            // cheap receiver edges together, using the current activation
            // only. No traversal of children, inferred targets or stores.
            if indirect && saved.is_some() && !inherited {
                crate::projection_reads::indirect_inputs(&m.state, &call.receiver, &mut paths,
                    |name| saved.as_ref().is_some_and(|frame| frame.synthetic_read(name)));
            }
            for name in helpers {
                if saved.as_ref().is_some_and(|frame| frame.synthetic_read(&name)) { continue; }
                let Some(value) = receiver.ivars.get(&name) else { continue };
                // A delayed sibling may be reached only after every caller
                // has been analyzed. Pull its helpers' immediate operands
                // and already represented collectors into that first solve.
                if inherited && (matches!(value, Value::Symbol(_) | Value::Bool(_) | Value::Nil | Value::Integer(_))
                    || projected_field(m, value).is_some_and(|(kind, _)| kind.collection()))
                {
                    paths.insert(vec![name]);
                    continue;
                }
                let Value::Local(id) = value else { continue };
                // Hints for literal inputs add no dynamic parameters.
                // An auto-vivifying table must reach the same preheader
                // as other borrowed resources on this activation.
                if crate::projection_reads::literal_collection(&m.state, value)
                    || m.source_loop.as_ref().is_some_and(|stop| *id < stop.first_local)
                        && crate::runtime_hashes::nested::candidate(m, &m.state, *id)
                {
                    paths.insert(vec![name]);
                }
            }
        }
        // A demand for a later local argument of this method does not
        // imply a borrow of the cursor at an entry receiving a stored row.
        let cursor = saved.as_ref().filter(|_| reads.keys().any(|pos|
            call.args.get(*pos).is_some_and(|arg| crate::projection_reads::instance(&m.state, arg))))
            .and_then(|frame| frame.local_cursor(m, &call.receiver));
        if let Some((_, scanner)) = &cursor {
            pending.extend(crate::string_scanner::share_fields(m, scanner)?);
        }
        loop {
            use crate::source_while::Input;
            let mut inputs = BTreeSet::new();
            // Allocate receiver collectors once at the surrounding loop,
            // including their initial prefix. Every recursive activation
            // must append to the same Array.
            if let Some(stop) = &m.source_loop {
                for key in paths.iter().filter_map(|p| p.first()) {
                    if let Some(Value::Local(id)) = m.state.object(&call.receiver)?.ivars.get(key) {
                        if *id < stop.first_local
                            && !m.state.runtime_arrays.contains_key(id) && !m.state.frozen.contains(id)
                            && !m.state.escaped_arrays.contains(id) && m.state.heap.get(id).is_some_and(|o|
                            o.kind == "Array" && o.class == "Array" && o.ivars.is_empty() && o.site.is_empty()
                                && o.data.iter().all(|v| expr::types(&m.resolve(v)).is_some_and(|t|
                                    t.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL))))) {
                            inputs.insert(Input::Array(*id));
                        }
                    }
                }
            }
            // A nested method may borrow a scanner directly without
            // saving it on the receiver stack. Forward the cursor and
            // its shared cells, never a copy of its position. Only one
            // direct field may name this scanner in the projection.
            let mut cursors = BTreeMap::new();
            for name in paths.iter().filter_map(|path| path.first()) {
                let Some(value) = m.state.object(&call.receiver)?.ivars.get(name) else { continue };
                if let Ok(object) = m.state.object(value) {
                    if object.kind != "StringScanner" { continue; }
                    if object.ivars.values().any(|v| request_environment::shared(v).is_none()) {
                        let id = value.local()?;
                        if m.source_loop.as_ref().is_some_and(|stop| id < stop.first_local) {
                            inputs.insert(Input::Cursor(id));
                        }
                        continue;
                    }
                    cursors.insert(name.clone(), value.clone());
                }
            }
            if let Some((name, scanner)) = &cursor { cursors.insert(name.clone(), scanner.clone()); }
            let mut ids = BTreeSet::new();
            for scanner in cursors.values() {
                if !ids.insert(scanner.local()?) || call.args.contains(scanner) {
                    return Err("recursive cursor has multiple projection roots".into());
                }
            }
            for field in paths.iter().filter_map(|p| p.first()) {
                if let Some(Value::Local(id)) = m.state.object(&call.receiver)?.ivars.get(field) {
                    if m.source_loop.as_ref().is_some_and(|stop| *id < stop.first_local)
                        && crate::runtime_hashes::nested::candidate(m, &m.state, *id)
                    {
                        inputs.insert(Input::NestedHash(*id));
                    } else if m.source_loop.as_ref().is_some_and(|stop| *id < stop.first_local)
                        && m.native_admission.borrow().fields.dictionary(call.rid, field)
                        && crate::runtime_hashes::empty_collector(&m.state, *id)
                        && !m.state.frozen.contains(id)
                    {
                        inputs.insert(Input::Dictionary(*id));
                    }
                }
            }
            if !inputs.is_empty() {
                return Err(Failure::NeedLoopInputs(inputs.into_iter().collect()));
            }
            // An omitted input on a partial receiver is not evidence
            // of an absent ivar. Ask its owner before binding the child.
            if inherited {
                let receiver = m.state.object(&call.receiver)?;
                for name in paths.iter().filter_map(|p| p.first()) {
                    if !receiver.ivars.contains_key(name) {
                        m.check_projected_field(&call.receiver, name, false)?;
                    }
                }
            }
            let ordinary = paths.iter().filter(|p| !p.first().is_some_and(|name| cursors.contains_key(name)));
            let blocked = std::cell::Cell::new(None);
            let Some((mut graph, mut fields)) = crate::projection_reads::Graph::recursive(
                &m.state, &call.receiver, ordinary, &call.args, &reads, |value| {
                    let actual = m.resolve(value);
                    runtime_instance(m, &actual).map(|kind| (kind, actual))
                        .or_else(|| projected_field(m, value))
                        .or_else(|| {
                            let id = value.local().ok()?;
                            let o = m.state.heap.get(&id)?;
                            if o.kind != "Hash" || o.class != "Hash" || m.state.frozen.contains(&id)
                                || !crate::hash_defaults::closed(m, &o.default, &call.receiver)
                            { return None; }
                            if let Some(hash) = m.state.runtime_hashes.get(&id) {
                                return projected_field(m, hash);
                            }
                            // Only the unrepresented leaf that stopped this
                            // projection can propose storage. Do not promote
                            // unrelated defaults on other receiver paths.
                            let stop = m.source_loop.as_ref()?;
                            if id < stop.first_local && m.native_frame.is_none()
                                && crate::runtime_hashes::callback_collector(&m.state, id)
                            {
                                stop.store_discovery.as_ref()?;
                                blocked.set(Some(id));
                            }
                            None
                        })
                },
            ) else {
                // Ask the allocating loop only for the missing header. A
                // later write can still refine the contract to an object
                // index, so the other arms need not run to guess the shape.
                if let Some(id) = blocked.get() {
                    return Err(Failure::NeedLoopInputs(vec![Input::CallbackHash(id)]));
                }
                // An earlier sibling may enter recursion before the first
                // store that determines an empty collection's representation.
                // Give other producers a turn once. The next attempt still
                // needs a complete projection and must verify every store.
                if let Some(stop) = m.source_loop.as_ref().filter(|stop|
                    m.native_frame.is_none() && stop.store_discovery.is_none())
                {
                    for path in &paths {
                        let value = path.iter().try_fold(call.receiver.clone(), |at, name| {
                            let o = m.state.object(&at).ok()?;
                            Some(m.resolve(crate::projection_reads::field_value(o, name)?))
                        });
                        if matches!(value, Some(Value::Local(id)) if id < stop.first_local
                            && (crate::runtime_hashes::callback_collector(&m.state, id)
                                || crate::runtime_hashes::empty_collector(&m.state, id)))
                        {
                            return Err(Failure::NeedLoopInputs(vec![Input::DiscoverStores]));
                        }
                    }
                }
                return Err(format!("recursive receiver needs represented fields {paths:?}").into());
            };
            graph.saved = saved.clone();
            for &id in &frozen_inputs {
                graph.borrow_frozen_array(m, id, &mut fields, &mut pending)?;
            }
            if !cursors.is_empty() {
                crate::string_scanner::forget_matches(m);
                for (name, scanner) in &cursors { graph.add_cursor(m, name, scanner, &mut fields)?; }
            }
            let projection = Projection { graph,
                keywords: call.keywords.iter().map(|(name, _)| name.clone()).collect(),
                class: m.state.object(&call.receiver)?.class.clone(),
                field: None, object_inputs: false, environment_argument: false };
            match invoke_with(m, call, Target::RecursiveProjection(projection, fields)) {
                Ok(Some(mut invocation)) if !pending.is_empty() => {
                    let Some(Action::NativeCall { allocations, .. }) = &mut invocation.action else {
                        return Err("missing recursive cursor invocation".into());
                    };
                    allocations.splice(0..0, pending);
                    return Ok(Some(invocation));
                }
                Ok(None) if !pending.is_empty() => return Err("cursor projection was not admitted".into()),
                Err(Failure::NeedProjection(demand)) if demand.record == call.rid
                    && demand.storage.is_some() && demand.function == m.recursive_methods.borrow().functions.len() =>
                {
                    crate::projection_reads::collectors::prepare(m, &call.receiver, demand, &mut pending, &mut frozen_inputs)?;
                }
                Err(Failure::NeedProjection(demand)) if demand.record == call.rid && demand.symbol_store() => {
                    let (id, writes) = crate::projection_reads::symbol_cells::learn(m, &call.receiver, demand)?;
                    if m.source_loop.as_ref().is_some_and(|stop| id < stop.first_local) {
                        return Err(Failure::NeedLoopInputs(writes.into_iter().map(|path| Input::SymbolCell {
                            id, record: call.rid, path,
                        }).collect()));
                    }
                    for path in writes {
                        pending.extend(crate::projection_reads::symbol_cells::prepare(m, id, call.rid, &path)?);
                        paths.insert(path);
                    }
                }
                // The solver has rolled back the speculative group. A
                // demand on a removed sibling belongs to its own record,
                // not to the receiver that opened the solve. A demand on a
                // still-live enclosing frame must keep unwinding to it.
                Err(Failure::NeedProjection(demand)) if demand.record != call.rid && !demand.writable
                    && demand.function >= m.recursive_methods.borrow().functions.len() =>
                {
                    m.native_admission.borrow_mut().learn_binding(&demand)?;
                }
                Err(Failure::NeedProjection(demand)) if demand.record == call.rid && !demand.writable
                    && demand.argument.is_some_and(|pos| reads.entry(pos).or_default().insert(demand.path.clone())) =>
                {
                    m.native_admission.borrow_mut().learn_binding(&demand)?;
                }
                Err(Failure::NeedProjection(mut demand)) if demand.record == call.rid && !demand.writable
                    && demand.argument.is_none() && (paths.insert(demand.path.clone()) || demand.dictionary
                        // A speculative edge in this activation does not
                        // establish the read for a recursive sibling.
                        || !m.native_admission.borrow().fields.paths(call.rid).any(|path| path == &demand.path)) =>
                {
                    if let Some(path) = crate::projection_reads::callees::chained_input(m, &call.receiver, &demand) {
                        // An outer allocation can interrupt this replay.
                        // Carry the access paths across that suspension,
                        // never the selected method or the values.
                        demand.following.push(path);
                    }
                    m.native_admission.borrow_mut().learn_binding(&demand)?;
                    paths.extend(demand.following);
                }
                result => return result,
            }
        }
    }
    if closed && crate::control_context::active(&m.stack) == Value::Nil
        && matches!(call.receiver, Value::Saved(_) | Value::Class(_))
    {
        return invoke_with(m, call, Target::Recursive);
    }
    if !independent(m, call)
        && !(independent_source(m, call)
            && call.args.iter().any(crate::native_arguments::exception))
    {
        return Ok(None);
    }
    // A recursive traversal can have a shared native body for runtime
    // collections and still see exact collections at its other entry sites.
    // Inline an initial call on such a collection so downstream code keeps
    // the known shape. A cycle still goes through native admission.
    if (discovered(m, call.rid) || direct_self_call(m, call))
        && !m.stack.iter().any(|frame| frame.record.id == call.rid)
        && !m.suspended_methods.iter().any(|(record, _)| *record == call.rid)
        && call.args.iter().any(|value| {
            let Value::Local(id) = m.resolve(value) else { return false; };
            m.state.heap.get(&id).is_some_and(|object| object.kind == "Instance"
                && object.ivars.values().any(|v| v.local().ok().is_some_and(|child| m.state.runtime_arrays.contains_key(&child)))
                || !direct_self_call(m, call) && object.kind == object.class && match object.kind.as_str() {
                "Hash" => !m.state.runtime_hashes.contains_key(&id),
                "Array" => !m.state.runtime_arrays.contains_key(&id) && !m.state.escaped_arrays.contains(&id),
                _ => false,
            })
        })
    {
        return Ok(None);
    }
    if !discovered(m, call.rid) && !direct_self_call(m, call) {
        return if discover(m, call) {
            Err(Failure::NeedNativeBoundary(call.rid))
        } else {
            Ok(None)
        };
    }
    invoke_with(m, call, Target::Recursive)
}

#[derive(Clone)]
enum Target {
    Recursive,
    RecursiveProjection(Projection, Vec<Value>),
    Instance(Projection, Binding, Kind, Value, Vec<Value>),
    LearnedEnvironment(EnvironmentCall),
    ProjectedEnvironment(Projection, EnvironmentCall, Vec<Value>, Vec<crate::projection_reads::inputs::Fresh>),
    StringProducer(Kind, Value),
    ValueProducer(Vec<(Kind, Value)>),
    Assignment(crate::assignment_prefix::Prefix, Kind, Value),
}

fn shared_slot(slots: &mut Vec<Value>, value: Value) -> usize {
    slots.iter().position(|old| old == &value).unwrap_or_else(|| {
        slots.push(value);
        slots.len() - 1
    })
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ExceptionSharing {
    Exact,
    ForwardCause,
    KnownCases,
}

fn invoke_with(m: &mut Machine, call: &Call, target: Target) -> Result<Option<Invocation>, Failure> {
    invoke_with_encoding(m, call, target, false, ExceptionSharing::Exact)
}

fn invoke_with_shared_exceptions(
    m: &mut Machine, call: &Call, target: Target,
) -> Result<Option<Invocation>, Failure> {
    if matches!(target, Target::ProjectedEnvironment(..)) {
        let mut errors = call.args.iter().enumerate().filter_map(|(index, arg)| {
            if crate::native_arguments::exception(arg) { Some(arg) } else { exception_array(m, &call.args, index) }
        });
        // A single exception gives the symbolic cause an unambiguous owner.
        // The same rule applies after narrowing a status to a single case.
        let single = errors.next().filter(|_| errors.next().is_none());
        let forward = single.is_some_and(|error| crate::native_arguments::has_cause(m, error));
        let retag = m.expressions.borrow().shared_string_retags;
        let runtime_encoding = retag && matches!(single, Some(Value::Error { message, .. })
            if m.expressions.borrow().encoding(&m.resolve(message)).is_some());
        let known_cases = retag && (m.native_admission.borrow().early_exception_arguments.contains_key(&call.rid)
            || m.native_admission.borrow().partitions.contains_key(&call.rid));
        for (enabled, sharing) in [
            (forward, ExceptionSharing::ForwardCause),
            (known_cases, ExceptionSharing::KnownCases),
            (runtime_encoding, ExceptionSharing::Exact),
        ] {
            if !enabled { continue; }
            // Prove the wider body before publishing the caller's aliases.
            let mut probe = m.clone();
            match invoke_with_encoding(&mut probe, call, target.clone(), runtime_encoding, sharing) {
                Ok(Some(invocation)) => {
                    *m = probe;
                    return Ok(Some(invocation));
                }
                Ok(None) | Err(Failure::Refusal(_)) => {}
                Err(Failure::NeedProjection(_) | Failure::NeedEnvironment(_) | Failure::NeedEnvironmentBatch(_))
                    if sharing == ExceptionSharing::KnownCases => {}
                result => return result,
            }
        }
    }
    invoke_with(m, call, target)
}

fn invoke_with_encoding(
    m: &mut Machine, call: &Call, target: Target, runtime_exception_encoding: bool, sharing: ExceptionSharing,
) -> Result<Option<Invocation>, Failure> {
    let active = crate::control_context::active(&m.stack);
    let recursive_projection = matches!(target, Target::RecursiveProjection(..));
    let recursive = matches!(target, Target::Recursive) || recursive_projection;
    let projected_environment = matches!(target, Target::ProjectedEnvironment(..));
    let exception_arguments = call.args.iter().enumerate().any(|(index, value)|
        crate::native_arguments::exception(value)
        || projected_environment && exception_array(m, &call.args, index).is_some());
    let active_exception = if projected_environment {
        active_exception_argument(m, &call.args, &active)
    } else if exception_arguments {
        call.args.iter().position(|value| value == &active && crate::native_arguments::exception(value))
    } else {
        None
    };
    if crate::native_arguments::exception(&active)
        && !(matches!(target, Target::Recursive) && exception_arguments)
        && !(projected_environment && active_exception.is_some())
    {
        return Ok(None);
    }
    let ambient_independent = active == Value::Nil;
    let environment = matches!(target, Target::LearnedEnvironment(_) | Target::ProjectedEnvironment(..));
    let assignment = match &target { Target::Assignment(prefix, ..) => Some(*prefix), _ => None };
    let string_producer = matches!(target, Target::StringProducer(..)) || assignment.is_some();
    let value_producer = matches!(target, Target::ValueProducer(..));
    let transfer_targets = crate::native_transfers::targets(m);
    let implicit_environment = matches!(&target, Target::ProjectedEnvironment(p, ..) if p.environment_argument);
    let source_arity = if projected_environment && !implicit_environment { call.args.len() } else { 0 };
    let mut environment_inputs = Vec::new();
    let mut environment_seeds = Vec::new();
    let mut field_arguments = Vec::new();
    let mut fresh = Vec::new();
    let (mut projection, binding, projected_arguments, request) = match target {
        Target::Instance(projection, binding, kind, value, fields) => {
            field_arguments = fields;
            (Some(projection), Some(binding), vec![(kind, value)], None)
        }
        Target::ProjectedEnvironment(projection, request, fields, cells) => {
            fresh = cells;
            field_arguments = fields;
            (Some(projection), None, vec![], Some(request))
        }
        Target::StringProducer(kind, value) | Target::Assignment(_, kind, value) =>
            (None, None, vec![(kind, value)], None),
        Target::ValueProducer(arguments) => (None, None, arguments, None),
        Target::LearnedEnvironment(request) => (None, None, vec![], Some(request)),
        Target::RecursiveProjection(projection, fields) => {
            field_arguments = fields;
            (Some(projection), None, vec![], None)
        }
        Target::Recursive => (None, None, vec![], None),
    };
    let mut kinds = Vec::new();
    let mut args = Vec::new();
    let mut allocations = Vec::new();
    let receiver_kind = if crate::runtime_hashes::native_receiver(m, &call.receiver).is_some() {
        let (kind, arg, mut allocate) = heap_argument(m, &call.receiver)?;
        crate::runtime_hashes::native_write_target(m, &arg)?;
        args.push(arg);
        allocations.append(&mut allocate);
        Some(kind)
    } else {
        None
    };
    let mut statuses = Vec::new();
    let mut exception_pointers = Vec::new();
    let mut caller_cause = None;
    let mut store_shape = None;
    let positional = call.args.iter().filter(|_| !environment || projected_environment && !implicit_environment);
    let keywords = call.keywords.iter().filter(|_| recursive_projection).map(|(_, value)| value);
    for (index, value) in positional.chain(keywords).enumerate() {
        let tuple = projected_environment.then(|| exception_array(m, &call.args, index)).flatten().cloned();
        if let Some(error) = tuple.as_ref().or_else(|| crate::native_arguments::exception(value).then_some(value)) {
            let keep_codes = sharing == ExceptionSharing::KnownCases && tuple.is_some();
            let actual = crate::native_arguments::prepare(m, error, &mut allocations, keep_codes)?;
            let status = actual.status.map(|value| shared_slot(&mut statuses, value));
            let alias = shared_slot(&mut exception_pointers, actual.pointer.clone());
            let mut shape = crate::native_arguments::Argument { alias, status, shape: actual.shape };
            if sharing == ExceptionSharing::ForwardCause {
                store_shape = Some(shape.shape.clone());
            }
            if runtime_exception_encoding {
                shape.shape.use_runtime_message_encoding();
            }
            if sharing == ExceptionSharing::ForwardCause {
                let Some(tail) = shape.shape.forward_cause() else { return Ok(None) };
                caller_cause = Some(tail);
            } else if shape.shape.depends_on_caller() {
                // Nested calls may forward the parameter again. An exact
                // read instead requires the owning caller to specialize.
                return Err("native exception argument needs the caller's cause".into());
            }
            kinds.push(if tuple.is_some() { Kind::ExceptionArray(shape) } else { Kind::Exception(shape) });
            args.push(actual.pointer);
            continue;
        }
        let (kind, arg, mut allocate) = if let Some((kind, value)) = projected_arguments.get(index) {
            (kind.clone(), value.clone(), vec![])
        } else if let Some(root) = projection.as_ref().and_then(|p| p.graph.argument_root(index)) {
            (Kind::InstanceArgument(root), Value::Nil, vec![])
        } else if let (true, Value::Symbol(symbol)) = (projected_environment, value) {
            (Kind::LiteralSymbol(symbol.clone()), Value::Nil, vec![])
        } else if let Some(source) = projected_environment
            .then(|| crate::class_union::exception_argument(m, &call.args, index)).flatten()
        {
            (Kind::ExceptionClass(source), Value::Nil, vec![])
        } else if let (true, Value::Class(class)) = (projected_environment, value) {
            (Kind::LiteralClass(class.clone()), Value::Nil, vec![])
        } else if let Some(id) = projected_environment.then(|| saved_argument(m, value)).flatten() {
            (Kind::SavedArgument(id), Value::Nil, vec![])
        } else if let Some(id) = recursive.then(|| crate::string_encoding::saved_name(m, value)).flatten() {
            (Kind::SavedArgument(id), Value::Nil, vec![])
        } else if let Some((kind, value)) = projected_environment.then(|| {
            literal_string_argument(m, std::slice::from_ref(value)).filter(|(kind, _)|
                matches!(kind, Kind::LiteralBytes { bytes, .. } if bytes.len() == 1))
        }).flatten() {
            (kind, value, vec![])
        } else {
            let (kind, argument, allocate) = argument(m, value, projected_environment.then_some((call.rid, index)))?;
            heap_strings::store(m, Slot::Argument(call.rid, index), &argument);
            // The native parameter uses the original runtime String header.
            // Appending a non-ASCII suffix can change the encoding of an
            // ASCII prefix just as force_encoding can. Both operations need
            // a borrowed header, including across recursive calls.
            let uses_retag = m.records.get(&call.rid).is_some_and(|record|
                record.symbols.iter().any(|symbol| matches!(symbol.as_str(), "force_encoding" | "<<" | "concat")));
            let kind = match kind {
                Kind::Bytes { types, .. } | Kind::BytesWithRuntimeEncoding { types, .. }
                    if recursive && !m.pure_array_callback && uses_retag
                        && types.contains(Types::BYTES) => retaggable_argument(m, &argument, types),
                Kind::BytesWithRuntimeEncoding { types: Types::BYTES, .. }
                    if recursive && !m.pure_array_callback => Kind::RetaggableBytes(Types::BYTES),
                other => other,
            };
            (kind, argument, allocate)
        };
        kinds.push(kind);
        args.push(arg);
        allocations.append(&mut allocate);
    }
    let distinct_exception_roots = exception_pointers.iter().enumerate().all(|(index, left)|
        exception_pointers[..index].iter().all(|right| crate::shared_exceptions::distinct(m, left, right)));
    if let Some(request) = request {
        let (header_kinds, values): (Vec<_>, Vec<_>) = request.arguments.into_iter().unzip();
        kinds.extend(header_kinds);
        args.extend(values);
        environment_inputs = request.inputs;
        environment_seeds = request.seeds;
    }
    // At the entry we can bind the effect to a concrete cause. Erase
    // previous tags only for a trial with an opaque destination. Reading
    // the old value declines this trial and retains the ordinary proof.
    if caller_cause.is_some() && m.native_frame.is_none() {
        for input in &mut environment_inputs {
            if let Input::Cell(key, domain, _) = input {
                if domain.types.subset(Types::OPTIONAL_BYTES) {
                    *input = Input::ExceptionSlot(key.clone());
                }
            }
        }
    }
    let sample = if let Some(p) = projection.as_mut().filter(|_| projected_environment && receiver_kind.is_none()) {
        input_sets::Sample::prepare(m, call, p, &mut field_arguments, &fresh, &mut kinds, &args,
            &environment_inputs, active_exception, distinct_exception_roots,
            !exception_arguments || ambient_independent, &transfer_targets)?
    } else { None };
    let lexical = if recursive && call.closure != Value::Nil {
        let Some(environment) = lexical::capture(m, call) else { return Ok(None) };
        Some(environment)
    } else { None };
    let reload = if let Some(env) = &lexical {
        env.arguments(m, call, &mut kinds, &mut args, &mut allocations)?
    } else { vec![] };
    let field_inputs = args.len()..args.len() + field_arguments.len();
    let mut incoming_cases = None;
    let mut shared_early_exception = false;
    if let Some(projection) = &projection {
        kinds.extend(projection.graph.parameters.iter().cloned());
        args.extend(field_arguments);
        if projected_environment && sharing == ExceptionSharing::KnownCases {
            let admission = m.native_admission.borrow();
            if let Some(groups) = admission.partitions.get(&call.rid) {
                incoming_cases = groups.bind(m, &mut kinds[..source_arity], &mut statuses);
                shared_early_exception = incoming_cases.is_some();
            }
            if let Some(groups) = admission.early_exception_arguments.get(&call.rid) {
                shared_early_exception |= share_exception_argument(
                    groups, projection, &environment_inputs, &mut kinds, &mut statuses,
                );
            }
        }
    }
    if sharing == ExceptionSharing::KnownCases && !shared_early_exception {
        return Ok(None);
    }
    let share_recursive_bytes = recursive && direct_self_call(m, call)
        && kinds.iter().any(Kind::collection) && kinds.iter().any(|kind| kind.bytes().is_some())
        && !m.native_admission.borrow().recursive_byte_sharing_disabled;
    if share_recursive_bytes {
        // The String and nil use the same native argument representation.
        // Keep the original reference and prove the body with its widened
        // types, including a runtime encoding when it is already supported.
        let runtime_encoding = m.expressions.borrow().shared_string_retags;
        // The entry and its recursive calls can see the same String via
        // different aliases. Borrow its live header at both boundaries,
        // including when this call happens to know its encoding.
        let mut widened = false;
        for kind in &mut kinds {
            let shared = match *kind {
                Kind::RetaggableBytes(_) | Kind::Bytes { .. } | Kind::BytesWithRuntimeEncoding { .. }
                    if runtime_encoding => Kind::RetaggableBytes(Types::OPTIONAL_BYTES),
                Kind::Bytes { encoding, .. } =>
                    Kind::Bytes { types: Types::OPTIONAL_BYTES, encoding },
                _ => continue,
            };
            widened |= *kind != shared;
            *kind = shared;
        }
        if widened {
            m.native_admission.borrow_mut().recursive_byte_sharing_used = true;
        }
    }
    let offset = usize::from(receiver_kind.is_some());
    for (kind, value) in kinds.iter().zip(&args[offset..]) {
        if let Some(formal) = kind.bytes() {
            if !crate::native_byte_facts::accepts(formal, expr::types(value)) {
                return Err("native argument has an incompatible String domain".into());
            }
        }
    }
    if receiver_kind.is_none() && m.native_frame.as_ref().is_some_and(|frame| frame.receiver.is_some())
        && kinds.iter().any(|kind| matches!(kind, Kind::Params | Kind::Heap(..) | Kind::FreshHeap(..)))
    {
        return Err("recursive collection call has an unproved mutation target".into());
    }
    let status_count = statuses.len();
    let known_input_tag = if let [tag] = statuses.as_slice() {
        m.resolve(tag).small().ok().and_then(|tag| u32::try_from(tag).ok())
    } else {
        None
    };
    let Some(saved_arrays) = crate::symbolic::join::SavedArrays::capture(m, &args) else {
        return Ok(None);
    };
    let status_start = args.len();
    args.extend(statuses);
    let mut excluded_objects = im_rc::HashSet::new();
    {
        excluded_objects.extend(m.state.forbidden_saved_reads.iter()
            .filter(|value| !matches!(value, Value::Local(_))).cloned());
        for (owner, fields) in &m.state.world_ivars {
            crate::state::snapshot::Exclusions::exclude_overlay(&mut excluded_objects, owner, fields.keys());
        }
        excluded_objects.extend(
            m.state.aliases.keys()
                .filter(|key| matches!(key, Value::Saved(id) if m.world.objects[id]["frozen"] != true
                    && !((environment || string_producer || recursive_projection) && m.saved_unchanged(*id))))
                .cloned(),
        );
    }
    let share_saved_contract = share_recursive_bytes || value_producer
        && matches!(kinds.as_slice(), [Kind::BytesWithRuntimeEncoding { valid: false, .. },
            Kind::LiteralBytes { bytes, .. }] if bytes.len() == 1);
    if share_saved_contract {
        observe_restart_admission(m, call.rid);
        if let Some(exclusions) = m.native_admission.borrow().recursive_saved_exclusions(call.rid) {
            excluded_objects.extend(exclusions.iter().cloned());
        }
    }
    for kind in &kinds {
        if let Kind::SavedArgument(id) = kind {
            let reference = Value::Saved(*id);
            if saved_empty_array(m, &reference) == Some(*id) {
                excluded_objects.remove(&reference);
            }
        }
    }
    let compatible = |f: &Function| {
        f.rid == call.rid && f.lexical == lexical && f.saved_arrays == saved_arrays
            && f.entry == call.entry
            && f.receiver_kind == receiver_kind
            && (f.projection == projection || projected_environment && f.body.is_some()
                && f.projection.as_ref().zip(projection.as_ref()).is_some_and(|(formal, actual)|
                    formal.class == actual.class && formal.field == actual.field
                    && formal.object_inputs == actual.object_inputs
                    && formal.environment_argument == actual.environment_argument
                    && formal.keywords == actual.keywords
                    && formal.graph.accepts_cells(&actual.graph, m, &args[field_inputs.clone()], |slot, domain| {
                        f.parameters.get(field_inputs.start + slot).is_some_and(|&id| f.cell_demands.permits(id, domain))
                    })))
            && f.environment == environment
            && f.environment == environment
            && f.source_arity == source_arity
            && f.environment_inputs == environment_inputs
            && f.assignment == assignment
            && f.string_producer == string_producer
            && f.value_producer == value_producer
            && f.transfer_targets == transfer_targets
            && (receiver_kind.is_some() || projection.is_some() || f.receiver == call.receiver)
            && f.active_exception == active_exception
            && f.distinct_exception_roots == distinct_exception_roots
            && (!exception_arguments || f.ambient_independent == ambient_independent)
    };
    let (found, previous_exclusions) = {
        let registry = m.recursive_methods.borrow();
        let mut matches = registry.functions.iter().filter(|f| f.kinds == kinds && compatible(f));
        let first = matches.next();
        // Only a closed body can prove that an additional change to
        // the caller's snapshot is irrelevant, including in its callees.
        let accepts_snapshot = |f: &Function| excluded_objects.is_subset(&f.excluded_objects)
            || f.body.is_some() && f.snapshot_reads.permits(&f.excluded_objects, &excluded_objects);
        let found = first.into_iter().chain(matches)
            .find(|f| accepts_snapshot(f)).map(|f| f.id);
        // A body receiving just one tree cannot compare it with another
        // input tree. Share completed code for the same logical layout.
        // During a solve also coalesce sibling jobs before they start.
        // Never redirect a backedge into an active or provisional body.
        let found = found.or_else(|| {
            if !recursive_projection || kinds.iter().any(|k| matches!(k, Kind::TreeCollection(..))) { return None; }
            let mut rows = kinds.iter().enumerate().filter_map(|(i, kind)| match kind {
                Kind::RuntimeInstance(shape, layout, fields) => Some((i, shape, layout, fields)),
                _ => None,
            });
            let (slot, shape, layout, fields) = rows.next()?;
            if rows.next().is_some() { return None; }
            let arena = m.expressions.borrow();
            let collector = |row: ExprId| matches!(arena.nodes.get(row.0 as usize),
                Some(Expr::CollectionSlot { values: Some(Types::INSTANCE), .. }));
            if !collector(shape.rows) { return None; }
            registry.functions.iter().find(|f| {
                f.kinds.len() == kinds.len() && compatible(f) && accepts_snapshot(f)
                    && matches!(&f.kinds[slot], Kind::RuntimeInstance(other, prior, inputs)
                        if inputs == fields && other.member == shape.member && prior == layout && collector(other.rows)
                            && arena.object_rows.get(&other.rows) == Some(prior)
                            && if registry.solving {
                                // Both collectors must belong to the same
                                // iteration of the current caller. Any new
                                // field demand invalidates the enclosing
                                // proof and reruns its original producers.
                                f.passes == 0 && f.body.is_none()
                                    && m.native_frame.as_ref().is_some_and(|caller|
                                        f.id > caller.function && (other.rows.0 as usize) >= caller.first_expression
                                            && (shape.rows.0 as usize) >= caller.first_expression)
                                    && arena.scopes.get(&shape.rows).is_some_and(|scope|
                                        arena.scopes.get(&other.rows) == Some(scope))
                            } else { f.body.is_some() })
                    && f.kinds[..slot] == kinds[..slot] && f.kinds[slot + 1..] == kinds[slot + 1..]
            }).map(|f| f.id)
        });
        let found = found.or_else(|| {
            if !projected_environment || !exception_arguments {
                return None;
            }
            registry.functions.iter().find(|f| {
                f.body.is_some() && f.kinds.len() == kinds.len() && compatible(f)
                    && accepts_snapshot(f)
                    && f.kinds.iter().zip(&kinds).all(|(formal, actual)| formal.accepts_exception_encoding(actual))
            }).map(|f| f.id)
        });
        if let Some(census) = &m.profile_run.methods {
            let reason = if found.is_some() {
                "native signature matched"
            } else if first.is_some() {
                "native signature: excluded saved objects"
            } else if registry.functions.iter().any(&compatible) {
                "native signature: argument kinds"
            } else if registry.functions.iter().any(|f| f.rid == call.rid) {
                "native signature: receiver or call context"
            } else {
                "native signature: no body in registry"
            };
            if let Some(record) = m.records.get(&call.rid) { census.borrow_mut().decision(record, reason); }
        }
        let previous = first.filter(|_| found.is_none() && share_saved_contract)
            .map(|f| f.excluded_objects.clone());
        (found, previous)
    };
    if let Some(previous) = previous_exclusions {
        m.native_admission.borrow_mut().share_recursive_saved_exclusions(
            call.rid, &previous, &mut excluded_objects,
        );
    }
    let mut attempt = None;
    let id = if let Some(id) = found {
        id
    } else {
        if let Some(trace) = &m.trace_log {
            trace.native_signature(call.rid, || {
                let registry = m.recursive_methods.borrow();
                let previous = registry.functions.iter().filter(|f| f.rid == call.rid);
                let differences = previous.map(|f| serde_json::json!({
                    "id": f.id,
                    "receiver_matches": f.receiver == call.receiver,
                    "projection_matches": f.projection == projection,
                    "inherited_matches": f.active_exception == active_exception,
                    "ambient_matches": f.ambient_independent == ambient_independent,
                    "throw_matches": f.transfer_targets == transfer_targets,
                    "changed_arguments": f.kinds.iter().zip(&kinds).enumerate()
                        .filter_map(|(index, (old, new))| (old != new).then_some(index)).collect::<Vec<_>>(),
                    "inputs_match": f.environment_inputs == environment_inputs,
                    "kinds_match": f.kinds == kinds,
                    "excluded_added": excluded_objects.iter().filter(|value| !f.excluded_objects.contains(*value)).count(),
                    "excluded_removed": f.excluded_objects.iter().filter(|value| !excluded_objects.contains(*value)).count(),
                })).collect::<Vec<_>>();
                serde_json::json!({
                    "irep": call.rid, "entry": call.entry, "next_id": registry.functions.len(),
                    "kinds": format!("{kinds:?}"), "differences": differences,
                })
            });
        }
        // A source method may specialize repeatedly, without preventing
        // independent methods from being emitted. Event IDs impose the
        // application-wide representation limit. Every build still charges
        // the common analysis work budget.
        let signature_limit = {
            let registry = m.recursive_methods.borrow();
            registry.functions.len() >= crate::return_region::NATIVE_EVENT_FUNCTIONS
                || registry.functions.iter().filter(|f| f.rid == call.rid)
                    .nth(SOURCE_SIGNATURE_LIMIT - 1).is_some()
        };
        if projection.is_some() || environment || string_producer || value_producer {
            let signature = RejectedProjection {
                saved_arrays: saved_arrays.clone(),
                record: call.rid, entry: call.entry.clone(), projection: projection.clone(),
                environment_receiver: ((environment && projection.is_none())
                    || string_producer || value_producer).then(|| call.receiver.clone()),
                environment,
                source_arity,
                environment_inputs: environment_inputs.clone(),
                assignment,
                string_producer,
                value_producer,
                transfer_targets: transfer_targets.clone(),
                arguments: kinds.clone(),
                active_exception,
                distinct_exception_roots,
                ambient_independent,
                excluded_objects: excluded_objects.clone(),
            };
            let registry = m.recursive_methods.borrow();
            if signature_limit { return Ok(None); }
            crate::load_hints::inputs::projection(&signature);
            if registry.rejected_projections.contains(&signature)
                || registry.rejected_projections.iter().filter(|rejected| rejected.record == call.rid)
                    .nth(SOURCE_SIGNATURE_LIMIT - 1).is_some()
            {
                return Ok(None);
            }
            attempt = Some((signature, m.expressions.borrow().nodes.len(), m.heap_strings.borrow().clone()));
        }
        if signature_limit {
            return Err("recursive signature budget".into());
        }
        let outer_scope = m.expressions.borrow_mut().scope.take();
        let (mut parameters, mut arguments): (Vec<_>, Vec<_>) =
            kinds.iter().map(|k| formal(m, k)).unzip();
        let statuses: Vec<_> = (0..status_count).map(|_| {
            let (id, value) = formal(m, &Kind::Int);
            parameters.push(id);
            value
        }).collect();
        let mut exception_views: Vec<(crate::native_arguments::Argument, Value)> = Vec::new();
        for (index, value) in arguments.iter_mut().enumerate() {
            if let Kind::Exception(shape) | Kind::ExceptionArray(shape) = &kinds[index] {
                if let Some((_, existing)) = exception_views.iter().find(|(key, _)| key == shape) {
                    *value = existing.clone();
                } else {
                    let status = shape.status.map(|slot| statuses[slot].clone());
                    *value = shape.shape.formal(m, status, value.clone());
                    exception_views.push((shape.clone(), value.clone()));
                }
            }
            if let Kind::FreshHeap(_, domains) = &kinds[index] {
                m.expressions.borrow_mut().set_heap_regions(value, domains.clone());
            }
            if matches!(kinds[index], Kind::Heap(..) | Kind::FreshHeap(..)) {
                heap_strings::annotate(&mut m.expressions.borrow_mut(), value, Slot::Argument(call.rid, index));
            }
        }
        for (index, kind) in kinds.iter().enumerate() {
            if let Kind::ExceptionClass(source) = kind {
                arguments[index] = crate::class_union::exception_class(m, &arguments[*source]);
            }
        }
        let receiver = if let Some(kind) = &receiver_kind {
            let (parameter, receiver) = formal(m, kind);
            parameters.insert(0, parameter);
            if let Kind::FreshHeap(_, domains) = kind {
                m.expressions.borrow_mut().set_heap_regions(&receiver, domains.clone());
            }
            receiver
        } else if projection.is_none() {
            call.receiver.clone()
        } else {
            Value::Nil
        };
        let store_tag = environment_inputs.iter().any(|input| matches!(input, Input::ExceptionSlot(_)))
            .then(|| formal(m, &Kind::Int).0);
        let trace_id = ExprId(m.expressions.borrow().nodes.len() as u32);
        let trace = m.expressions.borrow_mut().fresh(
            Expr::ArrayParameter {
                element: Types::BYTES,
                encoding: Some(Encoding::Utf8),
                valid: true,
            },
            Types::ARRAY,
        );
        parameters.push(trace_id);
        m.expressions.borrow_mut().scope = outer_scope;
        let mut registry = m.recursive_methods.borrow_mut();
        let id = registry.functions.len();
        let incarnation = registry.next_incarnation;
        registry.next_incarnation += 1;
        let cell_demands = cell_demands::Demands::new(projection.iter()
            .flat_map(|p| p.graph.integer_cells())
            .map(|slot| parameters[field_inputs.start + slot]));
        registry.functions.push(Function {
            lexical,
            saved_arrays,
            cell_demands,
            id,
            incarnation,
            rid: call.rid,
            receiver,
            receiver_kind,
            projection,
            environment,
            source_arity,
            environment_inputs,
            environment_used: Default::default(),
            assignment,
            string_producer,
            value_producer,
            transfer_targets,
            entry: call.entry.clone(),
            kinds,
            active_exception,
            distinct_exception_roots,
            ambient_independent,
            excluded_objects,
            snapshot_reads: Default::default(),
            parameters,
            arguments,
            trace,
            summary: Summary::default(),
            returns_by_input: Default::default(),
            body: None,
            array_writes: None, cell_writes: None, hash_writes: None, hash_insertions: None,
            body_entry_expression: None,
            private_string_parameters: BTreeSet::new(),
            postconditions: Default::default(), binding_postconditions: Default::default(),
            store_tag, forwarded_stores: Default::default(),
            proof: None,
            passes: 0,
            visits: 0,
        });
        id
    };
    let needs_build = {
        let registry = m.recursive_methods.borrow();
        registry.functions[id].body.is_none()
            && (!registry.solving || (attempt.is_some()
                && (binding.is_some() || environment || value_producer)))
    };
    if needs_build && !attempt.as_ref().is_some_and(|(_, start, _)| retry::restore(m, id, *start)) {
        if let Err(error) = build(m, id) {
            if matches!(error, Failure::NeedTreePromotion(..) | Failure::NeedArrayPromotion(..) | Failure::NeedLoopInputs(_) | Failure::NeedHashPromotion(..) | Failure::NeedHashBatch(_) | Failure::NeedHashCopyDomain(_)) {
                // The enclosing loop may retry with a broader layout without
                // restarting this pass. Discard the unfinished call graph.
                m.recursive_methods.borrow_mut().functions.truncate(id);
                return Err(error);
            }
            if environment && matches!(error, Failure::Budget(_)) {
                let registry = m.recursive_methods.borrow();
                let function = &registry.functions[id];
                if function.projection.is_none() && function.environment_inputs.iter().any(|input|
                    matches!(input, Input::Cell(_, domain, _) if domain.broad_exception_domain()))
                {
                    // This proof exceeded the budget with the wide contract.
                    // On the next pass keep that call inline, leaving narrower
                    // contracts and unrelated callees eligible for extraction.
                    m.native_admission.borrow_mut().decline_wide_environment(call.rid);
                }
            }
            if let Some(trace) = &m.trace_log {
                if matches!(error, Failure::Budget(_) | Failure::Refusal(_)) {
                    trace.native_rejection(call, || format!("{error:?}"));
                }
            }
            if string_producer
                || environment && m.recursive_methods.borrow().functions[id].projection.is_some()
            {
                let mut registry = m.recursive_methods.borrow_mut();
                if !matches!(error, Failure::NeedProjection(_) | Failure::NeedEnvironment(_) | Failure::NeedEnvironmentBatch(_)) {
                    *registry.rack_rejections.entry(format!("{error:?}")).or_default() += 1;
                }
            }
            let local_budget = (environment || string_producer || value_producer)
                && matches!(&error, Failure::Budget(_))
                && {
                    let registry = m.recursive_methods.borrow();
                    registry.visits < registry.budget
                };
            let dependency_demand = matches!(&error, Failure::NeedEnvironment(_) | Failure::NeedEnvironmentBatch(_) | Failure::NeedProjection(_));
            if let Some((signature, expression_start, heap_strings)) =
                attempt.filter(|_| matches!(&error, Failure::Refusal(_)) || local_budget || dependency_demand)
            {
                let bound_tags = matches!(&error, Failure::NeedEnvironmentBatch(batch)
                    if batch.function == id && batch.only_adds_bound_exception_tags(m));
                let local = match &error {
                    Failure::NeedEnvironment(d) => d.function == id,
                    Failure::NeedEnvironmentBatch(d) => d.function == id && !bound_tags,
                    Failure::NeedProjection(d) => d.function == id && projected_environment,
                    _ => false,
                };
                if shared_early_exception || !local || !retry::rollback(m, id, expression_start) {
                    m.expressions.borrow_mut().truncate(expression_start);
                }
                *m.heap_strings.borrow_mut() = heap_strings;
                crate::load_hints::inputs::heap_rollback();
                let mut registry = m.recursive_methods.borrow_mut();
                registry.functions.truncate(id);
                // Neither a speculative union nor a tag missing from an
                // existing entry cell requires replaying the entire entry.
                // Keep this signature inline. A different cell domain or
                // argument shape gets its own proof.
                if !dependency_demand || shared_early_exception || bound_tags {
                    if recursive_projection { return Err(error); }
                    registry.rejected_projections.push(signature);
                    return Ok(None);
                }
                return Err(error);
            }
            return Err(error);
        }
    }
    if binding.is_some() || environment || value_producer {
        let registry = m.recursive_methods.borrow();
        if !crate::native_admission::proven(id, &m.records, &registry.functions, true) {
            if let Some(trace) = &m.trace_log {
                trace.native_rejection(call, || "native call did not establish a closed body proof".into());
            }
            return Ok(None);
        }
    }
    if let Some(sample) = sample {
        let mut registry = m.recursive_methods.borrow_mut();
        let Registry { functions, input_samples, .. } = &mut *registry;
        input_samples.add(sample, &functions[id]);
    }
    if shared_early_exception {
        m.native_admission.borrow_mut().early_exception_sharing_used = true;
    }
    let (summary, native_receiver, environment_used, direct_constant) = {
        let registry = m.recursive_methods.borrow();
        let function = &registry.functions[id];
        retry::observe_call(&registry, id);
        // A folded call still depends on snapshot reads. An open recursive
        // edge has no complete read set, so keep the strict contract.
        m.state.forbidden_saved_reads.include_callee(function.body.as_ref().map(|_| &function.snapshot_reads));
        cell_demands::Demands::forward(m, function, &args);
        if let Some(reads) = &m.native_dependencies {
            if function.body.is_none() {
                reads.borrow_mut().note(id, function);
            } else {
                reads.borrow_mut().published_call = true;
            }
        }
        let receiver = function.receiver_kind.as_ref().map(|_| m.world.runtime_classes.class(&function.receiver).to_owned());
        let mut summary = function.summary.clone();
        // Query a closed body only when a caller can use a narrower
        // result. Refining this copy leaves the recursive summary intact.
        if let Some((binding, body)) = incoming_cases.as_ref().zip(function.body.as_ref())
            .filter(|_| summary.types.count_ones() > 1)
        {
            let result = function.returns_by_input.get_or_init(||
                partitions::Returns::analyze(function, body).map(Rc::new));
            if let Some(result) = result {
                summary.types = result.narrow(&binding.tags, summary.types);
            }
        }
        // Bind only the call site's copy. The cached summary is parametric
        // even when a fresh exception wraps the original one several times.
        if let Some(actual) = &caller_cause {
            for error in &mut summary.errors {
                if let Some(shape) = &mut error.cause {
                    shape.bind_cause(actual);
                }
            }
        }
        summary.keeps_string_arguments_private &= function.body.is_some();
        // A closed source body with a literal exit has no runtime work.
        // Preserve caller-side materialization and native boundary effects.
        let direct_constant = allocations.is_empty() && environment_seeds.is_empty()
            && assignment.is_none() && binding.is_none()
            && summary.errors.is_empty() && summary.throws().next().is_none()
            && summary.normal_causes.as_slice() == [vec![]]
            && partitions::constant_exit(function).is_some();
        (summary, receiver, function.environment_used.clone(), direct_constant)
    };
    if let Some(value) = summary.constant.clone().filter(|_| direct_constant) {
        return Ok(Some(Invocation {
            reload: vec![], action: None, result: Some(value), errors: vec![], throws: vec![], normal_hash_writes: vec![], normal_binding_writes: vec![],
            first_normal_status: None,
            binding: None, assignment: None,
            normal_causes: vec![],
        }));
    }
    for (index, key, value, encoding) in environment_seeds {
        if !environment_used.contains(key.as_ref()) {
            continue;
        }
        let seed = request_environment::prepare(m, &key, value, encoding);
        args[source_arity + index] = request_environment::shared(&seed.binding).ok_or("native environment cell")?.0.clone();
        m.state.env_presence.remove(&seed.key);
        m.state.env.insert(seed.key, seed.binding);
        if expr::types(&seed.initial).is_some_and(|types| types.contains(Types::BYTES)) {
            m.expressions.borrow_mut().note_string_escape(&seed.initial);
            m.state.escaped_bytes.insert(seed.initial);
        }
        allocations.push(seed.allocation);
    }
    if let Some(shape) = store_shape {
        let stores = m.recursive_methods.borrow().functions[id].forwarded_stores.clone();
        if !stores.is_empty() {
            let tag = request_environment::bind_store(m, &stores, shape)?;
            args.push(Value::int(i64::from(tag)));
        }
    }
    let writes = crate::effect_properties::HeapWrites::native(&m.recursive_methods.borrow().functions, id);
    if writes.strings {
        crate::string_replace::invalidate_write(m, writes.string_tags);
    }
    if environment && m.recursive_methods.borrow().functions[id].projection.is_some() {
        crate::runtime_hashes::forget_frozen_checks(m);
    }
    if writes.hashes {
        m.iterator_hash_reads.after_native_write(&m.recursive_methods.borrow().functions, id, &args, &m.expressions.borrow());
    }
    if writes.arrays {
        crate::array_facts::after_native_call(&mut m.array_facts, &m.expressions.borrow(),
            &m.recursive_methods.borrow().functions, id, &args, writes.fields);
    }
    if binding.is_none() && !summary.keeps_string_arguments_private {
        let registry = m.recursive_methods.borrow();
        let function = &registry.functions[id];
        let first = usize::from(native_receiver.is_some());
        for (index, value) in args.iter().enumerate() {
            if function.body.is_some() && function.private_string_parameters.contains(&(index + first)) {
                continue;
            }
            if expr::types(value).is_some_and(|t| t.contains(Types::BYTES)) {
                m.expressions.borrow_mut().note_string_escape(value);
                m.state.escaped_bytes.insert(value.clone());
            }
        }
    }
    if recursive_projection {
        m.forget_array_reads();
        m.iterator_hash_reads.clear();
    }
    let normal_binding_writes = m.recursive_methods.borrow().functions[id].binding_postconditions.bind(&m.expressions.borrow(), &args);
    let normal_hash_writes = m.recursive_methods.borrow().functions[id].postconditions.bind(&args);
    let bind_causes = |effects: &[crate::shared_exceptions::CauseWrite]| {
        effects.iter().map(|effect| effect.bind(m, &args, &call.args, native_receiver.is_some()))
            .collect::<Result<Vec<_>, _>>()
    };
    let normal_causes = summary.normal_causes.iter().map(|writes| bind_causes(writes))
        .collect::<Result<Vec<_>, _>>()?;
    let raised_errors: Vec<_> = summary.errors.iter()
        .filter(|error| incoming_cases.as_ref().zip(error.input_tags.as_ref())
            .is_none_or(|(binding, allowed)| !binding.tags.is_disjoint(allowed)))
        .filter(|error| known_input_tag.zip(error.input_tags.as_ref())
            .is_none_or(|(tag, allowed)| allowed.contains(&tag)))
        .map(|error| (error.status, error)).collect();
    let cause_writes = raised_errors.iter().map(|(_, error)| bind_causes(&error.cause_writes))
        .collect::<Result<Vec<_>, _>>()?;
    if summary.writes_lexical_match { lexical::invalidate_match(m, call)?; }
    let trace = crate::backtrace_values::call_trace(m)?;
    let mut arena = m.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    let payload = arena.fresh(
        Expr::NativeValue {
            event,
            field: 0,
            encoding: summary.encoding,
            hash_values: summary.hash_values,
            array_values: summary.array_values,
            dense_array: summary.dense_array,
            fresh_string: summary.fresh_string,
        },
        Types(summary.types),
    );
    if let Some(domains) = summary.heap_regions.clone().filter(|_| !summary.unknown_collection_result) {
        arena.set_heap_regions(&payload, domains);
    }
    if let Some(shape) = &summary.array_shape {
        m.array_facts.install_native_return(&payload, shape.clone(), event, &args, &allocations, &mut m.iterator_hash_reads);
    }
    if let Some(keys) = &summary.hash_keys {
        m.iterator_hash_reads.set_bound(payload.clone(), keys.clone());
    }
    if summary.types & Types::BYTES.0 != 0 {
        heap_strings::annotate(&mut arena, &payload, Slot::Return(call.rid));
    }
    let status = arena.fresh(
        Expr::NativeValue {
            event,
            field: 1,
            encoding: None,
            hash_values: None,
            array_values: None,
            dense_array: false, fresh_string: false,
        },
        Types::INT,
    );
    let first_normal_status = (summary.types != 0).then(|| arena.intern(
        Expr::NativeErrorIn { status: status.clone(), accepted: vec![summary.normal_status(0)] }, Types::BOOL,
    ));
    let normal_causes = normal_causes.into_iter().enumerate().map(|(index, writes)| {
        let test = (index > 0).then(|| arena.intern(
            Expr::NativeErrorIn { status: status.clone(), accepted: vec![summary.normal_status(index)] },
            Types::BOOL,
        ));
        (test, writes)
    }).rev().collect();
    let home = lexical::home(m, call);
    let throws = summary.throws().map(|(code, tag, payload)| {
        let test = arena.intern(Expr::NativeErrorIn { status: status.clone(), accepted: vec![code] }, Types::BOOL);
        let value = if payload.types == Types::NIL {
            Value::Nil
        } else {
            let result = arena.fresh(Expr::NativeValue {
                event, field: 0, encoding: payload.encoding, array_values: payload.array_values,
                hash_values: payload.hash_values, dense_array: false, fresh_string: false,
            }, payload.types);
            if let Some(regions) = payload.regions.clone().filter(|_| !payload.unknown_regions) {
                arena.set_heap_regions(&result, regions);
            }
            if let Some(shape) = &payload.array_shape {
                m.array_facts.install_native_return(&result, shape.clone(), event, &args, &allocations, &mut m.iterator_hash_reads);
            }
            if payload.types.contains(Types::BYTES) {
                heap_strings::annotate(&mut arena, &result, Slot::Return(call.rid));
            }
            result
        };
        let (kind, target) = match tag {
            crate::native_transfers::Exit::Tag(tag) => ("throw", Value::Symbol(tag.clone())),
            crate::native_transfers::Exit::Home => ("nonlocal_return", home.clone().ok_or("missing lexical caller")?),
        };
        Ok((test, Value::Transfer { kind: kind.into(), target: Box::new(target), value: Box::new(value) }))
    }).collect::<Result<Vec<_>, Failure>>()?;
    let mut errors = Vec::new();
    if !raised_errors.is_empty() {
        let backtrace = arena.fresh(
            Expr::NativeValue {
                event, field: 3, encoding: None, hash_values: None,
                array_values: None, dense_array: false, fresh_string: false,
            },
            Types::ARRAY,
        );
        let pointer = arena.fresh(
            Expr::NativeValue {
                event, field: 4, encoding: None, hash_values: None,
                array_values: None, dense_array: false, fresh_string: false,
            },
            Types(0),
        );
        let mut messages = Vec::new();
        let alternatives: Vec<_> = raised_errors.iter().map(|&(code, raised)| {
            let shape = (raised.encoding, raised.frozen_message);
            let message = if let Some((_, message)) = messages.iter().find(|(key, _)| *key == shape) {
                Value::clone(message)
            } else {
                let message = arena.fresh(
                    Expr::NativeValue {
                        event, field: 2, encoding: raised.encoding, hash_values: None,
                        array_values: None, dense_array: false, fresh_string: false,
                    },
                    Types::BYTES,
                );
                if raised.frozen_message == Some(true) {
                    m.state.frozen_bytes.insert(message.clone());
                }
                messages.push((shape, message.clone()));
                message
            };
            let identity = raised.argument.map_or_else(|| pointer.clone(), |index| {
                args[index + usize::from(native_receiver.is_some())].clone()
            });
            (code, Value::Error {
                class: raised.class.clone(),
                message: Box::new(message),
                identity: Box::new(crate::exceptions::native_identity(identity, raised.private_message)),
                backtrace: Box::new(backtrace.clone()),
                cause: Box::new(if let Some(shape) = &raised.cause {
                    let cause_pointer = match raised.cause_argument {
                        Some(index) => args[index + usize::from(native_receiver.is_some())].clone(),
                        None => crate::shared_exceptions::field(&mut arena, pointer.clone(), 4, Types(0)),
                    };
                    shape.view(&mut arena, cause_pointer)
                } else {
                    Value::Nil
                }),
                cause_explicit: true,
            })
        }).collect();
        let count = alternatives.len();
        if count == 1 {
            let (code, error) = alternatives.into_iter().next().unwrap();
            let test = arena.intern(Expr::NativeErrorIn { status, accepted: vec![code] }, Types::BOOL);
            errors.push((test, error, cause_writes.into_iter().next().unwrap()));
        } else if summary.errors_by_input {
            // Branch on the returned status once per group. Reconstruct
            // its logical exceptions with the selector from this call.
            let mut groups = BTreeMap::<u32, Vec<(Value, &Raised)>>::new();
            for ((code, value), (_, error)) in alternatives.into_iter().zip(raised_errors) {
                groups.entry(code).or_default().push((value, error));
            }
            for (code, mut group) in groups {
                let error = if group.len() == 1 {
                    group.pop().unwrap().0
                } else {
                    let rows = group.into_iter().map(|(value, error)| {
                        let tag = *error.input_tags.as_ref()?.first()?;
                        Some((tag, value))
                    }).collect::<Option<Vec<_>>>().ok_or("missing exception input row")?;
                    if let Some(binding) = &incoming_cases {
                        binding.recover(rows).ok_or("missing exception input selector")?
                    } else {
                        let source = args.get(status_start).ok_or("missing exception input status")?;
                        crate::exception_union::Alternatives::indexed_errors(source.clone(), rows)
                    }
                };
                let test = arena.intern(Expr::NativeErrorIn { status: status.clone(), accepted: vec![code] }, Types::BOOL);
                errors.push((test, error, vec![]));
            }
        } else if cause_writes.iter().any(|writes| !writes.is_empty())
            || raised_errors.iter().any(|(_, error)| error.argument != raised_errors[0].1.argument)
        {
            for ((code, error), cause) in alternatives.into_iter().zip(cause_writes) {
                let test = arena.intern(
                    Expr::NativeErrorIn { status: status.clone(), accepted: vec![code] }, Types::BOOL,
                );
                errors.push((test, error, cause));
            }
        } else {
            let test = arena.intern(
                Expr::NativeErrorIn { status: status.clone(), accepted: alternatives.iter().map(|(code, _)| *code).collect() },
                Types::BOOL,
            );
            errors.push((test, crate::exception_union::Alternatives::indexed_errors(status, alternatives), vec![]));
        }
    }
    let exact_result = summary.exact.resolve(if environment { &args } else { &call.args })
        .map(|value| crate::native_results::restore_projection(&mut m.state, call, value))
        .transpose()?;
    Ok(Some(Invocation {
        reload,
        action: Some(Action::NativeCall {
            function: id,
            event,
            receiver: native_receiver,
            writes_receiver: summary.writes_receiver,
            args,
            trace,
            allocations,
        }),
        throws,
        first_normal_status,
        result: (summary.types != 0).then(|| {
            if summary.returns_receiver {
                call.receiver.clone()
            } else if let Some(value) = exact_result {
                value
            } else if let Some(value) = summary.constant {
                value
            } else if let (Some(bytes), Some(encoding)) = (summary.literal, summary.encoding) {
                arena.fresh(Expr::KnownBytes { value: payload, bytes, encoding }, Types::BYTES)
            } else {
                payload
            }
        }),
        errors,
        normal_causes,
        normal_hash_writes,
        normal_binding_writes,
        binding,
        assignment,
    }))
}

/// The loop stops at this error. Its native event slots remain live, while the
/// callback parameter is no longer in scope in the caller's rescue handler.
pub(crate) fn export_error(m: &mut Machine, error: &Value) -> Result<Value, Failure> {
    let Value::Error {
        class,
        message,
        identity,
        backtrace,
        cause,
        cause_explicit,
    } = error
    else {
        return Ok(error.clone());
    };
    let Some((pointer, private_message)) = crate::exceptions::native_parts(identity) else {
        return Ok(error.clone());
    };
    let Value::Dynamic { id, types } = pointer else {
        return Err("native error payload missing".into());
    };
    let mut arena = m.expressions.borrow_mut();
    if matches!(arena.nodes[id.0 as usize], Expr::HandlerValue { .. }) {
        return Ok(error.clone());
    }
    let Expr::NativeValue {
        event,
        field: 4,
        encoding,
        hash_values,
        array_values,
        ..
    } = arena.nodes[id.0 as usize]
    else {
        return Err("native error payload slot missing".into());
    };
    let mut field = |value: &Value, number, types| -> Result<Value, Failure> {
        let Value::Dynamic { id, .. } = value else {
            return Err("modified native error requires explicit loop export".into());
        };
        // A nested iterator has already saved the dynamic backtrace on
        // its exceptional exit and appended its own Ruby frames. Forward
        // that whole prefix to the next iterator's HandlerValues action.
        // Reading the original native slot again would drop those frames.
        if number == 3 && matches!(&arena.nodes[id.0 as usize], Expr::BacktraceConcat {
            left: Value::Dynamic { id: saved, types: Types::ARRAY },
            right: Value::Dynamic { id: suffix, types: Types::ARRAY },
        } if matches!(arena.nodes[saved.0 as usize], Expr::HandlerValue { element: Some((Types::BYTES, _)), .. })
            && matches!(arena.nodes[suffix.0 as usize], Expr::BacktracePrefix { tail: Value::Nil, .. }))
        {
            return Ok(value.clone());
        }
        let Expr::NativeValue {
            event: source,
            field,
            encoding,
            ..
        } = arena.nodes[id.0 as usize]
        else {
            return Err("modified native error requires explicit loop export".into());
        };
        if source != event || field != number {
            return Err("native error slots are not correlated".into());
        }
        Ok(arena.fresh(
            Expr::NativeValue {
                event,
                field,
                encoding,
                hash_values: None,
                array_values: None,
                dense_array: false, fresh_string: false,
            },
            types,
        ))
    };
    let message = field(message, 2, Types::BYTES)?;
    let backtrace = field(backtrace, 3, Types::ARRAY)?;
    let payload = arena.fresh(
        Expr::NativeValue {
            event,
            field: 4,
            encoding,
            hash_values,
            array_values,
            dense_array: false, fresh_string: false,
        },
        *types,
    );
    Ok(Value::Error {
        class: class.clone(),
        message: Box::new(message),
        identity: Box::new(crate::exceptions::native_identity(payload, private_message)),
        backtrace: Box::new(backtrace),
        cause: cause.clone(),
        cause_explicit: *cause_explicit,
    })
}

fn build(caller: &mut Machine, first: usize) -> Result<(), Failure> {
    let outer_scope = caller.expressions.borrow_mut().scope.take();
    let reuse = native_reuse_enabled();
    let groups = caller.restart_reuse.as_ref().filter(|_| reuse).cloned();
    let record = caller.recursive_methods.borrow().functions[first].rid;
    let (mut checkpoint, ineligible) = match groups.as_ref().map(|_| restart::Input::new(caller, first)) {
        Some(Ok(input)) => (Some(input), None),
        Some(Err(reason)) => (None, Some(reason)),
        None => (None, None),
    };
    if let Some((cache, input)) = groups.as_ref().zip(checkpoint.take()) {
        let restored = cache.borrow().groups.restore(caller, first);
        if let Some((visits, reads, across_array_domain)) = restored {
            reads.forward(caller);
            cache.borrow_mut().groups.store(caller, input, visits, reads);
            let outcome = if across_array_domain { "restored across array domain" } else { "restored" };
            caller.profile_run.restart_build(record, outcome, visits);
            caller.expressions.borrow_mut().scope = outer_scope;
            return Ok(());
        }
        checkpoint = Some(input);
    }
    let visits = caller.recursive_methods.borrow().visits;
    let cache = caller.restart_reuse.as_ref().filter(|_| reuse && first == 0).cloned();
    if cache.as_ref().is_some_and(|cache| {
        cache.borrow().entry.as_ref().is_some_and(|entry| entry.restore(caller))
    }) {
        crate::load_hints::inputs::opaque();
        caller.expressions.borrow_mut().scope = outer_scope;
        return Ok(());
    }
    let mut extension = restart::Extension::begin(caller, first);
    if let Some(item) = &mut extension {
        if item.restore(caller, first) {
            caller.expressions.borrow_mut().scope = outer_scope;
            return Ok(());
        }
    }
    let entry = cache.as_ref().and_then(|_| RestartEntry::begin(caller));
    let local = reuse.then(|| retry::Capture::start(caller, first)).flatten();
    let previous_reads = caller.restart_reads.clone();
    let previous_admission_reads = caller.restart_admission_reads.clone();
    let previous_array_domain_read = caller.restart_array_domain_read.clone();
    if entry.is_some() || checkpoint.is_some() || local.is_some() || extension.is_some() {
        caller.restart_reads = Some(Rc::new(RefCell::new(BTreeMap::new())));
    }
    if checkpoint.is_some() || local.is_some() || extension.is_some() {
        caller.restart_admission_reads = Some(Rc::new(RefCell::new(BTreeSet::from([record]))));
        caller.restart_array_domain_read = Some(Rc::new(std::cell::Cell::new(false)));
    }
    // Even an ordinary AOT build (no source edit or autoload session)
    // needs negative reads to tell an unrelated widening from a changed
    // input. Nested bodies forward their reads into the enclosing solve.
    let tracking = extension.is_none() && (local.is_some() || checkpoint.is_some());
    if tracking { crate::load_hints::inputs::start(record, first); }
    let was_solving = std::mem::replace(&mut caller.recursive_methods.borrow_mut().solving, true);
    let result = solve(caller, first, reuse);
    caller.recursive_methods.borrow_mut().solving = was_solving;
    let charged = caller.recursive_methods.borrow().visits.saturating_sub(visits);
    let array_domain = caller.restart_array_domain_read.as_ref().is_some_and(|read| read.get());
    let forward = extension.is_some() || local.is_some();
    let retain = checkpoint.is_some() && result.is_ok() && charged >= restart::MIN_VISITS;
    let source = if tracking {
        Some(crate::load_hints::inputs::finish())
    } else if extension.is_some() && (local.is_some() || retain) {
        crate::load_hints::inputs::current()
    } else { None };
    let representations = source.as_ref().filter(|s| retain && !s.opaque).map(|s| {
        let mut queries = crate::load_hints::inputs::Inputs::default();
        queries.objects.clone_from(&s.objects);
        queries.representations.clone_from(&s.representations);
        Rc::new(queries)
    });
    if let Some(extension) = extension {
        extension.end(caller, charged, result.is_ok());
    }
    if forward {
        if let Some(outer) = &previous_reads {
            outer.borrow_mut().extend(&*caller.restart_reads.as_ref().unwrap().borrow());
        }
        if let Some(outer) = &previous_admission_reads {
            outer.borrow_mut().extend(&*caller.restart_admission_reads.as_ref().unwrap().borrow());
        }
    }
    if let Some(capture) = local {
        capture.finish(caller, charged, result.is_ok(), source);
    }
    if let Some((cache, input)) = groups.zip(checkpoint).filter(|_| result.is_ok()) {
        let mut reads = restart::Reads::recorded(caller);
        reads.representations = representations;
        let decision = cache.borrow_mut().groups.store(caller, input, charged, reads);
        caller.profile_run.restart_build(record, decision, charged);
    } else if let Some(reason) = ineligible {
        if charged >= restart::MIN_VISITS || !matches!(reason, "nested solve" | "outside analysis entry") {
            caller.profile_run.restart_build(record, reason, charged);
        }
    } else if result.is_err() {
        caller.profile_run.restart_build(record, "unfinished solve", charged);
    }
    if let Some((cache, entry)) = cache.zip(entry).filter(|_| result.is_ok()) {
        let discovered = caller.restart_reads.as_ref().expect("cache dependencies").borrow().clone();
        if let Some(entry) = entry.finish(caller, discovered) {
            cache.borrow_mut().entry = Some(entry);
        }
    }
    caller.restart_reads = previous_reads;
    caller.restart_admission_reads = previous_admission_reads;
    if let Some(read) = &previous_array_domain_read {
        read.set(read.get() || array_domain);
    }
    caller.restart_array_domain_read = previous_array_domain_read;
    caller.expressions.borrow_mut().scope = outer_scope;
    result
}

fn solve(caller: &mut Machine, first: usize, reuse: bool) -> Result<(), Failure> {
    // Calls under analysis read the current summaries, including the absence
    // of a return or exception. Keep candidate bodies private until the solve
    // reaches a fixed point and all transitive calls can be published together.
    let initial_visits = caller.recursive_methods.borrow().visits;
    let mut plans = BTreeMap::<usize, PendingBody>::new();
    let mut transitions = Vec::new();
    let mut work = dependencies::Worklist::default();
    let mut discovered = first;
    let mut rounds = crate::convergence::Rounds::new(caller.world.records.len());
    for pass in 1.. {
        let initial_functions = caller.recursive_methods.borrow().functions.len();
        let mut changed = false;
        let mut independent_binding = false;
        let mut guards_changed = false;
        let mut heap_changed = false;
        let mut deferred = 0;
        loop {
            // A solve can append an arbitrary subgraph, including functions
            // already published by a nested solve. Only enqueue new work.
            let (id, reason, previous) = {
                let mut registry = caller.recursive_methods.borrow_mut();
                while discovered < registry.functions.len() {
                    if registry.functions[discovered].body.is_none() { work.discover(discovered); }
                    discovered += 1;
                }
                let Some((id, reason)) = work.pop() else { break };
                if let Some(old) = plans.remove(&id) {
                    old.count_skips(caller, &mut registry, id, pass - 1);
                    if let Some(conditions) = old.reuse {
                        work.forget(id, conditions.reads.pending.keys().copied());
                        work.forget_heap(id, &conditions.reads.heap);
                        registry.reuse.invalidations += 1;
                        if !conditions.reads.valid(&registry) {
                            registry.reuse.changed_summaries += 1;
                        }
                    }
                }
                (id, reason, ObservedResult::of(&registry.functions[id]))
            };
            let candidate = reuse && transitions::eligible(caller, id);
            if candidate && transitions::restore(caller, id) {
                // Replay precisely the discarded round. Readers still wake
                // in their usual order and a fresh body is mandatory.
                changed = true;
                heap_changed = true;
                deferred += 1;
                work.changed(id);
                work.invalidate(id, "native: callee summary changed");
                continue;
            }
            let binding = id == first && caller.recursive_methods.borrow().functions[id]
                .projection.as_ref().is_some_and(|projection| projection.field.is_some());
            let admission = binding.then(|| caller.native_admission.borrow().revision);
            let reads = (reuse || binding).then(|| Rc::new(RefCell::new(BodyReads::default())));
            let before = reuse.then(|| BodyConditions::snapshot(caller));
            let capture = candidate.then(|| transitions::Capture::start(
                caller, id, &mut reads.as_ref().expect("recorded body reads").borrow_mut(),
            ));
            let result = analyze_body(caller, id, reads.clone(), reason);
            let capture = capture.map(|capture| capture.finish(caller));
            let (plan, summary, entry_expression) = result?;
            let mut registry = caller.recursive_methods.borrow_mut();
            if registry.visits > registry.budget {
                return Err(Failure::Budget("recursive fixed-point total-work budget".into()));
            }
            if let Some(admission) = admission {
                let reads = reads.as_ref().expect("projected binding dependencies").borrow();
                let heap = caller.heap_strings.borrow();
                // A binding with a closed call tree and unchanged reads does
                // not acquire information from its own newly inferred result.
                independent_binding = !reads.unstable && reads.pending.is_empty()
                    && admission == caller.native_admission.borrow().revision
                    && reads.heap.iter().all(|(query, answer)| query.answer(&heap) == *answer)
                    && crate::native_admission::calls(&plan).into_iter().all(|callee|
                        crate::native_admission::proven(callee, &caller.records, &registry.functions, false));
            }
            let target = &mut registry.functions[id];
            target.passes = pass;
            target.visits += plan.instruction_visits;
            target.summary = summary;
            let updated = !previous.matches(target);
            changed |= updated;
            let record = target.rid;
            let reuse = before.zip(reads).and_then(|(mut conditions, reads)| {
                let arena = caller.expressions.borrow();
                // A pass must not add new facts to earlier expression IDs
                // and then use the final values as its original inputs.
                guards_changed |= conditions.admission != caller.native_admission.borrow().revision
                    || conditions.rejected != registry.rejected_projections.len();
                let heap = caller.heap_strings.borrow();
                if conditions.heap != *heap {
                    heap_changed = true;
                    guards_changed |= !heap.includes(&conditions.heap);
                }
                if conditions.prefix != arena.prefix_facts(conditions.prefix_end) {
                    guards_changed = true;
                    caller.profile_shortcut(record, "native retention refused: earlier expression facts changed");
                    return None;
                }
                if !conditions.functions.iter().copied().eq(
                    registry.functions.iter().take(conditions.functions.len()).map(BodyStamp::of),
                ) {
                    guards_changed = true;
                    caller.profile_shortcut(record, "native retention refused: earlier functions changed");
                    return None;
                }
                if let Some((capture, dependencies)) = capture.filter(|_| updated) {
                    if let Some(transition) = capture.retain(
                        caller, &registry, &conditions, &reads.borrow(), dependencies,
                    ) {
                        transitions.push(transition);
                    }
                }
                // A body can reference functions created while it was built.
                // Include those incarnations alongside the observed summaries.
                conditions.functions = registry.functions.iter().map(BodyStamp::of).collect();
                conditions.prefix_end = ExprId(arena.nodes.len() as u32);
                conditions.prefix = arena.prefix_facts(conditions.prefix_end);
                conditions.heap = heap.clone();
                conditions.reads = reads.borrow().clone();
                Some(conditions)
            });
            if let Some(conditions) = &reuse {
                let inputs = &conditions.reads.pending;
                registry.reuse.dependency_edges += inputs.len() as u64;
                work.observe(id, inputs.keys().copied());
                work.observe_heap(id, &conditions.reads.heap);
                if conditions.reads.unstable { guards_changed = true; }
            }
            if updated { work.changed(id); }
            plans.insert(id, PendingBody { plan, entry_expression, reuse });
        }
        let count = plans.len() + deferred;
        let closed = count == 1 && {
            let registry = caller.recursive_methods.borrow();
            let function = &registry.functions[first];
            function.environment || function.string_producer || function.value_producer
        };
        if heap_changed {
            let heap = caller.heap_strings.borrow();
            work.check_heap(|query| query.answer(&heap));
        }
        let another_round = changed && !closed && !(count == 1 && independent_binding);
        // A closed, single-body solve already used the decisions it made
        // (e.g. inlining after a rejected projection). Only reconsider
        // these guards when carrying a plan into a new round or when a
        // different body could have changed its assumptions. Heap and
        // recursive reads above can independently require another visit.
        let recheck = guards_changed && (another_round || count > 1);
        if recheck || another_round && !reuse {
            let registry = caller.recursive_methods.borrow();
            for (&id, body) in &plans {
                if work.scheduled(id) { continue; }
                match &body.reuse {
                    None if another_round => work.invalidate(id, "native: previous round not retained"),
                    Some(conditions) if another_round || !conditions.reads.unstable => {
                        if let Some(miss) = conditions.invalidation(caller, &registry) {
                            work.invalidate(id, miss);
                        }
                    }
                    _ => {}
                }
            }
        }
        if !work.advance() {
            let mut registry = caller.recursive_methods.borrow_mut();
            // Array slots precede the optional exception-store tag and trace.
            // Their indices are already final, even for a self-recursive call.
            let mut array_writes = plans.iter().map(|(&id, body)| {
                let writes = crate::argument_writes::Writes::from_body(&body.plan,
                    &registry.functions[id].parameters, body.entry_expression, crate::argument_writes::Family::Array);
                (id, writes)
            }).collect::<BTreeMap<_, _>>();
            // Check the converged group together. A missing external body
            // still refuses admission, and no body is published on failure.
            for (&id, body) in &plans {
                let function = &registry.functions[id];
                crate::effect_properties::check_recursive_walks(&body.plan, &registry.functions, &array_writes)
                    .map_err(|reason| format!("shared Array callback may modify its source Array ({reason})"))?;
                let literal = function.kinds[..function.source_arity].iter()
                    .any(|kind| matches!(kind, Kind::LiteralBytes { .. }));
                // A field String passed alongside a writable collector is
                // borrowed. Check all callees after the group has converged.
                let borrowed_strings = !function.environment && function.projection.as_ref().is_some_and(|p|
                    p.graph.parameters.iter().enumerate().any(|(i, kind)| !p.graph.cursor_parameter(i)
                        && matches!(kind, Kind::ProjectedBytes { .. } | Kind::BytesWithRuntimeEncoding { .. })));
                if borrowed_strings || function.environment && (literal || function.projection.as_ref()
                    .is_some_and(|projection| projection.graph.borrows_collection()))
                {
                    let candidate = |callee| plans.get(&callee).map(|pending| (&pending.plan, pending.entry_expression));
                    use crate::string_replace::ProjectedWrites;
                    let policy = if function.environment {
                        ProjectedWrites::Environment
                    } else if function.kinds.iter().any(|kind| matches!(kind, Kind::RuntimeInstance(..)))
                        && !function.kinds.iter().any(|kind| matches!(kind, Kind::LiteralBytes { .. } | Kind::BorrowedText(..)))
                    {
                        ProjectedWrites::SharedRows
                    } else {
                        ProjectedWrites::Private
                    };
                    if let Some(reason) = crate::string_replace::projected_field_write(
                        &body.plan, body.entry_expression, &function.arguments, &registry.functions,
                        policy, candidate,
                    ) {
                        if let (Some(cache), Some(projection)) = (&caller.restart_reuse, &function.projection) {
                            if reuse && registry.visits.saturating_sub(initial_visits) >= 4096 {
                                cache.borrow_mut().declined_borrowed_writes.insert(BorrowedWriteSite::new(
                                    caller, function.rid, projection, function.source_arity,
                                ));
                            }
                        }
                        return Err(format!("native projection cannot mutate borrowed field inputs: {reason}").into());
                    }
                }
            }
            let published = plans.keys().copied().collect::<Vec<_>>();
            for (id, pending) in plans {
                pending.count_skips(caller, &mut registry, id, pass + usize::from(another_round));
                let PendingBody { plan, entry_expression, .. } = pending;
                let function = &registry.functions[id];
                let mut private = BTreeSet::new();
                if function.string_producer || matches!(caller.block_versions, crate::effect_join::BlockVersions::Selective(_)) {
                    let receiver = usize::from(function.receiver_kind.is_some());
                    let strings = function.kinds.iter().enumerate().filter_map(|(index, kind)| {
                        let slot = index + receiver;
                        kind.bytes().filter(|types| types.contains(Types::BYTES))
                            .map(|_| (slot, function.parameters[slot]))
                    });
                    private = crate::identity_use::private_parameters(&plan, strings, &registry.functions);
                }
                let function = &mut registry.functions[id];
                // Only a body that actually writes the argument needs
                // the extra ABI slot. The trace remains the last parameter.
                if !function.forwarded_stores.is_empty() {
                    let tag = function.store_tag.ok_or("missing exception store parameter")?;
                    function.parameters.insert(function.parameters.len() - 1, tag);
                }
                function.private_string_parameters = private;
                function.returns_by_input.take();
                function.hash_writes = crate::argument_writes::Writes::from_body(&plan, &function.parameters, entry_expression, crate::argument_writes::Family::Hash);
                function.hash_insertions = crate::hash_read_facts::Insertions::from_body(&plan, entry_expression);
                function.array_writes = array_writes.remove(&id).expect("converged Array write summary");
                function.cell_writes = crate::argument_writes::Writes::from_body(&plan, &function.parameters, entry_expression, crate::argument_writes::Family::Cell);
                function.postconditions = crate::native_postconditions::Writes::collect(&plan, &function.parameters);
                let body = crate::sealed_body::publish(plan);
                function.proof = Some(crate::native_admission::Proof::new(&body, caller.records[&function.rid].clone()));
                function.body = Some(body);
                function.body_entry_expression = Some(entry_expression);
            }
            for id in published {
                let function = &registry.functions[id];
                let bindings = crate::binding_postconditions::Summary::collect(
                    function.body.as_deref().unwrap(), &function.parameters, &registry.functions);
                registry.functions[id].binding_postconditions = bindings;
            }
            if !transitions.is_empty() {
                let cache = caller.restart_reuse.as_ref().expect("transition cache");
                cache.borrow_mut().transitions.publish(transitions, &registry);
            }
            return Ok(());
        }
        let registry = caller.recursive_methods.borrow();
        rounds.next(pass, registry.functions.len() != initial_functions, || {
            registry.functions[first..].iter().map(|f| (f.rid, f.summary.clone())).collect::<Vec<_>>()
        }).map_err(|reason| Failure::Budget(format!("recursive inference round {pass}: {reason}")))?;
    }
    Err("recursive summaries did not reach a joint fixed point".into())
}

const PLAIN_BODY_LIMIT: u64 = 262_144;
const BODY_BRANCH_LIMIT: usize = 65_536;

fn analyze_body(
    caller: &mut Machine, id: usize,
    reads: Option<Rc<RefCell<BodyReads>>>, reason: &'static str,
) -> Result<(Plan, Summary, usize), Failure> {
    let f = caller.recursive_methods.borrow().functions[id].clone();
    // Event-backed expressions and fresh literals belong to one activation.
    // A parameter dependency prevents request-wide memoization across calls.
    caller.expressions.borrow_mut().scope = f.parameters.last().copied();
    let mut child = caller.clone();
    child.native_dependencies = reads;
    child.stack.clear();
    child.suspended_methods.clear();
    child.suspended_loop = None;
    child.iterator_blocks.clear();
    child.iterator_return = None;
    child.iterator_hash_source = None;
    child.hash_callback = false;
    child.array_hash_collector = false;
    child.effects.clear();
    child.outer_homes.clear();
    child.types.clear();
    // Native formals have their own allocation and control-flow scope.
    // Neither the caller's backedge nor its local numbers are valid here.
    child.source_loop = None;
    child.iterator_local_start = None;
    child.state = Default::default();
    f.saved_arrays.bind(&mut child, &f.parameters)?;
    // A literal specialization still receives the original Ruby object. Its
    // bytes are known at entry until an ordered effect can change them.
    for (kind, value) in f.kinds.iter().zip(&f.arguments) {
        // The caller already owns this reference. Passing it through a
        // callback cannot introduce a new escape on the first iteration.
        if let Kind::BorrowedText(_) = kind {
            child.state.escaped_bytes.insert(value.clone());
        }
        if let Kind::LiteralBytes { bytes, .. } | Kind::BorrowedText(bytes) = kind {
            crate::request_environment::assume_text(&mut child, value, bytes.clone());
        }
    }
    child.projection_capture = None;
    child.state.forbidden_saved_reads = crate::state::snapshot::Exclusions::tracking(
        f.excluded_objects.clone(), f.snapshot_reads.clone());
    child.counts = Default::default();
    child.node_budget = if f.environment && f.projection.is_none() {
        4_096
    } else if f.environment {
        // Keep the default per-body cap and let a larger request-analysis budget
        // also increase this cap. Every visit still counts toward the total.
        (caller.request_work.as_ref().map_or_else(|| caller.recursive_methods.borrow().budget, |work| work.borrow().window) / 3).max(1_000_000)
    } else if f.value_producer {
        131_072
    } else if f.string_producer {
        16_384
    } else {
        PLAIN_BODY_LIMIT
    };
    child.branch_budget = BODY_BRANCH_LIMIT;
    child.nested_analysis_visits = 0;
    child.array_callback_depth = 1;
    child.capture_iterator_backtrace = true;
    child.iterator_append_target = None;
    child.iterator_local_start = Some(0);
    child.iterator_expression_start = None;
    child.iterator_hash_reads.clear();
    child.forget_array_reads();
    // Rebind each entry fact to the formal. The normal field-store and
    // alias rules apply from the first instruction of the callee.
    for (argument, kind) in f.arguments.iter().zip(&f.kinds) {
        if let Kind::RuntimeInstance(_, _, fields) = kind {
            for (key, ty) in fields.iter() {
                child.array_facts.fields.constrain(argument, key, *ty);
            }
        }
    }
    child.region_materializations = Some(Default::default());
    let mut projection_formal = None;
    let projection_offset = f.arguments.len() - f.projection.as_ref()
        .map_or(0, |projection| projection.graph.parameters.len());
    let receiver = if f.assignment.is_some() {
        let Value::Class(class) = &f.receiver else { return Err("missing assignment receiver class".into()) };
        let (receiver, state) = child.state.allocate(class, "Instance", Default::default(), vec![]);
        child.state = state;
        child.state.forbidden_saved_reads.insert(receiver.clone());
        receiver
    } else if let Some(projection) = &f.projection {
        // The caller already retains the scanner subject and every
        // String borrowed from the saved object graph. Forwarding those
        // references in a loop cannot be their first escape. Mark both
        // the union and its String arm, as for an ordered heap store.
        for (slot, value) in f.arguments[projection_offset..].iter().enumerate() {
            let Value::Dynamic { id, types } = value else { continue };
            if types.contains(Types::BYTES) &&
                (projection.graph.cursor_parameter(slot) || projection.graph.saved.is_some())
            {
                child.state.escaped_bytes.insert(value.clone());
                child.state.escaped_bytes.insert(Value::Dynamic { id: *id, types: Types::BYTES });
            }
        }
        let (receiver, formal) = projection.graph.bind(
            &mut child.state, f.rid, id, &f.arguments[projection_offset..],
        );
        projection_formal = Some(formal);
        receiver
    } else {
        f.receiver.clone()
    };
    if f.environment {
        for (input, value) in f.environment_inputs.iter().zip(f.arguments[f.source_arity..].iter().cloned()) {
            input.bind(&mut child, value)?;
        }
    }
    let mut args = if f.environment {
        if f.projection.as_ref().is_none_or(|p| p.environment_argument) {
            vec![Value::Environment]
        } else {
            f.arguments[..f.source_arity].to_vec()
        }
    } else {
        f.arguments[..projection_offset].to_vec()
    };
    // A discovery run can continue after recording missing inputs or wider
    // cell shapes. Only a subsequent proof with no new demands may be published.
    let environment_learning = f.environment
        .then(|| Rc::new(RefCell::new(request_environment::DemandBatch::new(id))));
    let mut exception_arrays = vec![];
    for (argument, kind) in args.iter_mut().zip(&f.kinds).take(if f.environment { f.source_arity } else { usize::MAX }) {
        if let Kind::InstanceArgument(index) = kind {
            *argument = projection_formal.as_ref().ok_or("missing object argument graph")?.reference(*index);
        } else if matches!(kind, Kind::ExceptionArray(_)) {
            let error = argument.clone();
            let (array, state) = child.state.allocate("Array", "Array", Default::default(), vec![error.clone()]);
            child.state = state;
            *argument = array.clone();
            exception_arrays.push((array, error));
        }
    }
    child.native_frame = Some(Frame {
        cell_demands: f.cell_demands.clone(),
        function: id,
        receiver: f.receiver_kind.as_ref().map(|_| f.receiver.clone()),
        arguments: f.arguments.clone(),
        distinct_exception_roots: f.distinct_exception_roots,
        trace: f.trace.clone(),
        first_local: child.state.next_id,
        first_expression: child.expressions.borrow().nodes.len(),
        exception_arrays,
        projection: projection_formal.clone().zip(f.projection.clone()),
        environment: f.environment,
        tree_learning: (!f.environment && f.projection.is_some() && f.kinds.iter().any(|k|
            matches!(k, Kind::TreeCollection(..) | Kind::RuntimeInstance(..)))).then(Default::default),
        environment_learning: environment_learning.clone(),
        string_producer: f.string_producer,
        value_producer: f.value_producer,
        transfer_targets: f.transfer_targets.clone(),
        assignment: f.assignment.map(|prefix| (prefix, receiver.clone())),
    });
    let keywords = if let Some(projection) = &f.projection {
        let split = args.len().checked_sub(projection.keywords.len()).ok_or("native keyword arity")?;
        projection.keywords.iter().cloned().zip(args.drain(split..)).collect()
    } else { vec![] };
    let closure = if let Some(env) = &f.lexical {
        env.bind(&mut child, f.rid, &receiver, &mut args)?
    } else { Value::Nil };
    let match_owner = match &closure {
        Value::Block { frame, .. } => Some(*frame),
        _ => None,
    };
    child.enter_for(Call {
        rid: f.rid,
        receiver,
        args,
        closure,
        block: Value::Nil,
        entry: f.entry.clone(),
        keywords,
        destination: 0,
    }, reason)?;
    for value in &f.arguments {
        crate::native_arguments::protect(&mut child, value);
    }
    if let Some(index) = f.active_exception {
        let frame = child.stack.last_mut().ok_or("native exception activation")?;
        frame.inherited_exception = Some(f.arguments[index].clone());
    } else if f.string_producer || (!f.ambient_independent
        && f.kinds.iter().any(|kind| matches!(kind, Kind::Exception(_))))
    {
        let frame = child.stack.last_mut().ok_or("native producer activation")?;
        crate::native_ambient::require_independent(frame);
    }
    let entry_expression = child.stack.last().ok_or("native entry activation")?.entry_expression;
    let tree_learning = child.native_frame.as_ref().and_then(|frame| frame.tree_learning.clone());
    let result = crate::symbolic::analyze(child);
    if tree_learning.as_ref().is_some_and(|batch| batch.pending()) {
        // A field read is a hint, not a proof about the next body.
        // Record it before replaying for a concurrently discovered
        // layout so the next activation can check both obligations.
        if let Err(Failure::NeedProjection(demand)) = &result {
            if !demand.writable && projection_formal.as_ref().is_some_and(|formal| formal.owns(demand)) {
                let _ = caller.native_admission.borrow_mut().learn_binding(demand);
            }
        }
    }
    let result = if let Some(batch) = tree_learning { batch.finish(result) } else { result };
    if let Some(mut learned) = environment_learning.map(|learning| learning.borrow().clone())
        .filter(|learned| !learned.keys.is_empty())
    {
        match result {
            Ok(_) | Err(Failure::Refusal(_)) => (),
            Err(error) => learned.collect(error)?,
        }
        return Err(Failure::NeedEnvironmentBatch(learned));
    }
    let mut plan = match result {
        Err(Failure::NeedProjection(demand)) if demand.function == id
            && !projection_formal.as_ref().is_some_and(|formal| formal.owns(&demand)) =>
                return Err("native projection demand belongs to a different activation".into()),
        result => result?,
    };
    if f.environment && f.projection.is_none() && f.environment_inputs.is_empty() {
        return Err("source body has no request environment dependencies".into());
    }
    if !f.environment && f.projection.as_ref().is_some_and(|projection| !projection.graph.parameters.is_empty()) {
        let (hash, array) = crate::effect_properties::callback_writes(&plan.nodes);
        // Ordinary projections copy their inputs and require read-only
        // bodies. By-value numbers and booleans cannot alias the writable
        // arrays passed by reference. The normal store checks enforce their domains
        // and the native call invalidates the caller's read cache.
        // A projected heap row and a cursor are already shared identities,
        // including in a recursive method without a receiver save/restore.
        let shared_inputs = f.projection.as_ref().is_some_and(|projection|
            (projection.graph.saved.is_some() || projection.graph.parameters.iter().enumerate()
                .any(|(index, k)| matches!(k, Kind::RuntimeInstance(..))
                    || projection.graph.cursor_parameter(index) || projection.graph.shared_default(index)
                    || projection.graph.symbol_cell(index)
                    || matches!(k, Kind::FreshHeap(Types::HASH, region) if region.symbol_collector())))
            && projection.graph.parameters.iter().enumerate().all(|(index, k)| projection.graph.cursor_parameter(index)
                || projection.graph.symbol_cell(index)
                || projection.graph.frozen_parameter(index)
                || projection.graph.shared_default(index) && match k {
                    Kind::Heap(Types::HASH, Some(types)) =>
                        types.subset(Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT)),
                    Kind::FreshHeap(Types::HASH, region) =>
                        *region == crate::heap_regions::Regions::writable_hash(
                            Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT)),
                    _ => false,
                }
                || matches!(k, Kind::TreeCollection(..) | Kind::RuntimeInstance(..) | Kind::ProjectedInt { .. } | Kind::Bool
                    | Kind::Heap(Types::HASH, Some(Types::INSTANCE))
                    | Kind::ProjectedBytes { .. } | Kind::BytesWithRuntimeEncoding { .. })
                || matches!(k, Kind::FreshHeap(Types::HASH, region) if region.symbol_collector())
                || matches!(k, Kind::FreshHeap(Types::ARRAY, region)
                if region.whole.writes(Types::ARRAY) != Types(0)
                && region.whole.writes(Types::ARRAY).subset(Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT)))));
        if !shared_inputs && (hash || array || crate::string_replace::nodes_may_write(&plan.nodes)
            || plan.nodes.iter().any(crate::string_mutability::node_freezes))
        {
            return Err("native projection cannot mutate borrowed field inputs".into());
        }
    }
    if f.value_producer {
        let private_freeze = |action: &Action| match action {
            Action::FreezeString { value, .. } =>
                crate::return_region::private_string(
                    &caller.expressions.borrow(), value, entry_expression as usize, &f.arguments, 0,
                ),
            _ => true,
        };
        if crate::string_replace::nodes_may_write(&plan.nodes) || plan.nodes.iter().any(|node| match node {
            Node::IteratorHash { action, .. } => !private_freeze(action),
            Node::ArrayEach { iteration, .. } => {
                let mut borrowed_freeze = false;
                iteration.walk_nodes(&mut |node| {
                    if let crate::plan::EachNode::Hash { action, .. } = node {
                        borrowed_freeze |= !private_freeze(action);
                    }
                });
                borrowed_freeze
            }
            _ => false,
        }) {
            return Err("native value producer may change a caller String".into());
        }
    }
    let mut summary = f.summary.clone();
    if f.receiver_kind.is_some() {
        summary.writes_receiver |= writes_receiver(&plan, &f.receiver);
    }
    let mut input_exceptions = f.kinds.iter().zip(&f.arguments).filter_map(|(kind, value)| {
        if matches!(kind, Kind::Exception(crate::native_arguments::Argument { status: Some(0), .. })
            | Kind::ExceptionArray(crate::native_arguments::Argument { status: Some(0), .. })) {
            crate::exception_union::Alternatives::exception(value)
        } else {
            None
        }
    });
    let input_exception = input_exceptions.next().filter(|_| input_exceptions.next().is_none());
    let uses_saved_closure = f.kinds.iter().any(|kind| matches!(kind,
        Kind::SavedArgument(id) if caller.world.objects[id]["kind"] == "Closure"));
    for (node_id, node) in plan.nodes.iter().enumerate() {
        if let Node::Exit(exit) = node {
            if let Some(frame) = match_owner {
                let after = exit.state.heap.get(&frame).and_then(|frame| frame.ivars.get("backref"));
                summary.writes_lexical_match |= after != Some(&lexical::incoming_match());
            }
            if uses_saved_closure {
                // The outline has no outputs for restoring a caller's lexical cells.
                crate::capture::discard_restored(
                    &caller.world, &Default::default(), &mut exit.state.clone(),
                )?;
            }
            let cause_writes = crate::shared_exceptions::CauseWrite::observe(
                &caller.expressions.borrow(), &exit.state, &f.arguments,
            )?;
            match &exit.completion {
                Completion::Return(value) => {
                    if !summary.normal_causes.contains(&cause_writes) {
                        summary.normal_causes.push(cause_writes);
                    }
                    let opaque = f.opaque_return(value);
                    let projected_array = crate::native_results::is_projected_array(value);
                    let exact = if projected_array || crate::native_results::is_projected_object(value) {
                        Some(crate::native_results::Exact::Constant(value.clone()))
                    } else if f.projection.is_none() && !f.string_producer && !f.value_producer
                        && f.assignment.is_none()
                    {
                        crate::native_results::identify(&f.arguments, value)
                    } else {
                        None
                    };
                    if opaque && exact.is_none() {
                        return Err("native call lacks an exact result contract".into());
                    }
                    summary.exact.observe(exact);
                    summary.exact.validate()?;
                    let types = if opaque { Types::NIL } else if matches!(value, Value::Symbol(_)) {
                        Types::SYMBOL
                    } else {
                        expr::types(value).ok_or("recursive result needs a native representation")?
                    };
                    if summary.types == 0 && matches!(value, Value::Nil | Value::Bool(_) | Value::Integer(_)) {
                        summary.constant = Some(value.clone());
                    } else if summary.constant.as_ref() != Some(value) {
                        summary.constant = None;
                    }
                    if types.contains(Types::BYTES) {
                        let arena = caller.expressions.borrow();
                        let encoding = arena.encoding(value);
                        let first_string_exit = summary.types & Types::BYTES.0 == 0;
                        // Preserve the ownership proof so the caller can join
                        // this result with another freshly allocated String.
                        summary.fresh_string = (first_string_exit || summary.fresh_string)
                            && f.string_producer
                            && crate::return_region::private_string(
                                &arena, value, entry_expression as usize, &f.arguments, 0,
                            )
                            && !exit.state.escaped_bytes.contains(value)
                            && !crate::return_region::frozen_result(&arena, value, &exit.state);
                        summary.encoding = if first_string_exit {
                            encoding
                        } else if summary.encoding == encoding {
                            encoding
                        } else {
                            None
                        };
                    }
                    if f.assignment.is_some() {
                        let literal = (types == Types::BYTES).then(|| {
                            let expressions = caller.expressions.borrow();
                            expressions.literal_content(value).map(|(bytes, _)| bytes)
                        }).flatten().map(Rc::new);
                        if summary.types == 0 {
                            summary.literal = literal;
                        } else if summary.literal != literal {
                            summary.literal = None;
                        }
                    }
                    let returns_receiver = f.receiver_kind.is_some() && value == &f.receiver;
                    summary.returns_receiver = returns_receiver && (summary.types == 0 || summary.returns_receiver);
                    if types.contains(crate::heap_regions::COLLECTIONS) {
                        if let Some(domains) = caller.expressions.borrow().heap_regions(value) {
                            summary.heap_regions = Some(summary.heap_regions.as_ref().map_or_else(|| domains.clone(), |old| old.join(domains)));
                        } else {
                            summary.unknown_collection_result = true;
                        }
                    }
                    let hashes = Types::HASH.union(Types::INDIFFERENT_HASH);
                    if types.contains(hashes) {
                        let values = crate::runtime_hashes::value_domain(&caller.expressions.borrow(), value);
                        summary.hash_values = Some(summary.hash_values.map_or(values, |old| old.union(values)));
                        let keys = plan.native_exit_hash_keys.get(&NodeId(node_id as u32));
                        summary.hash_keys = if Types(summary.types).contains(hashes) {
                            summary.hash_keys.take().zip(keys).and_then(|(mut all, keys)| {
                                all.extend(keys.iter().cloned());
                                (all.len() <= crate::hash_read_facts::Facts::KEY_LIMIT).then_some(all)
                            })
                        } else {
                            keys.cloned()
                        };
                    }
                    if types.contains(Types::ARRAY) {
                        let shape = plan.native_exit_array_shapes.get(&NodeId(node_id as u32));
                        if summary.types & Types::ARRAY.0 == 0 {
                            summary.array_shape = shape.cloned();
                        } else {
                            summary.array_shape = summary.array_shape.as_ref().zip(shape)
                                .and_then(|(left, right)| left.join(right));
                        }
                        // A split returns a dense Array, while an escaping local
                        // uses a shared header. The caller needs one proven
                        // layout across every return and fixed-point pass.
                        let dense = !crate::runtime_hashes::collection_origin(caller, value);
                        if dense {
                            let arena = caller.expressions.borrow();
                            if arena.split_result(value).is_none()
                                && !matches!(value, Value::Dynamic { id, .. }
                                    if matches!(arena.nodes[id.0 as usize],
                                        Expr::NativeValue { dense_array: true, .. } | Expr::ArrayLiteral { .. }))
                            {
                                return Err("native Array result has no proven layout".into());
                            }
                        }
                        if summary.types & Types::ARRAY.0 != 0 && summary.dense_array != dense {
                            return Err("native Array results have different layouts".into());
                        }
                        summary.dense_array = dense;
                        let explicit = caller.expressions.borrow().element(value).map(|(types, _)| types);
                        let values = explicit.unwrap_or_else(|| {
                            if f.receiver_kind.is_some() {
                                crate::runtime_hashes::NATIVE_COLLECTION_VALUE
                            } else {
                                crate::runtime_hashes::array_domain(caller, value)
                            }
                        });
                        summary.array_values = Some(summary.array_values.map_or(values, |old| old.union(values)));
                    }
                    summary.types |= types.0;
                }
                Completion::Raise(error) => {
                    let arena = caller.expressions.borrow();
                    let alternatives = crate::exception_union::Alternatives::exception(error);
                    let cases = alternatives.as_ref().map_or_else(|| vec![(0, error)],
                        |cases| cases.possible_in(&arena, &exit.state));
                    for (code, error) in cases {
                        let Value::Error { class, message, identity, cause, .. } = error else {
                            return Err("recursive completion requires a represented exception".into());
                        };
                        // At a text export, an uncaught raise becomes
                        // TextResult(None). The call signature proves this
                        // for the entire caller chain, including closures
                        // without a projected receiver or saved frame.
                        if exit.state.object(identity).is_ok_and(|object|
                            object.site.contains_key(crate::exceptions::ITERATOR_FIELDS))
                            && !f.transfer_targets.terminal_raise
                        {
                            return Err("native exception result needs to preserve name and arguments".into());
                        }
                        let frozen_message = exit.state.frozen_bytes.contains(message);
                        let direct_freeze = frozen_message
                            || !crate::string_encoding::known_frozen(&arena, message, &exit.state);
                        let private_message = crate::exceptions::native_parts(identity)
                            .map(|(_, private)| private)
                            .unwrap_or_else(|| {
                                crate::return_region::private_string(&arena, message, entry_expression as usize, &[], 0)
                                    && !exit.state.escaped_bytes.contains(message)
                                    && !exit.state.aliases.contains_key(message)
                            });
                        let private_message = private_message && direct_freeze;
                        let encoding = arena.encoding(message);
                        let concrete_cause = match crate::exception_union::Alternatives::exception(cause) {
                            Some(alternatives) => match alternatives.possible_in(&arena, &exit.state).as_slice() {
                                [(_, value)] => Some(*value),
                                _ => None,
                            },
                            None => Some(cause.as_ref()),
                        };
                        let cause_pointer = concrete_cause.and_then(crate::shared_exceptions::argument_pointer);
                        let cause_argument = cause_pointer.and_then(|pointer| f.arguments.iter()
                            .position(|value| crate::shared_exceptions::argument_pointer(value) == Some(pointer)));
                        let argument = raised_argument(identity, &f.arguments);
                        let input_tags = input_exception.as_ref().map(|input| {
                            input.possible_in(&arena, &exit.state).into_iter()
                                .filter(|(tag, candidate)| {
                                    // The class of a forwarded exception object
                                    // cannot change, even through a nested call.
                                    let same_cause = cause_pointer.is_some_and(|pointer|
                                        crate::shared_exceptions::argument_pointer(candidate) == Some(pointer));
                                    let forwarded = crate::shared_exceptions::argument_pointer(error)
                                        .is_some_and(|pointer| crate::shared_exceptions::argument_pointer(candidate) == Some(pointer));
                                    (!forwarded || candidate.class() == class.as_ref())
                                        && (!same_cause || concrete_cause.is_some_and(|value| candidate.class() == value.class()))
                                        && alternatives.as_ref().is_none_or(|raised|
                                            raised.status != input.status || *tag == code)
                                })
                                .map(|(tag, _)| tag).collect::<BTreeSet<_>>()
                        });
                        let cause = crate::native_arguments::describe_cause(&arena, &exit.state, cause, 0)?;
                        let shared = summary.errors.iter_mut().find_map(|error| {
                            if &error.class != class || error.cause_writes != cause_writes || error.argument != argument {
                                return None;
                            }
                            let joined = if error.cause == cause {
                                error.cause.clone()
                            } else if arena.shared_string_retags {
                                crate::native_arguments::join_cause_encodings(error.cause.as_deref(), cause.as_deref())?
                            } else {
                                return None;
                            };
                            Some((error, joined))
                        });
                        if let Some((old, joined)) = shared {
                            old.cause = joined;
                            if old.cause_argument != cause_argument {
                                old.cause_argument = None;
                            }
                            if old.encoding != encoding {
                                old.encoding = None;
                            }
                            if old.frozen_message != Some(frozen_message) {
                                old.frozen_message = None;
                            }
                            old.private_message &= private_message && old.frozen_message.is_some();
                            match (&mut old.input_tags, input_tags) {
                                (Some(known), Some(current)) => known.extend(current),
                                (known, _) => *known = None,
                            }
                        } else {
                            summary.errors.push(Raised {
                                status: 0,
                                class: class.clone(), encoding, private_message,
                                frozen_message: direct_freeze.then_some(frozen_message),
                                cause,
                                cause_writes: cause_writes.clone(),
                                argument,
                                cause_argument,
                                input_tags,
                            });
                        }
                    }
                }
                Completion::Control(transfer @ Value::Transfer { value, .. })
                    if crate::native_transfers::known_throw(transfer) =>
                {
                    if !cause_writes.is_empty() {
                        return Err("native throw changes a caller exception cause".into());
                    }
                    let tag = crate::native_transfers::exit(transfer).unwrap();
                    let types = expr::types(value).ok_or("native throw payload needs a represented value")?;
                    let arena = caller.expressions.borrow();
                    let regions = arena.heap_regions(value).cloned();
                    summary.throws.observe(tag.clone(), crate::native_transfers::Payload {
                        types,
                        encoding: arena.encoding(value),
                        array_values: types.contains(Types::ARRAY).then(|| crate::runtime_hashes::array_domain(caller, value)),
                        array_shape: plan.native_exit_array_shapes.get(&NodeId(node_id as u32)).cloned(),
                        hash_values: types.contains(Types::HASH.union(Types::INDIFFERENT_HASH).union(Types::QUERY_PARAMS))
                            .then(|| crate::runtime_hashes::value_domain(&arena, value)),
                        unknown_regions: types.contains(crate::heap_regions::COLLECTIONS) && regions.is_none(),
                        regions,
                    });
                }
                _ => {
                    return Err(
                        "recursive completion requires represented exception or return"
                            .into(),
                    )
                }
            }
        }
    }
    summary.assign_error_statuses(&caller.world.native_exception_codes);
    if input_exception.is_some() && f.kinds.iter().any(|k| matches!(k, Kind::ExceptionArray(_))) {
        summary.share_error_status();
    }
    if f.value_producer && !Types(summary.types).contains(Types::ARRAY.union(Types::HASH)) {
        return Err("native value producer needs a collection return".into());
    }
    // An isolated header-only call receives scalar values and has no shared
    // storage bindings. It cannot make a caller's String reach a mutable
    // alias when the only outgoing values are scalars or private exceptions.
    let scalar = Types::NIL.union(Types::BOOL).union(Types::INT);
    let header_only = f.environment && f.projection.is_none()
        && f.source_arity == 0 && f.receiver_kind.is_none()
        && f.ambient_independent
        && f.environment_inputs.iter().all(|input| matches!(input, Input::Header(..) | Input::Presence(_)))
        && f.arguments.iter().all(|value| expr::types(value).is_some_and(|types| types.subset(scalar.union(Types::BYTES))));
    summary.keeps_string_arguments_private = header_only
        && Types(summary.types).subset(scalar) && summary.throws().next().is_none()
        && summary.errors.iter().all(|error| error.private_message && error.cause.is_none()
            && error.cause_writes.is_empty() && error.argument.is_none())
        && crate::string_replace::projected_field_write(
            &plan, entry_expression as usize, &f.arguments, &caller.recursive_methods.borrow().functions,
            crate::string_replace::ProjectedWrites::Private, |_| None,
        ).is_none();
    plan.native_functions.clear();
    // Wasm carries the original String header through a native return. A
    // mixed return loses the static encoding fact, while retaining its tag.
    Ok((plan, summary, entry_expression as usize))
}

pub(crate) fn raised_argument(identity: &Value, arguments: &[Value]) -> Option<usize> {
    let (pointer, _) = crate::exceptions::native_parts(identity)?;
    arguments.iter().position(|value| crate::shared_exceptions::argument_pointer(value) == Some(pointer))
}

fn writes_receiver(plan: &Plan, receiver: &Value) -> bool {
    let writes = |action: &Action| match action {
        Action::Write { hash, .. } | Action::Delete { hash, .. } | Action::ShiftHash { hash, .. }
        | Action::Clear { hash } | Action::Merge { hash, .. }
        | Action::FreezeCollection { value: hash } => hash == receiver,
        Action::EditArray { array, .. } | Action::ClearArray { array } | Action::ConcatArray { array, .. } => array == receiver,
        Action::NativeCall { receiver: Some(_), writes_receiver: true, args, .. } =>
            args.first() == Some(receiver),
        _ => false,
    };
    plan.nodes.iter().any(|node| match node {
        Node::IteratorHash { action, .. } => writes(action),
        Node::ArrayEach { iteration, .. } => {
            let mut found = false;
            iteration.walk_nodes(&mut |node| {
                if let crate::plan::EachNode::Hash { action, .. } = node {
                    found |= writes(action);
                }
            });
            found
        }
        _ => false,
    })
}

pub(crate) fn finish(
    plan: &mut Plan,
    slot: NodeId,
    mut m: Machine,
    mut completion: Completion,
) -> Result<(), Failure> {
    let frame = m.native_frame.clone().ok_or("native frame missing")?;
    // Local frame ids cannot leave a body. The call site rebinds the
    // lexical destination to the actual active Ruby invocation.
    if let Completion::Control(Value::Transfer { kind, target, .. }) = &mut completion {
        if kind.as_ref() == "nonlocal_return" && m.outer_homes.first() == Some(target.as_ref())
            && m.recursive_methods.borrow().functions[frame.function].lexical.is_some()
        {
            *kind = "lexical_return".into();
            **target = Value::Nil;
        }
    }
    {
        let registry = m.recursive_methods.borrow();
        let restored = registry.functions[frame.function].saved_arrays.restored(&m);
        if !restored && !(matches!(completion, Completion::Raise(_)) && crate::native_transfers::raises_terminate(&m)) {
            return Err("native return exposes a changed Array element contract".into());
        }
    }
    if !m.effects.is_empty() {
        return Err("recursive call has unrepresented effects".into());
    }
    for (array, error) in &frame.exception_arrays {
        let id = array.local()?;
        let object = m.state.object(array)?;
        let payload = match &completion {
            Completion::Return(value) | Completion::Raise(value) | Completion::Control(value) => value,
        };
        let mut references = Vec::new();
        crate::reference_scan::Scan::default().value(payload, &mut references);
        if object.data.as_slice() != std::slice::from_ref(error) || !object.ivars.is_empty()
            || m.state.runtime_arrays.contains_key(&id) || m.state.frozen.contains(&id)
            || m.state.escaped_arrays.contains(&id) || references.contains(&id)
        {
            return Err("native exception array changes or escapes its argument".into());
        }
    }
    if (!frame.environment && (!m.state.env.is_empty() || !m.state.env_presence.is_empty()))
        || !m.state.world_ivars.is_empty()
    {
        return Err("recursive call changes an unrepresented environment or saved object".into());
    }
    if let Some((formal, projection)) = &frame.projection {
        projection.verify_exit(&m, formal, &completion, &frame.arguments)?;
        let materializations = m.region_materializations.as_ref().ok_or("native saved object tracking")?;
        let saved_strings = crate::return_region::discard_materializations(
            &Default::default(), &mut m.state.clone(), materializations,
        ).ok_or("native binding changes a saved collection or String")?;
        if matches!(&completion, Completion::Return(value) if saved_strings.contains(value)) {
            return Err("native binding returns a saved String".into());
        }
    }
    if frame.environment {
        use crate::request_resources::Resource;
        let registry = m.recursive_methods.borrow();
        let function = &registry.functions[frame.function];
        for (input, pointer) in function.environment_inputs.iter().zip(&frame.arguments[function.source_arity..]) {
            let Input::Resource(resource) = input else { continue };
            let reference = m.state.env.get(&Value::text(resource.key())).ok_or("native Rack resource escaped its binding")?;
            if Resource::recognize(&m.state, reference) != Some(*resource) {
                return Err(format!("native body changes the canonical {} binding", resource.key()).into());
            }
            if *resource == Resource::Input {
                let cursor = m.state.object(reference)?.ivars.get("@position").and_then(request_environment::shared);
                if cursor != Some((pointer, request_environment::Domain::cursor())) {
                    return Err("native body replaces the Rack input cursor binding".into());
                }
            }
        }
    }
    if let Some((prefix, receiver)) = &frame.assignment {
        if !m.state.object(receiver)?.ivars.is_empty() || m.state.frozen.contains(&receiver.local()?) {
            return Err("String computation changes its receiver".into());
        }
        if let Completion::Return(value) = &completion {
            if !m.stack.last().is_some_and(|activation| activation.pc == prefix.end)
                || expr::types(value) != Some(Types::BYTES)
            {
                return Err("String computation did not reach the assignment".into());
            }
        }
    }
    if frame.value_producer || (!frame.environment && !frame.string_producer) {
        let materializations = m.region_materializations.as_ref().ok_or("native saved object tracking")?;
        if !materializations.is_empty() {
            let saved_strings = crate::return_region::discard_materializations(
                &Default::default(), &mut m.state.clone(), materializations,
            ).ok_or("native body mutates or exposes saved storage")?;
            if matches!(&completion, Completion::Return(value) if saved_strings.contains(&m.resolve(value))) {
                return Err("native body returns a saved String".into());
            }
        }
    }
    let mut allocations = vec![];
    if frame.environment || frame.string_producer {
        let materializations = m.region_materializations.as_ref().ok_or("native saved object tracking")?;
        let saved_strings = crate::return_region::discard_materializations(
            &Default::default(), &mut m.state.clone(), materializations,
        ).ok_or("native projected body changes a saved collection or String")?;
        if let Completion::Return(value) = &mut completion {
            let projected_request = frame.environment && frame.projection.is_some();
            let shared_result = !projected_request && frame.environment && m.environment_projections
                && (matches!(value, Value::Local(_)) || expr::types(value)
                    .is_some_and(|types| types.contains(crate::heap_regions::COLLECTIONS)));
            // A saved receiver may delegate the entire request to another
            // activation. Export its existing runtime reference, or install
            // fresh storage once at the return edge, as for a projected
            // receiver. The collection's shape and aliases travel with it.
            if shared_result && !materializations.is_empty() {
                return Err("native shared result may alias materialized saved storage".into());
            }
            if let Some((formal, _)) = frame.projection.as_ref().filter(|_| projected_request && Projection::array_result_mode() != "0") {
                if let Some(template) = crate::native_results::projected_array(&m, &formal.receiver(), value, frame.first_local) {
                    *value = template;
                }
            }
            if let Some((formal, _)) = frame.projection.as_ref().filter(|(_, p)| projected_request && p.object_inputs) {
                if let Some(result) = formal.result(value) {
                    *value = result;
                }
            }
            if shared_result || projected_request && matches!(value, Value::Local(_)) {
                let (represented, pending) = request_environment::represented(&mut m, value)?;
                allocations.extend(pending);
                *value = represented;
            }
            if frame.string_producer
                && !crate::return_region::private_string(&m.expressions.borrow(), value, 0, &frame.arguments, 0)
            {
                return Err("native String producer result must have private identity".into());
            } else if !(crate::native_results::is_projected_array(value) || crate::native_results::is_projected_object(value)
                || expr::types(value).is_some_and(|types| types.subset(
                if projected_request { Types(511) }
                else if shared_result { Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT).union(crate::heap_regions::COLLECTIONS) }
                else if frame.environment { Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT) }
                else { Types::OPTIONAL_BYTES }
            ))) || saved_strings.contains(value)
            {
                return Err("native projected body needs a represented return".into());
            }
        }
    }
    for value in &frame.arguments {
        let Value::Dynamic { id, types } = value else {
            continue;
        };
        if !types.contains(Types::BYTES) {
            continue;
        }
        let resolved = m.resolve(value);
        if resolved != *value
            && !matches!(resolved, Value::Dynamic { id: other, .. } if other == *id)
            && !(resolved == Value::Nil && types.contains(Types::NIL))
        {
            return Err("recursive call mutates a String argument".into());
        }
    }
    let regular_return = matches!(completion, Completion::Return(_));
    let fresh_only = regular_return && frame.value_producer;
    let payload = match &mut completion {
        Completion::Return(value) => Some(value),
        Completion::Control(transfer) if crate::native_transfers::known_throw(transfer) => {
            let Value::Transfer { value, .. } = transfer else { unreachable!() };
            Some(value.as_mut())
        }
        _ => None,
    };
    if let Some(value) = payload {
        let collected = fresh_only.then(|| crate::structured_lower::return_collected(
            &mut m, value, frame.first_local, frame.first_expression,
        )).flatten();
        if let Some((represented, allocation)) = collected.or_else(|| (fresh_only || !regular_return)
            .then(|| crate::structured_lower::return_split(&mut m, value)).flatten())
        {
            *value = represented;
            allocations.push(allocation);
        } else if fresh_only && *value != Value::Nil && !matches!(value, Value::Local(_)) {
            return Err("native value producer result needs fresh collection storage".into());
        }
        if expr::types(value).is_none() && !crate::native_results::opaque(value) {
            let fresh = crate::fresh_result::collection(
                &m, value, frame.first_local, frame.first_expression,
            );
            let (represented, pending) = match fresh {
                Ok(Some((represented, allocations))) => {
                    *value = represented;
                    let rid = m.recursive_methods.borrow().functions[frame.function].rid;
                    heap_strings::store(&m, Slot::Return(rid), value);
                    let registry = m.recursive_methods.clone();
                    let registry = registry.borrow();
                    crate::fresh_result::lower(completion, allocations, plan, slot, m,
                        &registry.functions[frame.function].parameters, frame.first_expression);
                    return Ok(());
                }
                Ok(None) if fresh_only =>
                    return Err("native value producer result needs fresh collection storage".into()),
                Ok(None) => crate::runtime_hashes::native_value(&mut m, value)?,
                Err(error @ Failure::NeedSharedCollectionFreeze) => return Err(error),
                Err(error) if fresh_only => return Err(error),
                Err(fresh_error) => crate::runtime_hashes::native_value(&mut m, value)
                    .map_err(|error| match error {
                        Failure::Refusal(_) => fresh_error,
                        error => error,
                    })?,
            };
            *value = represented;
            allocations.extend(pending);
        }
        if !regular_return {
            let arena = m.expressions.borrow();
            let types = expr::types(value).ok_or("native throw payload needs a represented value")?;
            if types.contains(Types::ARRAY) && !crate::runtime_hashes::collection_origin(&m, value)
                || types == Types::INT && !arena.integer_interval(value, 64).is_some_and(|(low, high)|
                    low >= crate::integer_limits::MINIMUM && high <= crate::integer_limits::MAXIMUM)
            {
                return Err("native throw payload needs a shared Array or bounded Integer".into());
            }
        }
        let rid = m.recursive_methods.borrow().functions[frame.function].rid;
        heap_strings::store(&m, Slot::Return(rid), value);
    }
    if let Completion::Raise(error) = &completion {
        if let Some(packed) = crate::native_arguments::pack_shared_cause(&mut m, error, &mut allocations)? {
            completion = Completion::Raise(packed);
        }
    }
    if let Completion::Raise(error @ Value::Error { .. }) = &mut completion {
        if let Some(test) = crate::shared_exceptions::nested_case(&m, error) {
            let yes = plan.push(Node::Response);
            let no = plan.push(Node::Response);
            plan.nodes[slot.0 as usize] = Node::Branch { test: test.clone(), yes, no };
            let mut chosen = m.clone();
            chosen.state.assume(test.clone(), true);
            m.state.assume(test, false);
            finish(plan, yes, chosen, completion.clone())?;
            return finish(plan, no, m, completion);
        }
        let Value::Error { message, cause, .. } = error else { unreachable!() };
        **message = m.resolve(message);
        let original = cause.as_ref().clone();
        let observed = crate::shared_exceptions::cause(&m, error, &original);
        if let Some(alternatives) = crate::exception_union::Alternatives::exception(&observed) {
            let possible = alternatives.possible(&m);
            let (code, variant) = *possible.first().ok_or("native exception cause alternatives")?;
            if possible.len() > 1 {
                let test = alternatives.test(&m, vec![code]);
                let yes = plan.push(Node::Response);
                let no = plan.push(Node::Response);
                plan.nodes[slot.0 as usize] = Node::Branch { test: test.clone(), yes, no };
                let mut chosen = m.clone();
                chosen.state.assume(test.clone(), true);
                m.state.assume(test, false);
                finish(plan, yes, chosen, completion.clone())?;
                return finish(plan, no, m, completion);
            }
            let Value::Error { cause, .. } = error else { unreachable!() };
            **cause = variant.clone();
        }
        let Value::Error { class, message, identity, backtrace, cause, .. } = error else { unreachable!() };
        if crate::exception_union::Alternatives::exception(&observed).is_none() {
            **cause = observed;
        }
        if **message == Value::Nil {
            **message = Value::text(class);
        }
        if **cause != Value::Nil {
            let payload = crate::native_arguments::prepare_cause(&mut m, error, &mut allocations, 0)?;
            let Value::Error { identity, .. } = error else { unreachable!() };
            **identity = crate::exceptions::native_identity(payload.pointer, false);
        } else {
            if let Some(pointer) = m.state.exception_pointers.get(identity.as_ref()) {
                **identity = crate::exceptions::native_identity(pointer.clone(), false);
            }
            if matches!(backtrace.as_ref(), Value::Local(_)) {
                if let Value::Local(id) = backtrace.as_ref() {
                    if let Some(trace) = m.state.runtime_arrays.get(id) {
                        **backtrace = trace.clone();
                    }
                }
                if matches!(backtrace.as_ref(), Value::Local(_)) {
                    let trace = m.state.object(backtrace)?;
                    if trace.class != "Array" || trace.kind != "Array"
                        || !trace.ivars.is_empty() || !trace.pairs.is_empty()
                        || trace.data.iter().any(|value| expr::types(value) != Some(Types::BYTES))
                    {
                        return Err("native error requires a represented backtrace".into());
                    }
                    let items = trace.data.iter().map(|value| m.resolve(value)).collect();
                    **backtrace = m.expressions.borrow_mut().fresh(Expr::ArrayLiteral { items }, Types::ARRAY);
                }
            }
        }
    }
    let shape = crate::array_facts::returned_shape(
        &completion, &m.expressions.borrow(), &m.array_facts, &m.iterator_hash_reads, &allocations, frame.first_expression,
        &m.recursive_methods.borrow().functions[frame.function].parameters,
    );
    // A split exception can still revisit finish on each arm. Keep the
    // borrowed contracts until all checks on this exit are complete.
    if !m.state.array_contents.is_empty() { m.state.array_contents = Default::default(); }
    let exit = Node::Exit(std::rc::Rc::new(crate::plan::Exit {
        completion,
        state: m.state,
        effects: vec![],
    }));
    let target = if allocations.is_empty() {
        plan.nodes[slot.0 as usize] = exit;
        slot
    } else {
        let next = plan.push(exit);
        plan.nodes[slot.0 as usize] = Node::IteratorHash {
            action: (Action::Materialize { allocations }).into(), next,
        };
        next
    };
    if let Some(shape) = shape {
        plan.native_exit_array_shapes.insert(target, shape);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn outer_iterator_keeps_an_already_exported_native_backtrace() {
        let world = crate::world::World::new(serde_json::json!({
            "objects": [], "ireps": [], "classes": {}, "methods": {},
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        let mut arena = m.expressions.borrow_mut();
        let mut native = |field, ty| arena.fresh(Expr::NativeValue {
            event: 0, field, encoding: None, hash_values: None, array_values: None,
            dense_array: false, fresh_string: false,
        }, ty);
        let message = native(2, Types::BYTES);
        let identity = crate::exceptions::native_identity(native(4, Types(0)), true);
        let left = arena.fresh(Expr::HandlerValue {
            event: 2, field: 0, non_ascii: None, joined_string: false, shared_heap_read: false,
            encoding: None, modes: None, element: Some((Types::BYTES, None)),
        }, Types::ARRAY);
        let right = arena.fresh(Expr::BacktracePrefix {
            sites: None, items: vec![Value::text("inner")], tail: Value::Nil,
        }, Types::ARRAY);
        let trace = arena.fresh(Expr::BacktraceConcat { left, right: right.clone() }, Types::ARRAY);
        drop(arena);
        let error = |backtrace| Value::Error {
            class: "RuntimeError".into(), message: Box::new(message.clone()),
            identity: Box::new(identity.clone()), backtrace: Box::new(backtrace),
            cause: Box::new(Value::Nil), cause_explicit: false,
        };
        let Value::Error { backtrace, .. } = export_error(&mut m, &error(trace.clone())).unwrap() else { panic!() };
        assert_eq!(*backtrace, trace);
        assert!(export_error(&mut m, &error(right)).is_err());
    }

    #[test]
    fn native_writes_distinguish_new_collectors_from_existing_targets() {
        use crate::runtime_hashes::native_write_target;
        let world = crate::world::World::new(serde_json::json!({
            "objects": [], "ireps": [], "classes": {}, "methods": {},
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        let collector = |m: &Machine, fresh| {
            m.expressions.borrow_mut().fresh(crate::expr::Expr::EachHash {
                event: crate::ids::ExprId(0), values: None, fresh,
            }, Types::HASH)
        };
        let older = collector(&m, true);
        let receiver = collector(&m, false);
        m.native_frame = Some(Frame {
            function: 0, cell_demands: Default::default(), receiver: Some(receiver.clone()), arguments: vec![],
            distinct_exception_roots: false, trace: Value::Nil, first_local: 0,
            first_expression: m.expressions.borrow().nodes.len(),
            exception_arrays: vec![], projection: None, environment: false,
            tree_learning: None, environment_learning: None, string_producer: false, value_producer: false,
            transfer_targets: Default::default(), assignment: None,
        });
        assert!(native_write_target(&m, &receiver).is_ok());
        assert!(native_write_target(&m, &older).is_err());
        assert!(native_write_target(&m, &collector(&m, false)).is_err());
        assert!(native_write_target(&m, &collector(&m, true)).is_ok());
    }

    #[test]
    fn recursive_lookups_depend_on_the_unchanged_table_even_for_a_miss() {
        use crate::projection_reads::Graph;
        let world = crate::world::World::new(serde_json::json!({
            "classes": {"String": {"id": 1}, "Hash": {"id": 2}, "NilClass": {"id": 3}},
            "methods": {}, "ireps": [],
            "objects": [
                {"id": 10, "kind": "Hash", "entries": [[{"ref": 11}, true]], "default": false},
                {"id": 11, "kind": "String", "frozen": true, "bytes": "6162"}
            ]
        })).unwrap();
        let mut m = Machine::new(world.clone()).unwrap();
        m.contracts = Some(crate::admission::Contracts::new(world));
        let (root, state) = m.state.allocate("Node", "Instance", Default::default(), vec![]);
        let (graph, args) = Graph::capture(&state, &root, &[vec!["@absent".into()]], |_| None).unwrap();
        let (_, formal) = graph.bind(&mut m.state, 1, 0, &args);
        let projection = Projection { keywords: vec![], class: "Node".into(), graph,
            object_inputs: false, environment_argument: false, field: None };
        m.native_frame = Some(Frame {
            function: 0, cell_demands: Default::default(), receiver: None, arguments: args,
            distinct_exception_roots: false, trace: Value::Nil, first_local: 0, first_expression: 0,
            exception_arrays: vec![], projection: Some((formal, projection)), environment: false,
            tree_learning: None, environment_learning: None, string_producer: false, value_producer: false,
            transfer_targets: Default::default(), assignment: None,
        });
        for (key, expected) in [(Value::text("ab"), true), (Value::Nil, false)] {
            let reads = crate::state::snapshot::Reads::default();
            m.state.forbidden_saved_reads = crate::state::snapshot::Exclusions::tracking(Default::default(), reads.clone());
            let lookup = |m: &mut Machine| m.saved_hash_lookup(&Value::Saved(10), &key, false).unwrap();
            assert_eq!(lookup(&mut m), Some(Value::Bool(expected)));
            assert!(!reads.permits(&Default::default(), &im_rc::hashset![Value::Saved(10)]));
            m.state.forbidden_saved_reads.insert(Value::Saved(10));
            assert_eq!(lookup(&mut m), None);
        }
    }

    #[test]
    fn residual_inputs_recheck_the_current_projection_even_when_both_rows_are_empty() {
        use crate::projection_reads::{Capture, Graph};
        let world = crate::world::World::new(serde_json::json!({
            "objects": [], "ireps": [], "classes": {}, "methods": {},
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        let (root, state) = m.state.allocate("Node", "Instance", Default::default(), vec![]);
        let (child, state) = state.allocate("Node", "Instance", Default::default(), vec![]);
        let state = state.write(&root, "@child", child.clone()).unwrap();
        let (graph, args) = Graph::capture(&state, &root,
            &[vec!["@child".into(), "@absent".into()]], |_| None).unwrap();
        let (receiver, formal) = graph.bind(&mut m.state, 1, 0, &args);
        let nested = m.state.object(&receiver).unwrap().ivars["@child"].clone();
        let projection = Projection { keywords: vec![], class: "Node".into(), graph, object_inputs: false, environment_argument: false, field: Some("@out".into()) };
        m.native_frame = Some(Frame {
            function: 0, cell_demands: Default::default(), receiver: None, arguments: args,
            distinct_exception_roots: false, trace: Value::Nil, first_local: 0, first_expression: 0,
            exception_arrays: vec![], projection: Some((formal, projection)), environment: false,
            tree_learning: None, environment_learning: None, string_producer: false, value_producer: false,
            transfer_targets: Default::default(), assignment: None,
        });

        // Observe on the probe's heap, then bind the same access log to
        // other heap identities. Only the root may return an @out store.
        let (free, next) = m.state.allocate("Node", "Instance", Default::default(), vec![]);
        m.state = next;
        let log = |name: &str, write| {
            let mut capture = Capture::summary();
            capture.bind_inputs(std::slice::from_ref(&child));
            capture.observe(&child, name, &Value::Nil, write);
            capture.saved.unwrap()
        };
        let unknown = log("@unknown", false);
        assert!(unknown.permits_inputs(&m, std::slice::from_ref(&free)));
        assert!(!unknown.permits_inputs(&m, std::slice::from_ref(&nested)));
        assert!(log("@absent", false).permits_inputs(&m, std::slice::from_ref(&nested)));
        assert!(!log("@absent", true).permits_inputs(&m, std::slice::from_ref(&nested)));
        let write = log("@out", true);
        assert!(write.permits_inputs(&m, &[receiver]));
        assert!(!write.permits_inputs(&m, &[nested]));
        m.state.forbidden_saved_reads.insert(free.clone());
        assert!(!unknown.permits_inputs(&m, &[free]));
    }

    #[test]
    fn an_unsuccessful_producer_probe_is_still_a_restart_dependency() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {"Example#result": 7}, "objects": [],
            "ireps": [{"id": 7, "nregs": 2, "ilen": 4, "instructions": [
                {"pc": 0, "op": "LOADT", "args": [1]},
                {"pc": 1, "op": "JMPIF", "args": [1, 3]},
                {"pc": 2, "op": "HASH", "args": [1, 0]},
                {"pc": 3, "op": "RETURN", "args": [1]}
            ]}]
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        let call = Call { rid: 7, receiver: Value::Class("Example".into()), args: vec![],
            closure: Value::Nil, block: Value::Nil, entry: Some("Example#result".into()),
            keywords: vec![], destination: 0 };
        m.value_producers = false;
        assert!(value_producer(&m, &call).is_none());
        assert!(m.recursive_methods.borrow().independent_of_value_producers_since(0));
        m.value_producers = true;
        assert!(value_producer(&m, &call).is_none());
        assert!(!m.recursive_methods.borrow().independent_of_value_producers_since(0));
    }

    #[test]
    fn projected_integer_constants_keep_the_proved_input_and_bound_variants() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "ireps": [], "objects": []
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let literal = Value::int(400);
        let (kind, actual, _) = argument(&mut machine, &literal, Some((1, 0))).unwrap();
        let exact = |n| Kind::ProjectedInt { types: Types::INT, low: n, high: n };
        assert_eq!(kind, exact(400));
        assert_eq!(actual, literal);
        assert_eq!(argument(&mut machine, &literal, None).unwrap().0, Kind::Int);
        let (_, formal_value) = formal(&machine, &kind);
        assert_eq!(machine.expressions.borrow().integer_interval(&formal_value, 64), Some((400, 400)));
        let existing = [exact(0), exact(0), exact(1), exact(2), Kind::Int];
        assert!(admit_integer_constant(3, existing.iter()));
        let full = [exact(0), exact(1), exact(2), exact(3)];
        assert!(admit_integer_constant(1, full.iter()));
        assert!(!admit_integer_constant(4, full.iter()));
    }

    #[test]
    fn learned_exception_cases_stay_with_their_request_inputs() {
        use crate::{exception_union::ArgumentCase, native_arguments::{Argument, Shape}};
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "ireps": [], "objects": []
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let (receiver, state) = machine.state.allocate("App", "Instance", Default::default(), vec![]);
        machine.state = state;
        let (graph, _) = crate::projection_reads::Graph::capture(
            &machine.state, &receiver, [], |_| None,
        ).unwrap();
        let projection = Projection { keywords: vec![], class: "App".into(), graph, object_inputs: false, environment_argument: false, field: None };
        let shape = |class: &str| Shape::Concrete {
            class: class.into(), encoding: None, frozen: false, message: true, trace: true, cause: None,
        };
        let inputs = |value| vec![Input::Header("REQUEST_METHOD".into(), value)];
        let make_group = |known, other| ExceptionArgumentSharing {
            index: 0, other: vec![],
            context: ExceptionProjection { projection: projection.clone(), environment_inputs: inputs(known) },
            cases: ["ArgumentError", other].into_iter()
                .map(|class| ArgumentCase::from_concrete(&shape(class), 0).unwrap()).collect(),
        };
        let post = Some(Rc::new(b"POST".to_vec()));
        let mut groups = ExceptionGroups::new();
        remember_exception_arguments(&mut groups, [(1, vec![make_group(None, "TypeError")])].into());
        remember_exception_arguments(&mut groups, [(1, vec![make_group(post.clone(), "RangeError")])].into());
        assert_eq!(groups[&1].len(), 2);

        let mut kinds = [Kind::Exception(Argument { alias: 0, status: None, shape: shape("TypeError") })];
        let mut statuses = Vec::new();
        assert!(!share_exception_argument(&groups[&1], &projection, &inputs(post), &mut kinds, &mut statuses));
        assert!(statuses.is_empty());
        assert!(share_exception_argument(&groups[&1], &projection, &inputs(None), &mut kinds, &mut statuses));
        assert_eq!(statuses, [Value::int(2)]);
        assert!(matches!(&kinds[0], Kind::Exception(Argument {
            status: Some(0), shape: Shape::Alternatives(cases), ..
        }) if cases.len() == 2));
    }

    #[test]
    fn repeated_field_projection_keeps_the_escaped_string_and_its_live_tag() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "ireps": [], "objects": []
        })).unwrap();
        let machine = Machine::new(world).unwrap();
        let value = {
            let mut arena = machine.expressions.borrow_mut();
            arena.shared_string_retags = true;
            arena.fresh_copy(Value::text("item"))
        };
        let (kind, first) = projected_field(&machine, &value).unwrap();
        assert!(matches!(kind, Kind::ProjectedBytes { encoding: Encoding::Utf8, .. }));
        machine.expressions.borrow_mut().note_string_escape(&first);
        let (kind, second) = projected_field(&machine, &value).unwrap();
        assert!(matches!(kind, Kind::BytesWithRuntimeEncoding { types: Types::BYTES, .. }));
        assert_eq!(first, second);
    }

    #[test]
    fn joined_string_arguments_use_the_runtime_encoding_tag() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "ireps": [], "objects": []
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let value = machine.expressions.borrow_mut().fresh(Expr::HandlerValue {
            event: 0, field: 0, non_ascii: None, joined_string: true, shared_heap_read: false,
            encoding: None, modes: None, element: None,
        }, Types::BYTES);
        let (kind, transported, allocations) = argument(&mut machine, &value, None).unwrap();
        assert!(matches!(kind, Kind::BytesWithRuntimeEncoding { types: Types::BYTES, .. }));
        assert_eq!(transported, value);
        assert!(allocations.is_empty());
        assert!(!machine.expressions.borrow().shared_string_retags);
        machine.expressions.borrow_mut().shared_string_retags = true;
        let (kind, transported, allocations) = argument(&mut machine, &value, None).unwrap();
        assert!(matches!(kind, Kind::BytesWithRuntimeEncoding { types: Types::BYTES, .. }));
        assert_eq!(transported, value);
        assert!(allocations.is_empty());
    }

    #[test]
    fn only_unambiguous_exception_rows_can_share_a_status() {
        let error = |status, input| Raised {
            status, class: "ArgumentError".into(), encoding: None, private_message: false,
            frozen_message: None, cause: None, cause_writes: vec![], argument: None, cause_argument: None,
            input_tags: Some([input].into()),
        };
        let check = |second| {
            let mut s = Summary { errors: vec![error(5, 1), second], ..Summary::default() };
            s.share_error_status();
            (s.errors_by_input, s.errors[1].status)
        };
        let mut split = Summary {
            errors: vec![error(5, 1), error(6, 1), error(7, 2), error(8, 2)],
            ..Summary::default()
        };
        split.share_error_status();
        assert_eq!(split.errors.iter().map(|e| e.status).collect::<Vec<_>>(), [5, 6, 5, 6]);
        assert_eq!(check(error(7, 2)), (true, 5));
        assert_eq!(check(error(7, 1)), (false, 7));
        assert_eq!(check(Raised { input_tags: None, ..error(7, 2) }), (false, 7));
        assert_eq!(check(Raised { argument: Some(0), ..error(7, 2) }), (false, 7));
    }

    #[test]
    fn value_only_return_requires_a_single_normal_status() {
        assert!(!Summary::default().returns_only_status_zero());
        let normal = Summary { types: Types::NIL.0, normal_causes: vec![vec![]], ..Summary::default() };
        assert!(normal.returns_only_status_zero());

        let mut alternate = normal.clone();
        alternate.normal_causes.push(vec![]);
        assert!(!alternate.returns_only_status_zero());

        let mut thrown = normal.clone();
        thrown.throws.observe(crate::native_transfers::Exit::Tag("done".into()), crate::native_transfers::Payload {
            types: Types::NIL, encoding: None, array_values: None, array_shape: None, hash_values: None,
            regions: None, unknown_regions: false,
        });
        assert!(!thrown.returns_only_status_zero());

        let mut raised = normal;
        raised.errors.push(Raised {
            status: 1, class: "RuntimeError".into(), encoding: None, private_message: true,
            frozen_message: None, cause: None, cause_writes: vec![], argument: None, cause_argument: None, input_tags: None,
        });
        assert!(!raised.returns_only_status_zero());
    }

    #[test]
    fn repeated_array_argument_keeps_its_promoted_header() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "ireps": [], "objects": []
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let array = machine.allocate_literal_array(vec![Value::int(2)]);
        let (_, first, allocations) = argument(&mut machine, &array, None).unwrap();
        assert_eq!(allocations.len(), 1);
        let (_, second, allocations) = argument(&mut machine, &array, None).unwrap();
        assert_eq!(first, second);
        assert!(allocations.is_empty());
    }

    #[test]
    fn empty_array_argument_keeps_the_snapshot_identity() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "ireps": [],
            "objects": [
                {"id": 1, "kind": "Array", "elements": [], "frozen": false},
                {"id": 2, "kind": "Array", "elements": [1], "frozen": false}
            ]
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let empty = Value::Saved(1);
        assert_eq!(saved_empty_array(&machine, &empty), Some(1));
        assert_eq!(saved_empty_array(&machine, &Value::Saved(2)), None);

        let local = machine.materialize(&empty).unwrap();
        assert_eq!(saved_empty_array(&machine, &local), Some(1));
        let mut mutated = machine.clone();
        mutated.state = mutated.state.replace_data(&local, vec![Value::int(1)]).unwrap();
        assert_eq!(saved_empty_array(&mutated, &local), None);
        assert_eq!(saved_empty_array(&mutated, &empty), None);

        let mut transported = machine.clone();
        transported.state.runtime_arrays.insert(local.local().unwrap(), Value::Nil);
        assert_eq!(saved_empty_array(&transported, &local), None);
        transported.state.runtime_arrays.clear();
        transported.state.escaped_arrays.insert(local.local().unwrap());
        assert_eq!(saved_empty_array(&transported, &local), None);
        machine.state.forbidden_saved_reads.insert(empty);
        assert_eq!(saved_empty_array(&machine, &local), None);
    }
}
