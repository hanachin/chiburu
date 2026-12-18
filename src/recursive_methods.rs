//! Source-derived recursive functions. A body is emitted only after its normal
//! and exceptional result domains stop growing. No request observations enter
//! either the signature or the fixed point.
use crate::{
    builtins::Failure,
    environment_instances::{Borrow, Formal},
    expr::{self, Encoding, Expr, Types},
    heap_strings::{self, Slot},
    html_content_type::Span,
    ids::{ExprId, NodeId},
    instance_projection::{Binding, Projection},
    machine::{Call, Completion, Machine, Step},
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
mod restart;
mod retry;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Kind {
    Bytes { types: Types, encoding: Encoding },
    ProjectedBytes { types: Types, encoding: Encoding, valid: bool },
    LiteralBytes { encoding: Encoding, bytes: Rc<Vec<u8>> },
    BytesWithRuntimeEncoding { types: Types, valid: bool, non_binary: bool },
    RetaggableBytes(Types),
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
        matches!(self, Self::Params | Self::Heap(..) | Self::FreshHeap(..))
    }

    pub(crate) fn bytes(&self) -> Option<Types> {
        match self {
            Self::Bytes { types, .. } | Self::ProjectedBytes { types, .. } => Some(*types),
            Self::LiteralBytes { .. } => Some(Types::BYTES),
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
    hash_values: Option<Types>,
    hash_keys: Option<crate::hash_read_facts::Keys>,
    array_values: Option<Types>,
    array_shape: Option<crate::array_facts::Shape>,
    heap_regions: Option<crate::heap_regions::Regions>,
    unknown_collection_result: bool,
    dense_array: bool,
    fresh_string: bool,
    preserves_header_content_type: bool,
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

    fn throws(&self) -> impl Iterator<Item = (u32, &Rc<str>, &crate::native_transfers::Payload)> {
        let first = self.last_error_status + self.normal_causes.len().saturating_sub(1) as u32 + 1;
        self.throws.cases().enumerate().map(move |(index, (tag, payload))| (first + index as u32, tag, payload))
    }

    pub(crate) fn status_for_throw(&self, tag: &str) -> Option<u32> {
        self.throws().find_map(|(status, known, _)| (known.as_ref() == tag).then_some(status))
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
    pub rid: u64,
    pub receiver: Value,
    receiver_kind: Option<Kind>,
    projection: Option<Projection>,
    pub(crate) environment: bool,
    learned_environment: bool,
    source_arity: usize,
    environment_inputs: Vec<Input>,
    borrow: Option<Borrow>,
    request_receiver: bool,
    rack_helper: Option<RackHelper>,
    rack_continuation: Option<usize>,
    rack_shape: Option<crate::rack_native::Shape>,
    environment_used: std::collections::BTreeSet<Rc<str>>,
    span: Option<Span>,
    assignment: Option<crate::assignment_prefix::Prefix>,
    string_producer: bool,
    value_producer: bool,
    throw_targets: BTreeSet<Rc<str>>,
    pub entry: Option<String>,
    kinds: Vec<Kind>,
    active_exception: Option<usize>,
    distinct_exception_roots: bool,
    ambient_independent: bool,
    excluded_objects: im_rc::HashSet<Value>,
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

// Across admission restarts only a complete, closed prefix can be replayed.
// Exact arena equality makes expression/event IDs and their scopes identical.
// Heap writes and newly learned admission facts make the prefix ineligible.
#[derive(Debug, Default)]
pub(crate) struct RestartCache {
    pub(crate) declined_outlines: BTreeSet<crate::return_region::DeclinedOutline>,
    pub(crate) outline_work: BTreeMap<(crate::return_region::DeclinedOutline, &'static str), u64>,
    // An optional field projection cannot export changes to borrowed Strings.
    // Retain the decision to try the inline path; it still analyzes the source.
    declined_borrowed_writes: BTreeSet<BorrowedWriteSite>,
    entry: Option<RestartEntry>,
    groups: restart::Cache,
    pub(crate) observed_exception_arguments: ExceptionGroups,
}

impl RestartCache {
    pub(crate) fn advance_pass(&mut self, profile: &crate::analysis_profile::Run) {
        self.groups.advance(profile);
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
    freeze: bool,
}

impl BorrowedWriteSite {
    fn new(m: &Machine, record: u64, projection: &Projection, arity: usize) -> Self {
        let arena = m.expressions.borrow();
        Self {
            record, owner: projection.class.clone(), arity, nested_arrays: m.nested_array_domain(),
            writes: arena.shared_string_writes, retags: arena.shared_string_retags,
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
    throw_targets: BTreeSet<Rc<str>>,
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
        if registry.solving || registry.visits != 0 || !caller.world.dispatch_unchanged()
            || arena.nodes.len() > MAX_RESTART_INPUT_EXPRESSIONS
            || function.environment || function.projection.is_some()
            || function.span.is_some() || function.string_producer || function.value_producer || function.assignment.is_some()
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
            throw_targets: function.throw_targets.clone(),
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
            || function.environment || function.projection.is_some() || function.span.is_some()
            || function.string_producer || function.value_producer || function.assignment.is_some() || function.receiver_kind.is_some()
            || self.entry != function.entry || self.receiver != function.receiver
            || self.kinds != function.kinds || self.excluded_objects != function.excluded_objects
            || self.throw_targets != function.throw_targets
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
                || f.span.is_some() || f.string_producer || f.value_producer || f.assignment.is_some()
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
    rack: Option<crate::rack_native::Shape>,
    cells: cell_demands::Demands,
}

impl ObservedResult {
    fn of(f: &Function) -> Self {
        Self {
            summary: f.summary.clone(), environment: f.environment_used.clone(),
            stores: f.forwarded_stores.clone(), rack: f.rack_shape.clone(),
            cells: f.cell_demands.snapshot(),
        }
    }

    fn matches(&self, f: &Function) -> bool {
        self.summary == f.summary && self.environment == f.environment_used
            && self.stores == f.forwarded_stores && self.rack == f.rack_shape
            && self.cells == f.cell_demands
    }
}

// Only provisional bodies in this solve are reused. Completed bodies, proofs,
// and their expression arena already share the lifetime of the registry.
#[derive(Clone, Debug, Default)]
pub(crate) struct BodyReads {
    pending: BTreeMap<usize, ObservedResult>,
    heap: BTreeMap<heap_strings::Query, heap_strings::Answer>,
    unstable: bool,
}

impl BodyReads {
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
struct RejectedProjection {
    record: u64,
    entry: Option<String>,
    projection: Option<Projection>,
    environment_receiver: Option<Value>,
    learned_environment: bool,
    source_arity: usize,
    environment_inputs: Vec<Input>,
    borrow: Option<Borrow>,
    request_receiver: bool,
    rack_helper: Option<RackHelper>,
    rack_continuation: Option<usize>,
    span: Option<Span>,
    assignment: Option<crate::assignment_prefix::Prefix>,
    string_producer: bool,
    value_producer: bool,
    throw_targets: BTreeSet<Rc<str>>,
    arguments: Vec<Kind>,
    active_exception: Option<usize>,
    distinct_exception_roots: bool,
    ambient_independent: bool,
    excluded_objects: im_rc::HashSet<Value>,
}

impl Function {
    pub(crate) fn whole_source(&self, record: u64) -> bool {
        self.rid == record && self.span.is_none() && self.rack_continuation.is_none()
            && self.assignment.is_none() && self.rack_helper.is_none()
    }

    pub(crate) fn projected_object_inputs(&self) -> bool {
        self.learned_environment && self.projection.as_ref().is_some_and(|p| p.object_inputs)
    }

    pub(crate) fn shares_receiver_fields(&self) -> bool {
        self.learned_environment && self.projection.as_ref().is_some_and(|p| p.field.is_none())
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
                Kind::BytesWithRuntimeEncoding { .. } => "bytes_with_runtime_encoding",
                Kind::RetaggableBytes(_) => "retaggable_string",
                Kind::Bool | Kind::LiteralBool(_) => "boolean", Kind::Params => "shared_params",
                Kind::LiteralSymbol(_) => "literal_symbol",
                Kind::LiteralClass(_) => "literal_class",
                Kind::SavedArgument(_) => "saved_argument",
                Kind::InstanceArgument(_) => "instance_argument",
                Kind::ExceptionClass(_) => "exception_class",
                Kind::Heap(..) | Kind::FreshHeap(..) => "shared_heap",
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
        if self.learned_environment {
            report["source_environment"] = true.into();
        }
        if self.environment {
            let used = |input: &&Input| self.rack_continuation.is_none() || self.environment_used.contains(input.key());
            let keys: Vec<_> = self.environment_inputs.iter().filter(used)
                .filter(|input| !matches!(input, Input::Presence(_))).map(Input::key).collect();
            report["environment_dependencies"] = serde_json::json!(keys);
            let shared: Vec<_> = self.environment_inputs.iter().filter(used)
                .filter(|input| matches!(input, Input::Cell(..) | Input::ExceptionSlot(..))).map(Input::key).collect();
            if !shared.is_empty() {
                report["environment_cells"] = serde_json::json!(shared);
            }
        }
        if let Some(helper) = &self.rack_helper {
            report["rack_helper"] = serde_json::json!(helper.name());
        }
        if self.request_receiver {
            report["request_instance_projection"] = serde_json::json!("@env");
        }
        if let Some(borrow) = &self.borrow {
            report["borrowed_environment"] = serde_json::json!(borrow.keys());
        }
        if let Some(pc) = self.rack_continuation {
            report["rack_continuation"] = serde_json::json!(pc);
            report["rack_response"] = serde_json::json!(self.rack_shape.is_some());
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
        if let Some(span) = self.span {
            report["source_span"] = serde_json::json!([span.start, span.end]);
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
    pub(crate) learned_environment: bool,
    pub(crate) environment_learning: Option<Rc<RefCell<request_environment::DemandBatch>>>,
    pub(crate) string_producer: bool,
    pub(crate) value_producer: bool,
    pub(crate) throw_targets: BTreeSet<Rc<str>>,
    pub(crate) assignment: Option<(crate::assignment_prefix::Prefix, Value)>,
    borrow: Option<Formal>,
    request_receiver: Option<Value>,
    pub(crate) request_headers: Option<RequestHeaders>,
    rack_helper: Option<RackHelper>,
    pub(crate) rack_continuation: Option<(u64, usize)>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct RequestHeaders {
    pub(crate) receiver: Value,
    initial: Rc<crate::state::Instance>,
    runtime: Option<Value>,
}

pub(crate) struct Invocation {
    pub action: Option<Action>,
    pub result: Option<Value>,
    pub first_normal_status: Option<Value>,
    pub errors: Vec<(Value, Value, Vec<(Value, Value)>)>,
    pub throws: Vec<(Value, Value)>,
    pub normal_causes: Vec<(Option<Value>, Vec<(Value, Value)>)>,
    pub normal_binding_writes: Vec<(Value, crate::binding_postconditions::Stored)>,
    pub normal_hash_writes: Vec<(Value, crate::native_postconditions::Key, Types)>,
    pub binding: Option<Binding>,
    pub frame_options: Option<Value>,
    pub rack: Option<RackContinuation>,
    pub assignment: Option<crate::assignment_prefix::Prefix>,
    pub rack_helper: Option<&'static str>,
}

pub(crate) struct RackContinuation {
    pub pc: usize,
    pub shape: Option<crate::rack_native::Shape>,
    pub continues: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum RackHelper {
    Warning,
    PathCleanup,
    JsonVector { class: String, headers: JsonHeaders },
    HeaderTail { class: String, span: crate::rack_native::HeaderTail },
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum JsonHeaders {
    Empty,
    ContentType,
    Shared,
}

impl RackHelper {
    fn carries_frame_options(&self) -> bool {
        matches!(self, Self::HeaderTail { span, .. } if span.frame_options)
    }

    fn name(&self) -> &'static str {
        match self {
            Self::Warning => "native_rack_warn",
            Self::PathCleanup => "native_rack_path_cleanup",
            Self::JsonVector { .. } => "native_rack_json_vector",
            Self::HeaderTail { span, .. } if span.frame_options => "native_frame_options_tail",
            Self::HeaderTail { .. } => "native_rack_header_tail",
        }
    }
}

#[derive(Clone)]
struct EnvironmentCall {
    inputs: Vec<Input>,
    borrow: Option<Borrow>,
    request_receiver: bool,
    rack_helper: Option<RackHelper>,
    arguments: Vec<(Kind, Value)>,
    seeds: Vec<(usize, Rc<str>, Value, request_environment::Domain)>,
    rack_continuation: Option<usize>,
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
    for function in functions.iter().filter(|f| f.learned_environment && f.projection.is_some() && f.body.is_some()) {
        if !function.kinds.iter().any(|kind| matches!(kind,
            Kind::Exception(crate::native_arguments::Argument { shape: crate::native_arguments::Shape::Concrete { .. }, .. })
        )) {
            continue;
        }
        by_record.entry(function.rid).or_default().push(function);
    }
    for narrow in functions.iter().filter(|f| f.learned_environment && f.projection.is_some() && f.body.is_some()) {
        let Some(projected) = by_record.get(&narrow.rid) else { continue };
        for wide in projected.iter().copied().filter(|wide| wide.id != narrow.id) {
            if wide.entry != narrow.entry || wide.projection != narrow.projection
                || wide.environment_inputs != narrow.environment_inputs || wide.borrow != narrow.borrow
                || wide.source_arity != narrow.source_arity || wide.kinds.len() != narrow.kinds.len()
                || wide.receiver_kind != narrow.receiver_kind || wide.active_exception != narrow.active_exception
                || wide.distinct_exception_roots != narrow.distinct_exception_roots
                || wide.ambient_independent != narrow.ambient_independent || wide.throw_targets != narrow.throw_targets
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

fn borrow_environment(m: &Machine, call: &Call) -> Option<Borrow> {
    let inputs = std::iter::once(&call.receiver).chain(&call.args)
        .chain([&call.closure, &call.block]).collect::<Vec<_>>();
    Borrow::environment(&m.state, &inputs)
}

fn rack_environment(m: &Machine, call: &Call, pc: Option<usize>) -> EnvironmentCall {
    // Header and mutable key classes are fixed by the admitted source method. The
    // native body refuses a read outside the representable part of that set.
    const HEADERS: [&str; 23] = [
        "CONTENT_LENGTH", "CONTENT_TYPE", "HTTPS", "HTTP_CLIENT_IP", "HTTP_FORWARDED",
        "HTTP_HOST", "HTTP_ORIGIN", "HTTP_REFERER", "HTTP_X_FORWARDED_FOR",
        "HTTP_X_FORWARDED_HOST", "HTTP_X_FORWARDED_PORT", "HTTP_X_FORWARDED_PROTO",
        "HTTP_X_FORWARDED_SCHEME", "HTTP_X_FORWARDED_SSL", "HTTP_X_ORIGIN", "HTTP_X_REAL_IP",
        "HTTP_X_REQUESTED_WITH", "QUERY_STRING", "REQUEST_METHOD", "SERVER_NAME", "SERVER_PORT",
        "rack.methodoverride.original_method", "rack.session",
    ];
    let mut out = EnvironmentCall { inputs: vec![], arguments: vec![], seeds: vec![],
        borrow: borrow_environment(m, call), request_receiver: false, rack_helper: None, rack_continuation: pc };
    for key in HEADERS {
        let value = m.resolve(&request_environment::value(m, key.as_bytes()));
        if let Some(kind) = header_kind(m, &value) {
            let present = request_environment::presence(m, &Value::text(key), &value);
            out.inputs.extend([request_environment::header_input(m, key.into(), &value), Input::Presence(key.into())]);
            out.arguments.extend([(kind, value), (presence_kind(&present), present)]);
        }
    }
    for key in ["PATH_INFO", "rack.url_scheme"] {
        let key_value = Value::text(key);
        let (pointer, encoding) = if let Some((pointer, encoding)) = m.state.env.get(&key_value)
            .and_then(request_environment::shared)
        {
            (pointer.clone(), encoding)
        } else {
            let value = m.resolve(&request_environment::value(m, key.as_bytes()));
            let Some(Kind::ProjectedBytes { encoding, .. }) = header_kind(m, &value) else { continue };
            out.seeds.push((out.arguments.len(), key.into(), value, encoding.into()));
            (Value::Nil, encoding.into())
        };
        out.inputs.push(Input::Cell(key.into(), encoding, false));
        out.arguments.push((encoding.kind(), pointer));
    }
    out
}

fn independent(m: &Machine, call: &Call) -> bool {
    crate::control_context::active(&m.stack) == Value::Nil && independent_source(m, call)
}

fn independent_source(m: &Machine, call: &Call) -> bool {
    m.rack_resources
        && call.block == Value::Nil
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

fn argument(m: &mut Machine, value: &Value, projected_slot: Option<(u64, usize)>) -> Result<(Kind, Value, Vec<Allocation>), Failure> {
    let mut value = m.resolve(value);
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
        let (encoding, tracked, runtime_encoding, shared_heap_read) = {
            let arena = m.expressions.borrow();
            let runtime_encoding = arena.shared_string_retags.then(|| arena.known_valid(&value));
            let shared_heap_read = matches!(&value, Value::Dynamic { id, .. } if matches!(
                arena.nodes[id.0 as usize], Expr::HandlerValue { shared_heap_read: true, .. }
            ));
            (arena.encoding(&value), heap_strings::tracked(&arena, &value), runtime_encoding, shared_heap_read)
        };
        if types == Types::NIL {
            Kind::Bytes { types, encoding: Encoding::Utf8 }
        } else if let Some(encoding) = encoding {
            Kind::Bytes { types, encoding }
        } else if let Some(valid) = runtime_encoding {
            Kind::BytesWithRuntimeEncoding { types, valid, non_binary: false }
        } else if tracked && shared_heap_read {
            // Keep the String's encoding when passing a shared heap read
            // to a native body that can inspect it.
            return Err(Failure::NeedSharedStringRetags);
        } else if tracked {
            return heap_argument(m, &value);
        } else {
            // A joined String can carry its own encoding tag even when no
            // single encoding describes all incoming values.
            return Err(Failure::NeedSharedStringRetags);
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
            let previous = registry.functions.iter().filter(|f| f.rid == rid && f.learned_environment)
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
    if let Value::Local(id) = value {
        if m.iterator_local_start.is_some_and(|start| *id < start)
            && m.iterator_append_target != Some(*id)
            && !m.state.runtime_hashes.contains_key(id)
            && m.state.object(value).is_ok_and(|object| object.kind == "Hash")
        {
            // Materialize a captured Hash once at the loop boundary. A
            // per-iteration promotion would replace the caller's identity.
            return Err(Failure::NeedHashPromotion(*id));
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
            if m.state.frozen.contains(id) {
                return None;
            }
            m.state.runtime_arrays.get(id).or_else(|| m.state.runtime_hashes.get(id))?.clone()
        }
        _ => value,
    };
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
        Kind::ProjectedBytes { types, encoding: arena.encoding(&value)?, valid: arena.known_valid(&value) }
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
        Kind::LiteralBytes { .. } => Types::BYTES,
        Kind::BytesWithRuntimeEncoding { types, .. } | Kind::RetaggableBytes(types) => *types,
        Kind::Int | Kind::FiniteInt(_) => Types::INT,
        Kind::ProjectedInt { types, .. } => *types,
        Kind::Bool | Kind::LiteralBool(_) => Types::BOOL,
        Kind::LiteralSymbol(_) | Kind::LiteralClass(_) | Kind::ExceptionClass(_) | Kind::SavedArgument(_) | Kind::InstanceArgument(_) => Types::NIL,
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
    if matches!(kind, Kind::RetaggableBytes(_)) {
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

fn request_fields() -> indexmap::IndexMap<String, Value> {
    [("@env".into(), Value::Environment), ("@ip".into(), Value::Nil),
        ("@params".into(), Value::Nil)].into_iter().collect()
}

fn request_method_environment(m: &Machine, call: &Call) -> Option<EnvironmentCall> {
    const AUTHORITY: &[&str] = &[
        "HTTP_FORWARDED", "HTTP_HOST", "HTTP_X_FORWARDED_HOST", "SERVER_NAME", "SERVER_PORT",
    ];
    const SCHEME: &[&str] = &[
        "HTTPS", "HTTP_FORWARDED", "HTTP_X_FORWARDED_PROTO",
        "HTTP_X_FORWARDED_SCHEME", "HTTP_X_FORWARDED_SSL",
    ];
    const PORT: &[&str] = &[
        "HTTPS", "HTTP_FORWARDED", "HTTP_HOST", "HTTP_X_FORWARDED_HOST",
        "HTTP_X_FORWARDED_PORT", "HTTP_X_FORWARDED_PROTO", "HTTP_X_FORWARDED_SCHEME",
        "HTTP_X_FORWARDED_SSL", "SERVER_NAME", "SERVER_PORT",
    ];
    let (headers, scheme) = match call.entry.as_deref()? {
        "Rack::Request::Helpers#forwarded_port" => (&["HTTP_FORWARDED", "HTTP_X_FORWARDED_PORT"][..], false),
        "Rack::Request::Helpers#forwarded_authority" => (&["HTTP_FORWARDED", "HTTP_X_FORWARDED_HOST"][..], false),
        "Rack::Request::Helpers#forwarded_scheme" => (&[
            "HTTP_FORWARDED", "HTTP_X_FORWARDED_PROTO", "HTTP_X_FORWARDED_SCHEME",
        ][..], false),
        "Rack::Request::Helpers#authority" | "Rack::Request::Helpers#host" => (AUTHORITY, false),
        "Rack::Request::Helpers#scheme" => (SCHEME, true),
        "Rack::Request::Helpers#port" => (PORT, true),
        _ => return None,
    };
    if !m.rack_resources || call.block != Value::Nil || call.closure != Value::Nil
        || !call.args.is_empty() || !call.keywords.is_empty()
        || crate::control_context::active(&m.stack) != Value::Nil
        || m.array_callback_depth > u8::from(m.native_frame.is_some())
        || m.stack.iter().any(|frame| frame.record.id == call.rid)
    {
        return None;
    }
    if !rack_request(m, &call.receiver) {
        return None;
    }
    let mut out = EnvironmentCall {
        inputs: vec![], arguments: vec![], seeds: vec![], borrow: None,
        request_receiver: true, rack_helper: None,
        rack_continuation: None,
    };
    for &key in headers {
        let key_value = Value::text(key);
        let value = if m.native_frame.is_some() {
            m.resolve(m.state.env.get(&key_value)?)
        } else {
            m.resolve(&request_environment::value(m, key.as_bytes()))
        };
        let kind = header_kind(m, &value)?;
        let present = request_environment::presence(m, &key_value, &value);
        out.inputs.extend([request_environment::header_input(m, key.into(), &value), Input::Presence(key.into())]);
        out.arguments.extend([(kind, value), (presence_kind(&present), present)]);
    }
    if scheme {
        // Keep a shared binding when the enclosing Rack body owns one.
        // A standalone scheme call can read the current value directly.
        const SCHEME_KEY: &str = "rack.url_scheme";
        let key = Value::text(SCHEME_KEY);
        let binding = m.state.env.get(&key)?;
        if let Some((pointer, encoding)) = request_environment::shared(binding) {
            out.inputs.push(Input::Cell(SCHEME_KEY.into(), encoding, false));
            out.arguments.push((encoding.kind(), pointer.clone()));
        } else if call.entry.as_deref() == Some("Rack::Request::Helpers#scheme") {
            let value = m.resolve(binding);
            let kind = header_kind(m, &value)?;
            let present = request_environment::presence(m, &key, &value);
            out.inputs.extend([Input::Header(SCHEME_KEY.into(), None), Input::Presence(SCHEME_KEY.into())]);
            out.arguments.extend([(kind, value), (presence_kind(&present), present)]);
        } else {
            return None;
        }
    }
    Some(out)
}

fn rack_request(m: &Machine, value: &Value) -> bool {
    let Ok(object) = m.state.object(value) else { return false };
    object.class == "Rack::Request" && object.kind == "Instance"
        && object.ivars == request_fields() && object.data.is_empty() && object.pairs.is_empty()
        && value.local().is_ok_and(|id| !m.state.frozen.contains(&id))
}

fn rack_helper_environment(m: &mut Machine, call: &Call) -> Option<EnvironmentCall> {
    let entry = call.entry.as_deref()?;
    if !matches!(entry, "Rack::Protection::Base#warn" | "Rack::Protection::JsonCsrf#has_vector?"
        | "Rack::Protection::PathTraversal#cleanup")
        || m.native_frame.is_some() || m.array_callback_depth != 0
        || !independent(m, call) || !matches!(call.receiver, Value::Saved(_))
    {
        return None;
    }
    if entry == "Rack::Protection::PathTraversal#cleanup" {
        let [path] = call.args.as_slice() else { return None };
        let value = m.resolve(path);
        let kind = header_kind(m, &value)?;
        if expr::types(&value) != Some(Types::BYTES) {
            return None;
        }
        return Some(EnvironmentCall {
            inputs: vec![], seeds: vec![], borrow: None, request_receiver: false,
            rack_helper: Some(RackHelper::PathCleanup),
            arguments: vec![(kind, value)], rack_continuation: None,
        });
    }
    let [first, second] = call.args.as_slice() else { return None };
    if entry == "Rack::Protection::Base#warn" {
        if first != &Value::Environment {
            return None;
        }
        let value = m.resolve(second);
        let kind = header_kind(m, &value)?;
        return Some(EnvironmentCall {
            inputs: vec![], seeds: vec![], borrow: borrow_environment(m, call),
            request_receiver: false, rack_helper: Some(RackHelper::Warning),
            arguments: vec![(kind, value)], rack_continuation: None,
        });
    }
    if !rack_request(m, first) {
        return None;
    }
    let id = second.local().ok()?;
    let headers = m.state.heap.get(&id)?;
    if headers.kind != "Hash" || !matches!(headers.class.as_str(), "Hash" | "Rack::Headers")
        || !headers.ivars.is_empty() || !headers.data.is_empty() || headers.default != Value::Nil
        || m.state.frozen.contains(&id)
    {
        return None;
    }
    let class = headers.class.clone();
    let runtime_hash = m.state.runtime_hashes.get(&id).cloned();
    let (content_type, shared) = if let Some(hash) = runtime_hash {
        use crate::{hash_read_facts::Key, native_postconditions};
        let key = Key::Literal(native_postconditions::Key::Bytes(b"content-type".to_vec()));
        if let Some(value) = m.iterator_hash_reads.get(&hash, &key, false) {
            let value = m.resolve(value);
            ((value != Value::Nil).then_some(value), None)
        } else {
            let types = crate::runtime_hashes::value_domain(&m.expressions.borrow(), &hash);
            if !types.subset(Types::OPTIONAL_BYTES) {
                return None;
            }
            (None, Some((Kind::Heap(Types::HASH, Some(types)), hash)))
        }
    } else {
        let mut content_type = None;
        for (key, value) in &headers.pairs {
            let key = m.expressions.borrow().literal_bytes(&m.resolve(key))?;
            if key == b"content-type" {
                content_type = Some(m.resolve(value));
            }
        }
        (content_type, None)
    };
    if !crate::rack_native::content_type_lookup(m, &class) {
        return None;
    }
    let headers = if shared.is_some() {
        JsonHeaders::Shared
    } else if content_type.is_some() {
        JsonHeaders::ContentType
    } else {
        JsonHeaders::Empty
    };
    let mut request = EnvironmentCall {
        inputs: vec![], arguments: vec![], seeds: vec![], borrow: None,
        request_receiver: false, rack_helper: Some(RackHelper::JsonVector { class, headers }),
        rack_continuation: None,
    };
    for key in request_environment::REFERRER_HEADERS.into_iter().chain([
        "HTTP_ORIGIN", "HTTP_X_ORIGIN", "HTTP_X_REQUESTED_WITH",
    ]) {
        let value = m.resolve(&request_environment::value(m, key.as_bytes()));
        let kind = header_kind(m, &value)?;
        request.inputs.push(Input::Header(key.into(), None));
        request.arguments.push((kind, value));
    }
    if let Some(value) = content_type {
        let mut kind = header_kind(m, &value)?;
        if let Some((bytes, encoding)) = m.expressions.borrow().literal_content(&value)
            .filter(|(bytes, _)| bytes.len() <= 128 && bytes.is_ascii())
        {
            kind = Kind::LiteralBytes { bytes: bytes.into(), encoding };
        }
        request.arguments.push((kind, value));
    }
    request.arguments.extend(shared);
    Some(request)
}

fn string_producer(m: &Machine, call: &Call) -> Option<Target> {
    if !matches!(call.entry.as_deref(), Some(
        "CGI::Escape#escapeHTML" | "CGI::Escape#escape_html" | "CGI::Escape#h" | "SingletonClass:Rack::MediaType#type"
    )) || !independent_source(m, call)
        || !matches!(call.receiver, Value::Saved(_) | Value::Class(_))
        || m.stack.iter().any(|frame| frame.record.id == call.rid)
    {
        return None;
    }
    let [argument] = call.args.as_slice() else { return None };
    let value = m.resolve(argument);
    // These source bodies prove that the returned String is private and
    // that the caller's String is unchanged. The argument tag can be read
    // inside the body, even when the caller cannot name its encoding.
    let kind = string_kind(m, &value, true)?;
    (matches!(value, Value::Dynamic { .. }) && m.expressions.borrow().literal_bytes(&value).is_none())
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
    use crate::opcode::Opcode;
    let Some(record) = m.records.get(&call.rid) else { return Ok(None) };
    let active = crate::control_context::active(&m.stack);
    let writes_receiver = record.instructions.iter().any(|ins| ins.op == Opcode::SetIvar);
    let eligible = m.environment_projections && m.rack_resources
        && call.closure == Value::Nil && call.block == Value::Nil && call.keywords.is_empty()
        && (active == Value::Nil || active_exception_argument(m, &call.args, &active).is_some());
    let receiver = m.state.object(&call.receiver).ok().filter(|object| object.kind == "Instance");
    let inputs = receiver.filter(|object| eligible && m.native_frame.is_none()
        && record.instructions.len() <= 256
        && call.args.iter().chain(object.ivars.values()).any(|v| crate::projection_reads::instance(&m.state, v)))
        .and_then(|_| crate::projection_reads::callees::plan(m, call));
    let projected = eligible && (inputs.is_some() || receiver.is_some_and(|object| {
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
    let inline_limit = if m.native_admission.borrow().compact_request_methods {
        8
    } else if record.catch_handlers.is_empty() {
        16
    } else {
        64
    };
    if projected && inputs.is_none() && !writes_receiver && record.instructions.len() <= inline_limit {
        if record.instructions.len() > 8 {
            m.native_admission.borrow_mut().used_discovery_inlining = true;
        }
        return Ok(None);
    }
    let saved = matches!(call.receiver, Value::Saved(_) | Value::Class(_))
        && call.args == [Value::Environment] && independent(m, call);
    if !(projected || saved) || m.array_callback_depth != u8::from(m.native_frame.is_some())
        || m.native_frame.as_ref().is_some_and(|frame| !frame.learned_environment)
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
    let max_keys_with_writes = if saved { 8 } else { 10 };
    let mut widened = false;
    for _ in 0..64 {
        // Retry wide read-only contracts as usual (e.g. nested middleware).
        // Inlining wide mutable contracts avoids rebuilding the callee each
        // time another shared input or write domain is discovered.
        if keys.len() > max_keys_with_writes && keys.values().any(|(writable, _)| *writable) {
            return Ok(None);
        }
        let declined = shared_environment && saved
            && m.native_admission.borrow().declined_wide_environment.contains(&call.rid);
        if declined && keys.values().any(|(_, domain)| domain.is_some_and(request_environment::Domain::broad_exception_domain)) {
            return Ok(None);
        }
        let mut candidate = shared_environment.then(|| m.clone());
        let mut pending_allocations = vec![];
        let mut out = EnvironmentCall { inputs: vec![], arguments: vec![], seeds: vec![],
            borrow: None, request_receiver: false, rack_helper: None, rack_continuation: None };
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
                out.inputs.extend([request_environment::header_input(input, key.clone(), &value), Input::Presence(key.clone())]);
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
                if let Some(plan) = admission.input_sets.get(&call.rid) {
                    for (input, (kind, _)) in out.inputs.iter().zip(&mut out.arguments) {
                        if let Input::Header(key, _) = input { plan.apply_header(key, kind); }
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

fn referrer_independent(m: &Machine, call: &Call) -> bool {
    call.entry.as_deref() == Some("Rack::Protection::Base#referrer")
        && m.native_frame.as_ref().is_none_or(|frame|
            matches!(frame.rack_helper, Some(RackHelper::JsonVector { .. })))
        && independent(m, call) && call.args == [Value::Environment]
        && !m.stack.iter().any(|frame| frame.record.id == call.rid)
}

fn referrer_arguments(m: &Machine) -> Option<Vec<(Kind, Value)>> {
    request_environment::REFERRER_HEADERS.into_iter().map(|key| {
        let value = if m.native_frame.is_some() {
            m.state.env.get(&Value::text(key))?.clone()
        } else {
            request_environment::value(m, key.as_bytes())
        };
        let value = m.resolve(&value);
        Some((header_kind(m, &value)?, value))
    }).collect()
}

/// Split only when one runtime String mode is preventing reuse of an
/// established header specialization. All represented modes remain reachable.
fn header_mode(
    m: &Machine, call: &Call, headers: &[(Kind, Value)],
) -> Option<(usize, Result<Encoding, Value>)> {
    let registry = m.recursive_methods.borrow();
    let mut replacements = registry.functions.iter().filter_map(|f| {
        if f.rid != call.rid || f.receiver != call.receiver || f.body.is_none()
            || f.kinds.len() != headers.len() || f.environment_inputs.len() != headers.len()
            || !f.environment_inputs.iter().zip(request_environment::REFERRER_HEADERS)
                .all(|(input, key)| matches!(input, Input::Header(actual, _) if actual.as_ref() == key))
        {
            return None;
        }
        let mut replacement = None;
        for (index, ((actual, _), formal)) in headers.iter().zip(&f.kinds).enumerate() {
            if actual == formal {
                continue;
            }
            match (actual, formal) {
                (Kind::BytesWithRuntimeEncoding { types, .. },
                    Kind::ProjectedBytes { types: expected, encoding, .. })
                    if types == expected && replacement.is_none() => replacement = Some((index, *encoding)),
                _ => return None,
            }
        }
        replacement
    });
    let (index, preferred) = replacements.next()?;
    drop(replacements);
    drop(registry);
    let value = &headers[index].1;
    let test = crate::string_encoding::is_encoding(m, value, preferred);
    let mode = match crate::branch_facts::known(m, &test) {
        Some(true) => Ok(preferred),
        Some(false) => crate::string_encoding::resolve_mode(m, value).map_err(|step| {
            let Step::Refine { value, .. } = step else { unreachable!("encoding refinement") };
            value
        }),
        None => Err(test),
    };
    Some((index, mode))
}

pub(crate) fn header_argument_case(m: &Machine, call: &Call) -> Option<Value> {
    if !referrer_independent(m, call) {
        return None;
    }
    let headers = referrer_arguments(m)?;
    header_mode(m, call, &headers)?.1.err()
}

pub(crate) fn invoke(m: &mut Machine, call: &Call) -> Result<Option<Invocation>, Failure> {
    if m.world.request_dispatch_changed {
        return Ok(None);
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
    if let Some(environment) = rack_helper_environment(m, call) {
        return invoke_with(m, call, Target::Environment(environment));
    }
    if let Some(environment) = request_method_environment(m, call) {
        for input in &environment.inputs {
            note_environment(m, input.key().as_bytes());
        }
        return invoke_with(m, call, Target::Environment(environment));
    }
    if call.entry.as_deref() == Some("Rack::Protection::Base#call")
        && m.native_frame.is_none() && m.array_callback_depth == 0 && independent(m, call)
        && call.args == [Value::Environment] && matches!(call.receiver, Value::Saved(_))
    {
        if let Some(pc) = m.records.get(&call.rid).and_then(|record| crate::rack_native::continuation(record)) {
            let environment = rack_environment(m, call, Some(pc));
            if let Some(invocation) = invoke_with(m, call, Target::Environment(environment))? {
                return Ok(Some(invocation));
            }
            let environment = rack_environment(m, call, Some(crate::rack_native::AFTER_ACCEPTS));
            return invoke_with(m, call, Target::Environment(environment));
        }
    }
    if referrer_independent(m, call) {
        let Some(mut headers) = referrer_arguments(m) else { return Ok(None) };
        if let Some((index, Ok(encoding))) = header_mode(m, call, &headers) {
            if let Kind::BytesWithRuntimeEncoding { types, valid, .. } = headers[index].0 {
                headers[index].0 = Kind::ProjectedBytes { types, encoding, valid: valid || encoding == Encoding::Binary };
            }
        }
        for key in request_environment::REFERRER_HEADERS {
            note_environment(m, key.as_bytes());
        }
        let inputs = request_environment::REFERRER_HEADERS.into_iter().map(|key| Input::Header(key.into(), None)).collect();
        let environment = EnvironmentCall { inputs, arguments: headers, seeds: vec![], borrow: None, request_receiver: false, rack_helper: None, rack_continuation: None };
        return invoke_with(m, call, Target::Environment(environment));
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
            let observed = projection.observed;
            m.native_admission.borrow_mut().preflights += 1;
            match invoke_with(m, call, Target::Instance(projection, binding, kind, value, fields)) {
                Err(Failure::NeedProjection(demand)) if demand.record == call.rid => {
                    m.native_admission.borrow_mut().learn(&demand)?;
                    if demand.writable {
                        return Ok(None);
                    }
                    continue;
                }
                Ok(Some(invocation)) => {
                    if observed {
                        m.native_admission.borrow_mut().admit(call.rid);
                    }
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
            if pass.producer_site_hints.is_some() && pass.dirty && !pass.compact_request_methods && m.native_frame.is_none() {
                if let (Some(frame), Some(Value::Dynamic { id, types })) = (m.stack.last(), &invocation.result) {
                    if types.contains(Types::NIL) && types.contains(crate::heap_regions::COLLECTIONS) {
                        m.last_collection_producer = Some((*id, (frame.record.id, frame.pc, call.rid)));
                    }
                }
            }
            return Ok(Some(invocation));
        }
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
    if discovered(m, call.rid) && !direct_self_call(m, call)
        && !m.stack.iter().any(|frame| frame.record.id == call.rid)
        && !m.suspended_methods.iter().any(|(record, _)| *record == call.rid)
        && call.args.iter().any(|value| {
            let Value::Local(id) = m.resolve(value) else { return false; };
            m.state.heap.get(&id).is_some_and(|object| object.kind == object.class && match object.kind.as_str() {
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

pub(crate) fn invoke_header_tail(
    m: &mut Machine, stop: Option<usize>,
) -> Result<Option<(crate::rack_native::HeaderTail, Invocation)>, Failure> {
    if m.world.request_dispatch_changed {
        return Ok(None);
    }
    if !m.rack_resources || m.array_callback_depth != 0 {
        return Ok(None);
    }
    let Some((span, class, headers)) = crate::rack_native::header_tail(m) else { return Ok(None) };
    if crate::control_context::active(&m.stack) != Value::Nil || stop.is_some_and(|stop| stop <= span.end) {
        return Ok(None);
    }
    let id = headers.local()?;
    if let Some(hash) = m.state.runtime_hashes.get(&id).cloned() {
        return call_header_tail(m, span, class, hash).map(|result| result.map(|call| (span, call)));
    }
    let Some(fields) = crate::rack_native::represented_headers(m, &headers) else { return Ok(None) };
    let has_media_type = {
        let arena = m.expressions.borrow();
        fields.iter().any(|(key, _)| {
            arena.literal_bytes(key).is_some_and(|key| key.eq_ignore_ascii_case(b"content-type"))
        })
    };
    if !span.frame_options && !has_media_type {
        return Ok(None);
    }
    let mut promoted = m.clone();
    let (hash, allocation) = crate::runtime_hashes::response_headers(&mut promoted, fields.clone());
    promoted.state.runtime_hashes.insert(id, hash.clone());
    crate::rack_native::common_header_reads(&mut promoted, &hash, std::iter::once(fields.as_slice()));
    let Some(mut call) = call_header_tail(&mut promoted, span, class, hash)? else { return Ok(None) };
    let Some(Action::NativeCall { allocations, .. }) = &mut call.action else { unreachable!("Rack header tail action") };
    allocations.insert(0, allocation);
    *m = promoted;
    Ok(Some((span, call)))
}

fn call_header_tail(
    m: &mut Machine, span: crate::rack_native::HeaderTail, class: String, hash: Value,
) -> Result<Option<Invocation>, Failure> {
    use crate::hash_read_facts::Key;
    use crate::native_postconditions::Key as HashKey;
    // FrameOptions starts after HTML detection and accesses a single
    // literal key. Only the XSS helper still needs to inspect Content-Type.
    let ascii_keys = m.iterator_hash_reads.get(&hash, &Key::AsciiHeaderKeys, false) == Some(&Value::Bool(true));
    if expr::types(&hash) != Some(Types::HASH)
        || (!span.frame_options && !ascii_keys)
        || !crate::runtime_hashes::value_domain(&m.expressions.borrow(), &hash).subset(Types::OPTIONAL_BYTES) {
        return Ok(None);
    }
    let reads = [Key::AsciiHeaderKeys, Key::RackContentType, Key::Literal(HashKey::Bytes(b"content-type".to_vec()))]
        .into_iter().filter_map(|key| {
            let value = m.iterator_hash_reads.get(&hash, &key, false)?.clone();
            Some((key, value))
        }).collect::<Vec<_>>();
    let frame = m.stack.last().ok_or("Rack header tail activation")?;
    let call = Call {
        rid: frame.record.id, receiver: frame.receiver.clone(), args: vec![],
        closure: Value::Nil, block: Value::Nil, entry: frame.entry.clone(),
        keywords: vec![], destination: 6,
    };
    let mut arguments = vec![(Kind::Heap(Types::HASH, Some(Types::OPTIONAL_BYTES)), hash.clone())];
    if span.frame_options {
        let Some((value, present)) = crate::rack_native::frame_options_value(m, &call.receiver) else {
            return Ok(None);
        };
        let html = crate::symbolic::condition(m, &m.resolve(&frame.registers[6]), false);
        arguments.extend([
            (Kind::BytesWithRuntimeEncoding { types: Types::OPTIONAL_BYTES, valid: false, non_binary: false }, value),
            (Kind::Bool, present),
            (Kind::Bool, html),
        ]);
    }
    let environment = EnvironmentCall {
        inputs: vec![], borrow: None, request_receiver: false, seeds: vec![], rack_continuation: None,
        rack_helper: Some(RackHelper::HeaderTail { class, span }),
        arguments,
    };
    let Some(result) = invoke_with(m, &call, Target::Environment(environment))? else { return Ok(None) };
    let Some(Action::NativeCall { function, .. }) = &result.action else { unreachable!("Rack header tail action") };
    let preserves = m.recursive_methods.borrow().functions[*function].summary.preserves_header_content_type;
    for (key, value) in reads {
        if preserves || (!span.frame_options && key == Key::AsciiHeaderKeys) {
            m.iterator_hash_reads.observe(hash.clone(), key, false, value);
        }
    }
    Ok(Some(result))
}

pub(crate) fn invoke_html_slice(m: &mut Machine, span: Span) -> Result<Option<(Span, Invocation)>, Failure> {
    if m.world.request_dispatch_changed {
        return Ok(None);
    }
    let Some(frame) = m.stack.last() else { return Ok(None) };
    if !m.rack_resources || m.array_callback_depth != 0
        || crate::control_context::active(&m.stack) != Value::Nil
        || !matches!(frame.receiver, Value::Saved(_))
        || m.resolve(&frame.receiver) != frame.receiver
        || m.state.forbidden_saved_reads.contains(&frame.receiver)
        || m.state.world_ivars.contains_key(&frame.receiver)
    {
        return Ok(None);
    }
    let value = m.resolve(&frame.registers[span.subject]);
    let Some(types) = expr::types(&value) else { return Ok(None) };
    if !types.contains(Types::BYTES) || !types.subset(Types::OPTIONAL_BYTES) {
        return Ok(None);
    }
    let kind = {
        let arena = m.expressions.borrow();
        if crate::string_encoding::known_frozen(&arena, &value, &m.state) {
            return Ok(None);
        }
        let valid = arena.known_valid(&value);
        if let Some(encoding) = arena.encoding(&value) {
            match (types == Types::BYTES).then(|| arena.literal_bytes(&value)).flatten()
                .filter(|bytes| bytes.len() <= 128 && bytes.iter().all(|byte| (0x20..=0x7e).contains(byte)))
            {
                Some(bytes) => Kind::LiteralBytes { bytes: bytes.into(), encoding },
                None => Kind::ProjectedBytes { types, encoding, valid },
            }
        } else if arena.shared_string_retags || arena.text_encoding_only(&value) {
            Kind::BytesWithRuntimeEncoding {
                types, valid, non_binary: arena.text_encoding_only(&value),
            }
        } else {
            return Ok(None);
        }
    };
    let members = frame.registers[4].clone();
    let mut call = Call {
        rid: frame.record.id,
        receiver: frame.receiver.clone(),
        args: vec![value.clone()],
        closure: Value::Nil,
        block: Value::Nil,
        entry: frame.entry.clone(),
        keywords: vec![],
        destination: span.subject,
    };
    for (owner, name) in [
        ("String", "[]"), ("Regexp", "match"), ("Regexp", "__search"),
        ("MatchData", "[]"), ("MatchData", "initialize"),
    ] {
        if crate::dynamic::verify(m, owner, name, true).is_err() {
            return Ok(None);
        }
    }
    // Keep the membership test inside the function when all accepted types
    // and the subject are known. A single normal Boolean can then be reused
    // without rebranching on the Regexp slice in each caller.
    if matches!(kind, Kind::LiteralBytes { .. }) {
        if let Some(accepted) = literal_html_types(m, &members) {
            let extended = Span { end: span.end + 1, result: 4, membership: true, ..span };
            let mut arguments = vec![(kind.clone(), value.clone())];
            call.args.extend(accepted.iter().map(|(_, value)| value.clone()));
            arguments.extend(accepted);
            if let Some(invocation) = invoke_with(m, &call, Target::Span(extended, arguments))? {
                return Ok(Some((extended, invocation)));
            }
            call.args.truncate(1);
        }
    }
    Ok(invoke_with(m, &call, Target::Span(span, vec![(kind, value)]))?
        .map(|invocation| (span, invocation)))
}

fn literal_html_types(m: &mut Machine, members: &Value) -> Option<Vec<(Kind, Value)>> {
    let members = m.materialize(members).ok()?;
    let array = m.state.object(&members).ok()?;
    if array.kind != "Array" || array.class != "Array" || array.data.len() > 8 {
        return None;
    }
    let values = array.data.clone();
    crate::dynamic::verify(m, "Array", "include?", false).ok()?;
    crate::dynamic::verify(m, "String", "==", false).ok()?;
    values.into_iter().map(|value| {
        let value = m.materialize(&value).ok()?;
        let (bytes, encoding) = m.expressions.borrow().literal_content(&value)?;
        (bytes.len() <= 128 && bytes.is_ascii())
            .then_some((Kind::LiteralBytes { encoding, bytes: bytes.into() }, value))
    }).collect()
}

#[derive(Clone)]
enum Target {
    Recursive,
    Instance(Projection, Binding, Kind, Value, Vec<Value>),
    Environment(EnvironmentCall),
    LearnedEnvironment(EnvironmentCall),
    ProjectedEnvironment(Projection, EnvironmentCall, Vec<Value>, Vec<crate::projection_reads::inputs::Fresh>),
    Span(Span, Vec<(Kind, Value)>),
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
    let recursive = matches!(target, Target::Recursive);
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
    let learned_environment = matches!(target, Target::LearnedEnvironment(_) | Target::ProjectedEnvironment(..));
    let environment = learned_environment || matches!(target, Target::Environment(_));
    let assignment = match &target { Target::Assignment(prefix, ..) => Some(*prefix), _ => None };
    let string_producer = matches!(target, Target::StringProducer(..)) || assignment.is_some();
    let value_producer = matches!(target, Target::ValueProducer(..));
    let throw_targets = crate::native_transfers::targets(m);
    let source_arity = if projected_environment { call.args.len() } else { 0 };
    let mut environment_inputs = Vec::new();
    let mut environment_seeds = Vec::new();
    let mut borrow = None;
    let mut request_receiver = false;
    let mut rack_helper = None;
    let mut rack_continuation = None;
    let span = match &target { Target::Span(span, ..) => Some(*span), _ => None };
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
        Target::Span(_, arguments) | Target::ValueProducer(arguments) => (None, None, arguments, None),
        Target::Environment(request) | Target::LearnedEnvironment(request) => (None, None, vec![], Some(request)),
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
    for (index, value) in call.args.iter().filter(|_| !environment || projected_environment).enumerate() {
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
            // A checked retag needs that identity even when the input encoding is known.
            let uses_retag = m.records.get(&call.rid).is_some_and(|record|
                record.symbols.iter().any(|symbol| symbol == "force_encoding"));
            let kind = match kind {
                Kind::Bytes { types, .. } | Kind::BytesWithRuntimeEncoding { types, .. }
                    if recursive && m.rack_resources && !m.pure_array_callback && uses_retag
                        && types.contains(Types::BYTES) => Kind::RetaggableBytes(types),
                Kind::BytesWithRuntimeEncoding { types: Types::BYTES, .. }
                    if recursive && m.rack_resources && !m.pure_array_callback => Kind::RetaggableBytes(Types::BYTES),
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
        borrow = request.borrow;
        request_receiver = request.request_receiver;
        rack_helper = request.rack_helper;
        rack_continuation = request.rack_continuation;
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
            &environment_inputs, &borrow, active_exception, distinct_exception_roots,
            !exception_arguments || ambient_independent, &throw_targets)?
    } else { None };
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
    let status_start = args.len();
    args.extend(statuses);
    let mut excluded_objects = im_rc::HashSet::new();
    if span.is_none() {
        excluded_objects.extend(m.state.forbidden_saved_reads.iter()
            .filter(|value| !matches!(value, Value::Local(_))).cloned());
        let memo = rack_helper.as_ref().is_some_and(RackHelper::carries_frame_options);
        excluded_objects.extend(m.state.world_ivars.keys()
            .filter(|value| !memo || *value != &call.receiver).cloned());
        excluded_objects.extend(
            m.state.aliases.keys()
                .filter(|key| matches!(key, Value::Saved(id) if m.world.objects[id]["frozen"] != true
                    && !((environment || string_producer) && m.saved_unchanged(*id))))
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
        f.rid == call.rid
            && f.entry == call.entry
            && f.receiver_kind == receiver_kind
            && (f.projection == projection || projected_environment && f.body.is_some()
                && f.projection.as_ref().zip(projection.as_ref()).is_some_and(|(formal, actual)|
                    formal.class == actual.class && formal.field == actual.field && formal.observed == actual.observed
                    && formal.object_inputs == actual.object_inputs
                    && formal.graph.accepts_cells(&actual.graph, m, &args[field_inputs.clone()], |slot, domain| {
                        f.parameters.get(field_inputs.start + slot).is_some_and(|&id| f.cell_demands.permits(id, domain))
                    })))
            && f.environment == environment
            && f.learned_environment == learned_environment
            && f.source_arity == source_arity
            && f.environment_inputs == environment_inputs
            && f.borrow == borrow
            && f.request_receiver == request_receiver
            && f.rack_helper == rack_helper
            && f.rack_continuation == rack_continuation
            && f.span == span
            && f.assignment == assignment
            && f.string_producer == string_producer
            && f.value_producer == value_producer
            && f.throw_targets == throw_targets
            && (request_receiver || receiver_kind.is_some() || projection.is_some() || f.receiver == call.receiver)
            && f.active_exception == active_exception
            && f.distinct_exception_roots == distinct_exception_roots
            && (!exception_arguments || f.ambient_independent == ambient_independent)
    };
    let (found, previous_exclusions) = {
        let registry = m.recursive_methods.borrow();
        let mut matches = registry.functions.iter().filter(|f| f.kinds == kinds && compatible(f));
        let first = matches.next();
        // An already analyzed body is usable only if it excluded every
        // snapshot object whose contents the caller cannot rely on.
        let found = first.into_iter().chain(matches)
            .find(|f| excluded_objects.is_subset(&f.excluded_objects)).map(|f| f.id);
        let found = found.or_else(|| {
            if !projected_environment || !exception_arguments {
                return None;
            }
            registry.functions.iter().find(|f| {
                f.body.is_some() && f.kinds.len() == kinds.len() && compatible(f)
                    && excluded_objects.is_subset(&f.excluded_objects)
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
                    "throw_matches": f.throw_targets == throw_targets,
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
        const SOURCE_SIGNATURE_LIMIT: usize = 128;
        let signature_limit = {
            let registry = m.recursive_methods.borrow();
            registry.functions.len() >= crate::return_region::NATIVE_EVENT_FUNCTIONS
                || registry.functions.iter().filter(|f| f.rid == call.rid)
                    .nth(SOURCE_SIGNATURE_LIMIT - 1).is_some()
        };
        if projection.is_some() || environment || span.is_some() || string_producer || value_producer {
            let signature = RejectedProjection {
                record: call.rid, entry: call.entry.clone(), projection: projection.clone(),
                environment_receiver: ((environment && !request_receiver && projection.is_none()) || span.is_some()
                    || string_producer || value_producer).then(|| call.receiver.clone()),
                learned_environment,
                source_arity,
                environment_inputs: environment_inputs.clone(),
                borrow: borrow.clone(),
                request_receiver,
                rack_helper: rack_helper.clone(),
                rack_continuation,
                span,
                assignment,
                string_producer,
                value_producer,
                throw_targets: throw_targets.clone(),
                arguments: kinds.clone(),
                active_exception,
                distinct_exception_roots,
                ambient_independent,
                excluded_objects: excluded_objects.clone(),
            };
            let registry = m.recursive_methods.borrow();
            if signature_limit || registry.rejected_projections.contains(&signature)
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
        } else if projection.is_none() && !request_receiver {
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
            cell_demands,
            id,
            incarnation,
            rid: call.rid,
            receiver,
            receiver_kind,
            projection,
            environment,
            learned_environment,
            source_arity,
            environment_inputs,
            borrow,
            request_receiver,
            rack_helper: rack_helper.clone(),
            rack_continuation,
            rack_shape: None,
            environment_used: Default::default(),
            span,
            assignment,
            string_producer,
            value_producer,
            throw_targets,
            entry: call.entry.clone(),
            kinds,
            active_exception,
            distinct_exception_roots,
            ambient_independent,
            excluded_objects,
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
                && (binding.is_some() || learned_environment || request_receiver || value_producer
                || call.entry.as_deref() == Some("Rack::Protection::Base#referrer"))))
    };
    if needs_build && !attempt.as_ref().is_some_and(|(_, start, _)| retry::restore(m, id, *start)) {
        if let Err(error) = build(m, id) {
            if learned_environment && matches!(error, Failure::Budget(_)) {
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
            if rack_continuation.is_some() || request_receiver || rack_helper.is_some() || string_producer || span.is_some()
                || learned_environment && m.recursive_methods.borrow().functions[id].projection.is_some()
            {
                let mut registry = m.recursive_methods.borrow_mut();
                if !matches!(error, Failure::NeedProjection(_) | Failure::NeedEnvironment(_) | Failure::NeedEnvironmentBatch(_)) {
                    *registry.rack_rejections.entry(format!("{error:?}")).or_default() += 1;
                }
            }
            let local_budget = (learned_environment || rack_continuation.is_some() || request_receiver || rack_helper.is_some() || string_producer || value_producer)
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
                let mut registry = m.recursive_methods.borrow_mut();
                registry.functions.truncate(id);
                // Neither a speculative union nor a tag missing from an
                // existing entry cell requires replaying the entire entry.
                // Keep this signature inline. A different cell domain or
                // argument shape gets its own proof.
                if !dependency_demand || shared_early_exception || bound_tags {
                    registry.rejected_projections.push(signature);
                    return Ok(None);
                }
                return Err(error);
            }
            return Err(error);
        }
    }
    if binding.is_some() || learned_environment || value_producer {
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
    let (summary, native_receiver, rack, environment_used, pure_warning) = {
        let registry = m.recursive_methods.borrow();
        let function = &registry.functions[id];
        retry::observe_call(&registry, id);
        cell_demands::Demands::forward(m, function, &args);
        if let Some(reads) = &m.native_dependencies {
            if function.body.is_none() {
                reads.borrow_mut().note(id, function);
            }
        }
        let receiver = function.receiver_kind.as_ref().map(|_| m.world.runtime_classes.class(&function.receiver).to_owned());
        let rack = function.rack_continuation.map(|pc| RackContinuation {
            pc, shape: function.rack_shape.clone(),
            continues: Types(function.summary.types).contains(Types::NIL),
        });
        let pure_warning = matches!(function.rack_helper, Some(RackHelper::Warning))
            && function.summary.errors.is_empty()
            && function.summary.throws().next().is_none()
            && function.body.as_ref().is_some_and(|body| {
                body.nodes.iter().all(|node| matches!(node,
                    Node::Exit(_) | Node::Jump(_) | Node::Branch { .. }))
            });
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
            && rack.is_none() && assignment.is_none() && binding.is_none()
            && summary.errors.is_empty() && summary.throws().next().is_none()
            && summary.normal_causes.as_slice() == [vec![]]
            && partitions::constant_exit(function).is_some();
        (summary, receiver, rack, function.environment_used.clone(), pure_warning || direct_constant)
    };
    if let Some(value) = summary.constant.clone().filter(|_| pure_warning) {
        return Ok(Some(Invocation {
            action: None, result: Some(value), errors: vec![], throws: vec![], normal_hash_writes: vec![], normal_binding_writes: vec![],
            first_normal_status: None,
            binding: None, frame_options: None, rack: None, assignment: None,
            normal_causes: vec![],
            rack_helper: matches!(rack_helper, Some(RackHelper::Warning)).then_some("native_rack_warn_constant"),
        }));
    }
    if rack.is_some() || rack_helper.is_some() {
        for (input, argument) in m.recursive_methods.borrow().functions[id].environment_inputs.iter().zip(&mut args) {
            if !environment_used.contains(input.key()) {
                *argument = Value::Nil;
            }
        }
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
        crate::string_replace::invalidate(m);
    }
    if learned_environment && m.recursive_methods.borrow().functions[id].projection.is_some() {
        crate::runtime_hashes::forget_frozen_checks(m);
    }
    if writes.hashes {
        let keep_reads = span.is_some() || matches!(rack_helper, Some(RackHelper::JsonVector { .. }));
        m.iterator_hash_reads.after_native_write(&m.recursive_methods.borrow().functions, id, &args, &m.expressions.borrow(), keep_reads);
    }
    if writes.arrays {
        crate::array_facts::after_native_call(&mut m.array_facts, &m.expressions.borrow(),
            &m.recursive_methods.borrow().functions, id, &args);
    }
    if binding.is_none() && span.is_none() && !summary.keeps_string_arguments_private {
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
    let replaces_frame = span.is_some() || matches!(rack_helper, Some(RackHelper::HeaderTail { .. }));
    let trace = trace(m, usize::from(replaces_frame))?;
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
        (test, Value::Transfer { kind: "throw".into(), target: Box::new(Value::Symbol(tag.clone())), value: Box::new(value) })
    }).collect();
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
    let exact_result = summary.exact.resolve(if learned_environment { &args } else { &call.args })
        .map(|value| crate::native_results::restore_projection(&mut m.state, call, value))
        .transpose()?;
    Ok(Some(Invocation {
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
        frame_options: rack_helper.as_ref().filter(|helper| helper.carries_frame_options())
            .map(|_| call.receiver.clone()),
        rack,
        assignment,
        rack_helper: rack_helper.as_ref().map(RackHelper::name),
    }))
}

fn trace(m: &mut Machine, skip: usize) -> Result<Value, Failure> {
    let frames = crate::backtrace_values::frames(m)?.into_iter().skip(skip).collect();
    let caller = m.native_frame.as_ref().map(|frame| frame.trace.clone());
    Ok(crate::backtrace_values::prepend(m, frames, caller))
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
        dense_array,
        ..
    } = arena.nodes[id.0 as usize]
    else {
        return Err("native error payload slot missing".into());
    };
    let mut field = |value: &Value, number, types| -> Result<Value, Failure> {
        let Value::Dynamic { id, .. } = value else {
            return Err("modified native error requires explicit loop export".into());
        };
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
                dense_array: false,
                fresh_string: false,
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
            dense_array,
            fresh_string: false,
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
        caller.expressions.borrow_mut().scope = outer_scope;
        return Ok(());
    }
    let entry = cache.as_ref().and_then(|_| RestartEntry::begin(caller));
    let local = reuse.then(|| retry::Capture::start(caller, first)).flatten();
    let previous_reads = caller.restart_reads.clone();
    let previous_admission_reads = caller.restart_admission_reads.clone();
    let previous_array_domain_read = caller.restart_array_domain_read.clone();
    if entry.is_some() || checkpoint.is_some() || local.is_some() {
        caller.restart_reads = Some(Rc::new(RefCell::new(BTreeMap::new())));
    }
    if checkpoint.is_some() || local.is_some() {
        caller.restart_admission_reads = Some(Rc::new(RefCell::new(BTreeSet::from([record]))));
        caller.restart_array_domain_read = Some(Rc::new(std::cell::Cell::new(false)));
    }
    let was_solving = std::mem::replace(&mut caller.recursive_methods.borrow_mut().solving, true);
    let result = solve(caller, first, reuse);
    caller.recursive_methods.borrow_mut().solving = was_solving;
    let charged = caller.recursive_methods.borrow().visits.saturating_sub(visits);
    let array_domain = caller.restart_array_domain_read.as_ref().is_some_and(|read| read.get());
    if let Some(capture) = local {
        if let Some(outer) = &previous_reads {
            outer.borrow_mut().extend(&*caller.restart_reads.as_ref().unwrap().borrow());
        }
        if let Some(outer) = &previous_admission_reads {
            outer.borrow_mut().extend(&*caller.restart_admission_reads.as_ref().unwrap().borrow());
        }
        capture.finish(caller, charged, result.is_ok());
    }
    if let Some((cache, input)) = groups.zip(checkpoint).filter(|_| result.is_ok()) {
        let decision = cache.borrow_mut().groups.store(caller, input, charged, restart::Reads::recorded(caller));
        caller.profile_run.restart_build(record, decision, charged);
    } else if let Some(reason) = ineligible {
        if charged >= restart::MIN_VISITS || !matches!(reason, "nested solve" | "outside request entry") {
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
    let mut work = dependencies::Worklist::default();
    let mut discovered = first;
    let mut rounds = crate::convergence::Rounds::new(caller.world.records.len());
    for pass in 1.. {
        let initial_functions = caller.recursive_methods.borrow().functions.len();
        let mut changed = false;
        let mut independent_binding = false;
        let mut guards_changed = false;
        let mut heap_changed = false;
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
            let binding = id == first && caller.recursive_methods.borrow().functions[id]
                .projection.as_ref().is_some_and(|projection| projection.field.is_some());
            let admission = binding.then(|| caller.native_admission.borrow().revision);
            let reads = (reuse || binding).then(|| Rc::new(RefCell::new(BodyReads::default())));
            let before = reuse.then(|| BodyConditions::snapshot(caller));
            let (plan, summary, entry_expression) = analyze_body(caller, id, reads.clone(), reason)?;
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
        let closed = plans.len() == 1 && {
            let registry = caller.recursive_methods.borrow();
            let function = &registry.functions[first];
            function.environment || function.span.is_some() || function.string_producer || function.value_producer
        };
        if heap_changed {
            let heap = caller.heap_strings.borrow();
            work.check_heap(|query| query.answer(&heap));
        }
        let another_round = changed && !closed && !(plans.len() == 1 && independent_binding);
        // A closed, single-body solve already used the decisions it made
        // (e.g. inlining after a rejected projection). Only reconsider
        // these guards when carrying a plan into a new round or when a
        // different body could have changed its assumptions. Heap and
        // recursive reads above can independently require another visit.
        let recheck = guards_changed && (another_round || plans.len() > 1);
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
            // Check the converged group together. A missing external body
            // still refuses admission, and no body is published on failure.
            for (&id, body) in &plans {
                let function = &registry.functions[id];
                let literal = function.kinds[..function.source_arity].iter()
                    .any(|kind| matches!(kind, Kind::LiteralBytes { .. }));
                if function.learned_environment && (literal || function.projection.as_ref()
                    .is_some_and(|projection| projection.graph.borrows_collection()))
                {
                    let candidate = |callee| plans.get(&callee).map(|pending| (&pending.plan, pending.entry_expression));
                    if let Some(reason) = crate::string_replace::projected_field_write(
                        &body.plan, body.entry_expression, &function.arguments, &registry.functions,
                        true, candidate,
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
                    private = crate::native_string_use::private_parameters(&plan, strings, &registry.functions);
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
                function.array_writes = crate::argument_writes::Writes::from_body(&plan, &function.parameters, entry_expression, crate::argument_writes::Family::Array);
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
            return Ok(());
        }
        let registry = caller.recursive_methods.borrow();
        rounds.next(pass, registry.functions.len() != initial_functions, || {
            registry.functions[first..].iter().map(|f| (f.rid, f.summary.clone())).collect::<Vec<_>>()
        }).map_err(|reason| Failure::Budget(format!("recursive inference round {pass}: {reason}")))?;
    }
    Err("recursive summaries did not reach a joint fixed point".into())
}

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
    child.iterator_blocks.clear();
    child.iterator_return = None;
    child.iterator_hash_source = None;
    child.hash_callback = false;
    child.effects.clear();
    child.outer_homes.clear();
    child.types.clear();
    child.state = Default::default();
    // A literal specialization still receives the original Ruby object. Its
    // bytes are known at entry until an ordered effect can change them.
    for (kind, value) in f.kinds.iter().zip(&f.arguments) {
        if let Kind::LiteralBytes { bytes, .. } = kind {
            crate::request_environment::assume_text(&mut child, value, bytes.clone());
        }
    }
    child.projection_capture = None;
    child.state.forbidden_saved_reads = if f.span.is_some() {
        // The only use of self is the structurally checked Regexp literal
        // send. Refuse all other saved state reads when analyzing this span.
        child.world.objects.keys().copied().map(Value::Saved)
            .filter(|value| value != &f.receiver)
            .chain(child.world.classes.keys().map(|name| Value::Class(name.as_str().into())))
            .collect()
    } else {
        f.excluded_objects.clone()
    };
    child.counts = Default::default();
    child.node_budget = if f.learned_environment && f.projection.is_none() {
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
        262144
    };
    child.branch_budget = 65536;
    child.nested_analysis_visits = 0;
    child.array_callback_depth = 1;
    child.capture_iterator_backtrace = true;
    child.iterator_append_target = None;
    child.iterator_local_start = Some(0);
    child.iterator_expression_start = None;
    child.iterator_hash_reads.clear();
    child.forget_array_reads();
    child.region_materializations = Some(Default::default());
    let mut projection_formal = None;
    let projection_offset = f.arguments.len() - f.projection.as_ref()
        .map_or(0, |projection| projection.graph.parameters.len());
    let receiver = if f.request_receiver {
        let (receiver, state) = child.state.allocate("Rack::Request", "Instance", request_fields(), vec![]);
        child.state = state;
        receiver
    } else if f.assignment.is_some() {
        let Value::Class(class) = &f.receiver else { return Err("missing assignment receiver class".into()) };
        let (receiver, state) = child.state.allocate(class, "Instance", Default::default(), vec![]);
        child.state = state;
        child.state.forbidden_saved_reads.insert(receiver.clone());
        receiver
    } else if let Some(projection) = &f.projection {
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
    let borrow = if let Some(borrow) = &f.borrow {
        let body = crate::request_resources::body(&mut child.expressions.borrow_mut(), child.rack_binary);
        Some(borrow.bind(&mut child.state, true, Some(&body))?.1)
    } else {
        None
    };
    let mut request_receiver = f.request_receiver.then(|| receiver.clone());
    let mut request_headers = None;
    let header_tail = if let Some(RackHelper::HeaderTail { class, span }) = &f.rack_helper {
        let (headers, state) = child.state.allocate(class, "Hash", Default::default(), vec![]);
        child.state = state;
        let hash = f.arguments[0].clone();
        child.state.runtime_hashes.insert(headers.local()?, hash.clone());
        if !span.frame_options {
            child.iterator_hash_reads.observe(hash, crate::hash_read_facts::Key::AsciiHeaderKeys, false, Value::Bool(true));
        }
        if span.frame_options {
            crate::rack_native::bind_frame_options(
                &mut child, receiver.clone(), f.arguments[1].clone(), f.arguments[2].clone(),
            );
        }
        Some((*span, headers))
    } else {
        None
    };
    let mut args = match &f.rack_helper {
        Some(RackHelper::Warning) => vec![Value::Environment, f.arguments[0].clone()],
        Some(RackHelper::PathCleanup) => f.arguments.clone(),
        Some(RackHelper::HeaderTail { .. }) => vec![Value::Nil],
        Some(RackHelper::JsonVector { class, headers: source }) => {
            let (request, state) = child.state.allocate("Rack::Request", "Instance", request_fields(), vec![]);
            let (headers, state) = state.allocate(class, "Hash", Default::default(), vec![]);
            child.state = state;
            let id = headers.local()?;
            let mut runtime = None;
            match source {
                JsonHeaders::Empty => {}
                JsonHeaders::ContentType => {
                    let value = f.arguments[f.environment_inputs.len()].clone();
                    child.state = child.state.update(&headers, |object| {
                        object.pairs.push((Value::text("content-type"), value));
                    })?;
                }
                JsonHeaders::Shared => {
                    let hash = f.arguments[f.environment_inputs.len()].clone();
                    child.state.runtime_hashes.insert(id, hash.clone());
                    runtime = Some(hash);
                }
            }
            request_receiver = Some(request.clone());
            request_headers = Some(RequestHeaders {
                receiver: headers.clone(),
                initial: child.state.heap[&id].clone(),
                runtime,
            });
            vec![request, headers]
        }
        None if f.request_receiver => vec![],
        None if f.learned_environment && f.projection.is_some() => f.arguments[..f.source_arity].to_vec(),
        None if f.environment => vec![Value::Environment],
        None => f.arguments[..projection_offset].to_vec(),
    };
    // A discovery run can continue after recording missing inputs or wider
    // cell shapes. Only a subsequent proof with no new demands may be published.
    let environment_learning = f.learned_environment
        .then(|| Rc::new(RefCell::new(request_environment::DemandBatch::new(id))));
    let mut exception_arrays = vec![];
    for (argument, kind) in args.iter_mut().zip(&f.kinds) {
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
        learned_environment: f.learned_environment,
        environment_learning: environment_learning.clone(),
        string_producer: f.string_producer,
        value_producer: f.value_producer,
        throw_targets: f.throw_targets.clone(),
        assignment: f.assignment.map(|prefix| (prefix, receiver.clone())),
        borrow,
        request_receiver,
        request_headers,
        rack_helper: f.rack_helper.clone(),
        rack_continuation: f.rack_continuation.map(|pc| (f.rid, pc)),
    });
    child.enter_for(Call {
        rid: f.rid,
        receiver,
        args,
        closure: Value::Nil,
        block: Value::Nil,
        entry: f.entry.clone(),
        keywords: vec![],
        destination: 0,
    }, reason)?;
    if let Some((span, headers)) = header_tail {
        let frame = child.stack.last_mut().ok_or("native Rack header tail activation")?;
        frame.pc = span.start;
        frame.registers[4] = headers.clone();
        frame.registers[7] = headers;
        if span.frame_options {
            frame.registers[6] = f.arguments[3].clone();
        }
        child.iterator_return = Some((frame.frame.local()?, span.end, 2));
        child.flush()?;
    }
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
    if let Some(span) = f.span {
        if matches!(f.kinds.as_slice(), [Kind::BytesWithRuntimeEncoding { non_binary: true, .. }]) {
            let binary = crate::string_encoding::is_encoding(&child, &f.arguments[0], Encoding::Binary);
            child.state.assume(binary, false);
        }
        let members = if span.membership {
            let (members, state) = child.state.allocate("Array", "Array", Default::default(), f.arguments[1..].to_vec());
            child.state = state;
            Some(members)
        } else {
            None
        };
        let frame = child.stack.last_mut().ok_or("native source span activation")?;
        frame.pc = span.start;
        frame.registers[span.subject] = f.arguments[0].clone();
        if let Some(members) = members {
            frame.registers[span.result] = members;
        }
        child.iterator_return = Some((frame.frame.local()?, span.end, span.result));
        child.flush()?;
    }
    let entry_expression = child.stack.last().ok_or("native entry activation")?.entry_expression;
    let result = crate::symbolic::analyze(child);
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
    if f.learned_environment && f.projection.is_none() && f.environment_inputs.is_empty() {
        return Err("source body has no request environment dependencies".into());
    }
    if f.span.is_some() && !plan.nodes.iter().all(|node| match node {
        Node::Exit(_) | Node::Jump(_) | Node::Branch { .. } | Node::RegionExit(usize::MAX) => true,
        Node::Host { call, .. } => call.owner == "Host::Regexp"
            && matches!(call.name.as_str(), "metadata" | "search"),
        Node::IteratorHash { action, .. } => matches!(action.as_ref(), Action::FreezeString { value, .. }
            if crate::return_region::private_string(
                &caller.expressions.borrow(), value, entry_expression as usize, &[], 0,
            )),
        _ => false,
    }) {
        return Err("native Regexp slice has an escaping effect".into());
    }
    if !f.learned_environment && f.projection.as_ref().is_some_and(|projection| !projection.graph.parameters.is_empty()) {
        let (hash, array) = crate::effect_properties::callback_writes(&plan.nodes);
        if hash || array || crate::string_replace::nodes_may_write(&plan.nodes)
            || plan.nodes.iter().any(crate::string_mutability::node_freezes)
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
    if let Some(RackHelper::HeaderTail { span, .. }) = f.rack_helper {
        summary.preserves_header_content_type = crate::rack_native::header_tail_effects(&plan, &f.arguments[0], span);
    }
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
                    let opaque = crate::native_results::opaque(value);
                    let projected_array = crate::native_results::is_projected_array(value);
                    let exact = if projected_array || crate::native_results::is_projected_object(value) {
                        Some(crate::native_results::Exact::Constant(value.clone()))
                    } else if (!f.environment || f.learned_environment) && f.span.is_none()
                        && f.projection.is_none() && !f.string_producer && !f.value_producer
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
                    let types = if opaque { Types::NIL } else {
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
                    if f.span.is_some() || f.assignment.is_some() {
                        let literal = (types == Types::BYTES).then(|| {
                            let expressions = caller.expressions.borrow();
                            if f.assignment.is_some() {
                                expressions.literal_content(value).map(|(bytes, _)| bytes)
                            } else {
                                expressions.literal_bytes(value)
                            }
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
                        if f.request_receiver {
                            if crate::runtime_hashes::collection_origin(caller, value) {
                                return Err("native Rack request result needs a dense Array".into());
                            }
                            summary.dense_array = true;
                        }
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
                        if exit.state.object(identity).is_ok_and(|object|
                            object.site.contains_key(crate::exceptions::ITERATOR_FIELDS))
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
                Completion::Control(transfer @ Value::Transfer { target, value, .. })
                    if crate::native_transfers::known_throw(transfer) =>
                {
                    if !cause_writes.is_empty() {
                        return Err("native throw changes a caller exception cause".into());
                    }
                    let Value::Symbol(tag) = target.as_ref() else { unreachable!() };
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
        && f.source_arity == 0 && f.receiver_kind.is_none() && f.borrow.is_none()
        && f.rack_continuation.is_none() && f.ambient_independent
        && f.environment_inputs.iter().all(|input| matches!(input, Input::Header(..) | Input::Presence(_)))
        && f.arguments.iter().all(|value| expr::types(value).is_some_and(|types| types.subset(scalar.union(Types::BYTES))));
    summary.keeps_string_arguments_private = header_only
        && Types(summary.types).subset(scalar) && summary.throws().next().is_none()
        && summary.errors.iter().all(|error| error.private_message && error.cause.is_none()
            && error.cause_writes.is_empty() && error.argument.is_none())
        && crate::string_replace::projected_field_write(
            &plan, entry_expression as usize, &f.arguments, &caller.recursive_methods.borrow().functions,
            false, |_| None,
        ).is_none();
    plan.native_functions.clear();
    // Wasm carries the original String header through a native return. A
    // mixed return loses the static encoding fact, while retaining its tag.
    // Path cleanup writes to an environment cell with a fixed encoding.
    if matches!(f.rack_helper, Some(RackHelper::PathCleanup))
        && Types(summary.types).contains(Types::BYTES) && summary.encoding.is_none()
    {
        return Err("native request method returns Strings with differing encodings".into());
    }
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
        Action::CompactArray { array, .. } => array == receiver,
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
    if !m.effects.is_empty() {
        return Err("recursive call has unrepresented effects".into());
    }
    let frame = m.native_frame.clone().ok_or("native frame missing")?;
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
    let memo_receiver = frame.rack_helper.as_ref().filter(|helper| helper.carries_frame_options())
        .map(|_| m.recursive_methods.borrow().functions[frame.function].receiver.clone());
    if (!frame.environment && (!m.state.env.is_empty() || !m.state.env_presence.is_empty()))
        || m.state.world_ivars.iter().any(|(receiver, fields)| {
            memo_receiver.as_ref() != Some(receiver)
                || fields.keys().any(|name| name != crate::rack_native::FRAME_OPTIONS)
        })
    {
        return Err("recursive call changes an unrepresented environment or saved object".into());
    }
    let memo = if let Some(receiver) = memo_receiver {
        let (value, present) = crate::rack_native::frame_options_value(&m, &receiver)
            .ok_or("native FrameOptions memo needs a String or nil and its presence")?;
        if matches!(completion, Completion::Return(_)) {
            Some((value, present))
        } else if value != m.resolve(&frame.arguments[1]) || present != m.resolve(&frame.arguments[2]) {
            return Err("native FrameOptions changes its memo before an abrupt exit".into());
        } else {
            None
        }
    } else {
        None
    };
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
    if let Some(borrow) = &frame.borrow {
        let value = match &completion {
            Completion::Return(value) | Completion::Raise(value) | Completion::Control(value) => value,
        };
        borrow.verify(&m.state, value)?;
    }
    if frame.learned_environment {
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
    if let Some(receiver) = &frame.request_receiver {
        let instance = m.state.object(receiver)?;
        if instance.ivars != request_fields() || m.state.frozen.contains(&receiver.local()?) {
            return Err("native request method changes its projected receiver".into());
        }
    }
    if let Some(headers) = &frame.request_headers {
        let id = headers.receiver.local()?;
        if m.state.heap.get(&id) != Some(&headers.initial)
            || m.state.runtime_hashes.get(&id) != headers.runtime.as_ref()
            || m.state.frozen.contains(&id)
        {
            return Err("native Rack helper changes its projected headers".into());
        }
    }
    if matches!(frame.rack_helper, Some(RackHelper::HeaderTail { span, .. }) if !span.frame_options)
        && m.iterator_hash_reads.get(&frame.arguments[0], &crate::hash_read_facts::Key::AsciiHeaderKeys, false)
            != Some(&Value::Bool(true))
    {
        return Err("native header tail loses the ASCII key contract".into());
    }
    let source_span = m.recursive_methods.borrow().functions[frame.function].span;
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
    if frame.value_producer || (!frame.environment && !frame.string_producer && source_span.is_none()) {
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
    if frame.environment || source_span.is_some() || frame.string_producer {
        let materializations = m.region_materializations.as_ref().ok_or("native saved object tracking")?;
        let saved_strings = crate::return_region::discard_materializations(
            &Default::default(), &mut m.state.clone(), materializations,
        ).ok_or("native projected body changes a saved collection or String")?;
        if let Completion::Return(value) = &mut completion {
            let projected_request = frame.learned_environment && frame.projection.is_some();
            let shared_result = !projected_request && frame.learned_environment && m.environment_projections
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
            let guard = frame.rack_continuation.is_some_and(|(_, pc)| pc == crate::rack_native::AFTER_ACCEPTS);
            if let Some((memo_value, present)) = memo {
                if saved_strings.contains(&memo_value) {
                    return Err("native FrameOptions memo aliases a saved String".into());
                }
                *value = m.expressions.borrow_mut().fresh(
                    Expr::ArrayLiteral { items: vec![memo_value, present] }, Types::ARRAY,
                );
            } else if source_span.is_some_and(|span| span.membership) {
                if expr::types(value) != Some(Types::BOOL) {
                    return Err("Rack HTML membership needs a Boolean result".into());
                }
            } else if guard || matches!(frame.rack_helper, Some(RackHelper::JsonVector { .. })) {
                if expr::types(value) != Some(Types::BOOL) {
                    return Err("native Rack accepts? needs a Boolean result".into());
                }
            } else if frame.rack_continuation.is_some() && *value != Value::Nil {
                let (shape, packed) = crate::rack_native::pack(&m, value, &saved_strings)?;
                let mut registry = m.recursive_methods.borrow_mut();
                let function = &mut registry.functions[frame.function];
                if function.rack_shape.as_ref().is_some_and(|prior| prior != &shape) {
                    return Err("native Rack reactions need a common response shape".into());
                }
                function.rack_shape = Some(shape);
                *value = packed;
            } else if (frame.string_producer || source_span.is_some())
                && !crate::return_region::private_string(&m.expressions.borrow(), value, 0, &frame.arguments, 0)
            {
                return Err("native String producer result must have private identity".into());
            } else if !(crate::native_results::is_projected_array(value) || crate::native_results::is_projected_object(value)
                || expr::types(value).is_some_and(|types| types.subset(
                if frame.request_receiver.is_some() { Types::OPTIONAL_BYTES.union(Types::ARRAY).union(Types::INT) }
                else if projected_request { Types(511) }
                else if shared_result { Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT).union(crate::heap_regions::COLLECTIONS) }
                else if frame.learned_environment { Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT) }
                else if matches!(frame.rack_helper, Some(RackHelper::Warning)) { Types::NIL.union(Types::BOOL) }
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
        m.rack_resources = true;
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
        let projection = Projection { class: "App".into(), graph, observed: false, object_inputs: false, field: None };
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
    fn joined_string_arguments_use_the_runtime_encoding_tag() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "ireps": [], "objects": []
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let value = machine.expressions.borrow_mut().fresh(Expr::HandlerValue {
            event: 0, field: 0, joined_string: true, shared_heap_read: false,
            encoding: None, modes: None, element: None,
        }, Types::BYTES);
        assert!(matches!(argument(&mut machine, &value, None), Err(Failure::NeedSharedStringRetags)));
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
        thrown.throws.observe("done".into(), crate::native_transfers::Payload {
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
