use crate::opcode::Opcode::*;
use crate::{
    builtins::{self, Failure},
    flow::{Flow, Record},
    state::State,
    value::Value,
    world::World,
};
use indexmap::{IndexMap, IndexSet};
use serde::Deserialize;
use std::{cell::RefCell, collections::HashMap, rc::Rc};

pub(crate) mod capture;
pub mod edit_inputs;
pub mod edits;

type FlowCache = Rc<RefCell<HashMap<u64, (Rc<Record>, Rc<Flow>)>>>;
type CachedLiveness = (Rc<Record>, Option<Rc<crate::frame_liveness::Liveness>>);
type LivenessCache = Rc<RefCell<HashMap<u64, CachedLiveness>>>;

#[derive(Clone, Debug, Default)]
pub struct Counts {
    pub instructions: u64,
    pub calls: u64,
    pub heap_writes: u64,
    pub branches: u64,
}
#[derive(Clone, Debug)]
pub enum Completion {
    Return(Value),
    Raise(Value),
    Control(Value),
}
#[derive(Clone, Debug)]
pub enum Step {
    Continue,
    RackHeaders(Value, usize),
    RackEncode(Box<crate::application::Response>, usize),
    Call(Call),
    Construct(Call),
    MethodResult(Call, Value),
    DefinitionScope(Call, String, Option<Value>),
    Catch(Call, Value),
    DefinedMethod(Call, Rc<str>),
    RespondTo(Call),
    Negate(Call),
    ArrayInitialize(Box<crate::array_core::Initialization>, usize),
    HashEach(HashIteration, usize),
    EnumeratorYield { target: Value, values: Vec<Value>, destination: usize },
    StringSubstitution(Box<crate::string_substitution::Iteration>, usize),
    Interpolate(Call, Value),
    RegexpIndex(Call),
    Host(crate::host::Invocation),
    ArrayEach(Box<crate::host_each::EachStep>),
    IteratorHash(crate::runtime_hashes::Action),
    IteratorHashRaise(crate::runtime_hashes::Action, Value),
    CheckedHash {
        action: crate::runtime_hashes::Action,
        test: Value,
        result: Value,
        failure: Completion,
        destination: usize,
    },
    Refine {
        value: Value,
        nil_test: bool,
    },
    Checked {
        test: Value,
        result: Value,
        failure: Completion,
        destination: usize,
        success_alias: Option<Value>,
    },
    Complete(Completion),
}
pub(crate) enum SourceRun {
    Complete(Completion),
    Yield(Vec<Value>, usize),
}
/// A yielding wrapper can occur at multiple levels of a finite nest.
/// Distinguish the source callback it received, keeping the recursion
/// key finite even when each call creates fresh frames and closures.
pub(crate) fn iterator_body(block: &Value, fallback: u64) -> (u64, Option<u64>) {
    let Value::Block { rid, incoming, .. } = block else { return (fallback, None) };
    let target = match incoming.as_ref() { Value::Block { rid, .. } => Some(*rid), _ => None };
    (*rid, target)
}

#[derive(Clone, Debug)]
pub struct Call {
    pub rid: u64,
    pub receiver: Value,
    pub args: Vec<Value>,
    pub closure: Value,
    pub block: Value,
    pub entry: Option<String>,
    pub keywords: Vec<(Value, Value)>,
    pub destination: usize,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HashIteration {
    receiver: Value,
    block: Value,
    source: Rc<crate::state::Instance>,
    index: usize,
    item: HashItem,
}
#[derive(Clone, Debug, PartialEq, Eq)]
enum HashItem { Pair, Key, Value }

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum ReturnTo {
    Caller,
    RackResponse,
    Constructor(Value),
    DefinitionScope { owner: String, result: Option<Value> },
    Catch(Value),
    DefinedMethod(Rc<str>),
    RespondTo,
    Negate,
    ArrayInitialize(Box<crate::array_core::Initialization>),
    HashEach(HashIteration),
    StringSubstitution(Box<crate::string_substitution::Iteration>),
    Interpolate(Value),
    RegexpIndex,
    RegexpSubstitution(Box<crate::regexp::BlockSubstitution>),
}
#[derive(Clone, Debug)]
pub struct Activation {
    pub record: Rc<Record>,
    pub flow: Rc<Flow>,
    pub frame: Value,
    pub receiver: Value,
    pub args: Vec<Value>,
    pub closure: Value,
    pub block: Value,
    pub entry: Option<String>,
    pub keywords: Vec<(Value, Value)>,
    pub registers: Vec<Value>,
    pub pc: usize,
    pub(crate) fresh_split: Option<(crate::ids::ExprId, usize)>,
    pub handled: IndexSet<usize>,
    pub visits: VisitCounts,
    pub destination: Option<usize>,
    pub(crate) return_to: ReturnTo,
    pub(crate) exception_contexts: Vec<crate::control_context::Context>,
    pub(crate) inherited_exception: Option<Value>,
    pub(crate) entry_expression: u32,
    pub(crate) handler_entry: Option<Rc<State>>,
    pub(crate) identity: Rc<()>,
}

// The largest static iteration limit is 4096. Keep the observation
// beside the counter so a fork still copies one word per instruction.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct Visit {
    count: u16,
    runtime_test: bool,
}

/// Per-instruction iteration counts. Forked paths share the current
/// counters until one path executes another instruction or joins a path.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct VisitCounts(Option<Rc<Vec<Visit>>>);

impl VisitCounts {
    pub(crate) fn count(&self, pc: usize) -> u32 {
        self.0.as_ref().and_then(|counts| counts.get(pc)).map_or(0, |v| v.count.into())
    }

    pub(crate) fn runtime_test(&self, pc: usize) -> bool {
        self.0.as_ref().and_then(|counts| counts.get(pc)).is_some_and(|v| v.runtime_test)
    }

    pub(crate) fn observe_test(&mut self, pc: usize) {
        if let Some(counts) = &mut self.0 {
            if counts.get(pc).is_some_and(|v| !v.runtime_test) {
                Rc::make_mut(counts)[pc].runtime_test = true;
            }
        }
    }

    pub(crate) fn increment(&mut self, pc: usize) -> u32 {
        let counts = Rc::make_mut(self.0.get_or_insert_with(Rc::default));
        if pc >= counts.len() {
            counts.resize(pc + 1, Visit::default());
        }
        counts[pc].count = counts[pc].count.saturating_add(1);
        counts[pc].count.into()
    }

    pub(crate) fn merge_max(&mut self, other: &Self) {
        let Some(incoming) = &other.0 else { return };
        let Some(current) = &mut self.0 else {
            self.0 = Some(incoming.clone());
            return;
        };
        if Rc::ptr_eq(current, incoming)
            || incoming.iter().enumerate().all(|(pc, count)| current.get(pc).is_some_and(|value|
                value.count >= count.count && (!count.runtime_test || value.runtime_test)))
        {
            return;
        }
        let counts = Rc::make_mut(current);
        if incoming.len() > counts.len() {
            counts.resize(incoming.len(), Visit::default());
        }
        for (count, &visited) in counts.iter_mut().zip(incoming.iter()) {
            count.count = count.count.max(visited.count);
            count.runtime_test |= visited.runtime_test;
        }
    }

    pub(crate) fn visited(&self) -> impl Iterator<Item = usize> + '_ {
        self.0.iter().flat_map(|counts| counts.iter().enumerate())
            .filter_map(|(pc, &count)| (count.count != 0).then_some(pc))
    }

    pub(crate) fn clear(&mut self) {
        self.0 = None;
    }

    #[cfg(test)]
    pub(crate) fn is_empty(&self) -> bool {
        self.0.is_none()
    }
}

#[cfg(test)]
mod visit_count_tests {
    use super::VisitCounts;

    #[test]
    fn fork_and_join_keep_path_local_iteration_counts() {
        let mut left = VisitCounts::default();
        assert_eq!(left.increment(2), 1);
        let original = left.clone();
        let mut right = left.clone();

        assert_eq!(left.increment(2), 2);
        assert_eq!(right.increment(40), 1);
        assert_eq!(right.count(2), 1);
        assert_eq!(left.count(40), 0);

        right.observe_test(2);
        assert!(!left.runtime_test(2));
        left.merge_max(&right);
        assert!(left.runtime_test(2));
        assert_eq!(left.count(2), 2);
        assert_eq!(left.count(40), 1);
        assert_eq!(left.visited().collect::<Vec<_>>(), [2, 40]);
        assert_eq!(right.count(2), 1);
        assert_eq!(original.visited().collect::<Vec<_>>(), [2]);

        left.clear();
        assert_eq!(left.count(2), 0);
        assert!(left.is_empty());
        assert!(!left.runtime_test(2));
    }
}

impl Activation {
    fn packed_send(send: &crate::flow::Instruction) -> bool {
        matches!(send.op, Send | SendSelf) && send.args.get(2) == Some(&15)
            && send.core_fixed.is_none() && send.core_operation.is_none()
    }

    // Only a standalone splat immediately consumed by a send can pass
    // the collection through unchanged. Prefixes and suffixes need its items.
    pub(crate) fn packs_shared_array(&self, pc: usize, destination: usize) -> bool {
        destination >= self.record.nlocals
            && self.registers.get(destination) == Some(&Value::Nil)
            && self.flow.protection.get(pc) == self.flow.protection.get(pc + 1)
            && self.record.instructions.get(pc + 1).is_some_and(|send| {
                Self::packed_send(send) && send.args.first().is_some_and(|slot| *slot + 1 == destination as i64)
            })
    }

    pub(crate) fn closure_literal(&self, child: usize, strict: bool) -> Result<Value, Failure> {
        let rid = *self.record.children.get(child).ok_or("closure body outside record")?;
        Ok(Value::Block {
            rid,
            receiver: Box::new(self.receiver.clone()),
            frame: self.frame.local()?,
            incoming: Box::new(self.block.clone()),
            strict,
            copy: None,
        })
    }
}

/// Only the symbolic work queue can consume ordered actions and Host calls.
/// A summary must observe the source instructions that establish its dependencies.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Execution {
    Direct,
    Summary,
    Graph,
}

#[derive(Clone, Debug)]
pub struct Machine {
    pub(crate) edit_entry: Option<Rc<edits::Entry>>,
    pub(crate) recursive_methods: Rc<RefCell<crate::recursive_methods::Registry>>,
    pub(crate) native_dependencies: Option<Rc<RefCell<crate::recursive_methods::BodyReads>>>,
    pub(crate) restart_reuse: Option<Rc<RefCell<crate::recursive_methods::RestartCache>>>,
    pub(crate) restart_reads: Option<Rc<RefCell<std::collections::BTreeMap<u64, bool>>>>,
    pub(crate) restart_admission_reads: Option<Rc<RefCell<std::collections::BTreeSet<u64>>>>,
    pub(crate) method_resume: Option<crate::method_resume::Discovery>,
    pub(crate) restart_array_domain_read: Option<Rc<std::cell::Cell<bool>>>,
    pub(crate) heap_strings: Rc<RefCell<crate::heap_strings::Facts>>,
    pub(crate) native_frame: Option<crate::recursive_methods::Frame>,
    pub(crate) value_producers: bool,
    // Only a direct expression identity from this discovery path is useful.
    pub(crate) last_collection_producer: Option<(crate::ids::ExprId, crate::native_admission::ProducerSite)>,
    pub(crate) environment_projections: bool,
    pub(crate) native_admission: Rc<RefCell<crate::native_admission::Pass>>,
    pub(crate) projection_capture: Option<Rc<RefCell<crate::projection_reads::Capture>>>,
    pub(crate) discovered_native_methods: Rc<std::collections::BTreeSet<u64>>,
    pub(crate) shared_saved_collections: Rc<std::collections::BTreeMap<u64, Value>>,
    // True if unwinding an outlined iterator can resume in a suspended caller.
    pub(crate) suspended_unwind: bool,
    pub(crate) suspended_methods: Vec<(u64, String)>,
    // A nested callback can recursively enter a method whose source loop
    // still owns a collector. Keep the allocation boundary, not its stack.
    pub(crate) suspended_loop: Option<u64>,
    pub(crate) source_loop: Option<crate::source_while::Stop>,
    pub(crate) iterator_return: Option<(u64, usize, usize)>,
    pub(crate) iterator_hash_source: Option<(Value, crate::ids::ExprId)>,
    pub world: World,
    pub(crate) generated_code: Rc<RefCell<crate::generated_code::Cache>>,
    pub contracts: Option<crate::admission::Contracts>,
    pub records: im_rc::HashMap<u64, Rc<Record>>,
    pub(crate) iteration_records: im_rc::HashMap<String, u64>,
    pub(crate) enumerator_resumes: crate::iteration::Resumes,
    pub(crate) active_enumerators: Vec<Value>,
    pub(crate) symbol_to_proc_record: Option<u64>,
    flows: FlowCache,
    pub(crate) argument_prefixes: crate::call_prefix::guards::Cache,
    liveness: LivenessCache,
    pub(crate) source_transfers: crate::block_reuse::SharedCache,
    pub source_transfers_enabled: bool,
    pub stack: Vec<Activation>,
    pub(crate) handler_arrival: Option<usize>,
    pub state: State,
    pub counts: Counts,
    pub node_budget: u64,
    pub(crate) block_versions: crate::effect_join::BlockVersions,
    pub(crate) request_work: Option<Rc<RefCell<crate::convergence::Work>>>,
    pub(crate) profile_run: crate::analysis_profile::Run,
    pub branch_budget: usize,
    pub outer_homes: Vec<Value>,
    pub types: HashMap<Value, std::collections::BTreeSet<String>>,
    pub effects: Vec<crate::plan::Effect>,
    pub expressions: crate::expr::SharedExpressions,
    pub fresh_strings: bool,
    execution: Execution,
    pub rack_binary: bool,
    pub(crate) entry_result: Option<crate::application::EntryResult>,
    pub nested_analysis_visits: u64,
    pub inlined_getters: u64,
    pub(crate) ivar_readers: im_rc::HashMap<u64, crate::ivar_getter::Reader>,
    pub(crate) pure_summaries: Rc<std::cell::RefCell<crate::pure_summaries::Summaries>>,
    pub array_callback_depth: u8,
    pub(crate) pure_array_callback: bool,
    pub(crate) capture_iterator_backtrace: bool,
    pub(crate) trace_log: Option<crate::analysis_log::TraceLog>,
    pub(crate) iterator_append_target: Option<u64>,
    pub(crate) iterator_local_start: Option<u64>,
    pub(crate) iterator_expression_start: Option<usize>,
    pub(crate) hash_callback: bool,
    pub(crate) array_hash_collector: bool,
    pub(crate) iterator_blocks: Vec<(u64, Option<u64>)>,
    pub(crate) iterator_hash_reads: crate::hash_read_facts::Facts,
    pub(crate) array_facts: crate::array_facts::Facts,
    pub(crate) nested_shared_arrays: bool,
    pub(crate) region_materializations: Option<crate::return_region::Materializations>,
}
impl Activation {
    pub(crate) fn continuation_values(&self, visit: &mut impl FnMut(&Value) -> bool) -> bool {
        match &self.return_to {
            ReturnTo::Constructor(value) | ReturnTo::Catch(value) | ReturnTo::Interpolate(value) => visit(value),
            ReturnTo::DefinitionScope { result: Some(value), .. } => visit(value),
            ReturnTo::StringSubstitution(iteration) => iteration.visit(visit),
            ReturnTo::RegexpSubstitution(sub) => sub.visit(visit),
            ReturnTo::ArrayInitialize(iteration) => visit(&iteration.array) && visit(&iteration.block),
            ReturnTo::HashEach(iteration) => visit(&iteration.receiver) && visit(&iteration.block)
                && iteration.source.pairs.iter().all(|(key, value)| visit(key) && visit(value))
                && visit(&iteration.source.default),
            _ => true,
        }
    }

    fn same_handler_continuation(&self, other: &Self) -> bool {
        Rc::ptr_eq(&self.record, &other.record)
            && self.pc == other.pc
            && self.frame == other.frame
            && self.receiver == other.receiver
            && self.args == other.args
            && self.closure == other.closure
            && self.block == other.block
            && self.entry == other.entry
            && self.keywords == other.keywords
            && self.fresh_split == other.fresh_split
            && self.handled == other.handled
            && self.destination == other.destination
            && self.return_to == other.return_to
            && self.exception_contexts == other.exception_contexts
            && self.inherited_exception == other.inherited_exception
    }
}

impl Machine {
    pub(crate) fn forget_array_reads(&mut self) {
        self.array_facts = Default::default();
    }

    pub(crate) fn same_handler_continuation(&self, other: &Self) -> bool {
        self.state.next_id == other.state.next_id && self.same_value_continuation(other)
    }

    pub(crate) fn same_forward_continuation(&self, other: &Self) -> bool {
        self.same_value_continuation(other)
            && self.stack.last().map(|frame| &frame.registers)
                == other.stack.last().map(|frame| &frame.registers)
    }

    pub(crate) fn same_value_continuation(&self, other: &Self) -> bool {
        self.same_control(other)
            && self.iterator_hash_reads == other.iterator_hash_reads
            && self.array_facts == other.array_facts
    }

    // A rescue entry may have seen different reads before unwinding.
    // Keep observations proved on every edge. The heap and control state
    // are checked independently, including the active exception contexts.
    pub(crate) fn join_handler_facts(&mut self, other: &Self) -> bool {
        if self.state.next_id != other.state.next_id || !self.same_control(other) {
            return false;
        }
        if self.iterator_hash_reads != other.iterator_hash_reads {
            self.iterator_hash_reads.intersect(&other.iterator_hash_reads);
        }
        if self.array_facts != other.array_facts {
            self.array_facts.intersect(&other.array_facts);
        }
        true
    }

    pub(crate) fn same_control(&self, other: &Self) -> bool {
        self.region_materializations == other.region_materializations
            && Rc::ptr_eq(&self.world.snapshot, &other.world.snapshot)
            && Rc::ptr_eq(&self.world.classes, &other.world.classes)
            && Rc::ptr_eq(&self.world.names, &other.world.names)
            && self.world.request_dispatch_changed == other.world.request_dispatch_changed
            && self.world.request_constants_changed == other.world.request_constants_changed
            && self.world.request_lexical == other.world.request_lexical
            && self.world.facts == other.world.facts
            && self.records.ptr_eq(&other.records)
            && Rc::ptr_eq(&self.expressions, &other.expressions)
            && Rc::ptr_eq(&self.recursive_methods, &other.recursive_methods)
            && self.native_frame == other.native_frame
            && match (&self.projection_capture, &other.projection_capture) {
                (None, None) => true,
                (Some(left), Some(right)) => Rc::ptr_eq(left, right),
                _ => false,
            }
            && self.effects == other.effects
            && self.types == other.types
            && self.outer_homes == other.outer_homes
            && self.entry_result == other.entry_result
            && self.fresh_strings == other.fresh_strings
            && self.execution == other.execution
            && self.rack_binary == other.rack_binary
            && self.source_transfers_enabled == other.source_transfers_enabled
            && self.pure_array_callback == other.pure_array_callback
            && self.capture_iterator_backtrace == other.capture_iterator_backtrace
            && self.iterator_append_target == other.iterator_append_target
            && self.iterator_local_start == other.iterator_local_start
            && self.iterator_expression_start == other.iterator_expression_start
            && self.hash_callback == other.hash_callback
            && self.array_hash_collector == other.array_hash_collector
            && self.suspended_unwind == other.suspended_unwind
            && self.suspended_methods == other.suspended_methods
            && self.suspended_loop == other.suspended_loop
            && self.source_loop == other.source_loop
            && self.iterator_return == other.iterator_return
            && self.iterator_hash_source == other.iterator_hash_source
            && self.iterator_blocks == other.iterator_blocks
            && self.nested_shared_arrays == other.nested_shared_arrays
            && self.stack.len() == other.stack.len()
            && self.stack.iter().zip(&other.stack).enumerate().all(|(index, (left, right))| {
                left.same_handler_continuation(right)
                    && (index + 1 == self.stack.len() || left.registers == right.registers)
            })
    }

    /// Transfer functions using the fallback Array representation must record
    /// this read when their result may be reused after an admission restart.
    pub(crate) fn nested_array_domain(&self) -> bool {
        if let Some(read) = &self.restart_array_domain_read {
            read.set(true);
        }
        self.nested_shared_arrays || self.method_resume.as_ref().is_some_and(|resume| resume.active())
    }

    fn decode_record(id: u64, raw: &serde_json::Value) -> Result<(Rc<Record>, Option<crate::ivar_getter::Reader>), String> {
        let record = Record::deserialize(raw).map_err(|e| format!("record {id}: {e}"))?;
        crate::core_calls::validate(&record)?;
        let reader = crate::ivar_getter::candidate(&record, raw);
        Ok((Rc::new(record), reader))
    }

    pub fn new(mut world: World) -> Result<Self, String> {
        let mut records = im_rc::HashMap::new();
        let mut ivar_readers = im_rc::HashMap::new();
        for (id, r) in &world.records {
            let (record, reader) = Self::decode_record(*id, r)?;
            if let Some(reader) = reader { ivar_readers.insert(*id, reader); }
            records.insert(*id, record);
        }
        world.runtime_classes = crate::runtime_classes::RuntimeClasses::discover(&world, &records);
        Ok(Self::with_records(world, records, ivar_readers))
    }

    /// Start a pass at the prepared world and share bytecode-derived metadata.
    pub(crate) fn fresh_analysis_pass(&self) -> Self {
        let mut pass = Self::with_records(self.world.clone(), self.records.clone(), self.ivar_readers.clone());
        pass.generated_code = self.generated_code.clone();
        pass.flows = self.flows.clone();
        pass.liveness = self.liveness.clone();
        pass.source_transfers = self.source_transfers.clone();
        pass.pure_summaries = Rc::new(RefCell::new(self.pure_summaries.borrow().next_pass()));
        pass
    }

    fn with_records(
        world: World,
        records: im_rc::HashMap<u64, Rc<Record>>,
        ivar_readers: im_rc::HashMap<u64, crate::ivar_getter::Reader>,
    ) -> Self {
        Self {
            generated_code: Default::default(),
            recursive_methods: Default::default(),
            native_dependencies: None,
            restart_reuse: None,
            restart_reads: None,
            restart_admission_reads: None,
            restart_array_domain_read: None,
            method_resume: None,
            edit_entry: None,
            heap_strings: Default::default(),
            native_frame: None,
            value_producers: true,
            last_collection_producer: None,
            environment_projections: true,
            native_admission: Default::default(),
            projection_capture: None,
            discovered_native_methods: Default::default(),
            shared_saved_collections: Default::default(),
            suspended_unwind: false,
            suspended_methods: vec![],
            suspended_loop: None,
            source_loop: None,
            iterator_return: None,
            iterator_hash_source: None,
            world,
            contracts: None,
            iteration_records: im_rc::HashMap::new(),
            enumerator_resumes: Default::default(),
            active_enumerators: Vec::new(),
            symbol_to_proc_record: None,
            records,
            flows: Default::default(),
            argument_prefixes: Default::default(),
            liveness: Default::default(),
            source_transfers: Default::default(),
            source_transfers_enabled: true,
            stack: vec![],
            handler_arrival: None,
            state: State::default(),
            counts: Counts::default(),
            node_budget: crate::convergence::DEFAULT_WINDOW,
            block_versions: Default::default(),
            request_work: None,
            profile_run: Default::default(),
            branch_budget: 65_536,
            outer_homes: vec![],
            types: HashMap::new(),
            effects: vec![],
            expressions: Default::default(),
            fresh_strings: false,
            execution: Execution::Direct,
            rack_binary: false,
            entry_result: None,
            nested_analysis_visits: 0,
            inlined_getters: 0,
            ivar_readers,
            pure_summaries: Default::default(),
            array_callback_depth: 0,
            pure_array_callback: false,
            capture_iterator_backtrace: false,
            trace_log: None,
            iterator_append_target: None,
            iterator_local_start: None,
            iterator_expression_start: None,
            hash_callback: false,
            array_hash_collector: false,
            iterator_blocks: vec![],
            iterator_hash_reads: Default::default(),
            array_facts: Default::default(),
            nested_shared_arrays: false,
            region_materializations: None,
        }
    }

    pub(crate) fn begin_graph(&mut self) {
        if self.execution == Execution::Direct {
            self.execution = Execution::Graph;
            self.track_string_identity();
        }
    }

    fn track_string_identity(&mut self) {
        self.fresh_strings = true;
        self.state.frozen_bytes.extend(["", "true", "false"].map(Value::text));
    }

    pub(crate) fn building_graph(&self) -> bool {
        self.execution == Execution::Graph
    }

    /// Root plan, including its inlined callees. Outlined functions and loops own subplans.
    pub(crate) fn at_entry(&self) -> bool {
        self.array_callback_depth == 0 && self.native_frame.is_none()
    }

    pub(crate) fn may_resume_on_raise(&self) -> bool {
        self.suspended_unwind || self.stack.iter().any(|f|
            !f.record.catch_handlers.is_empty() || !f.exception_contexts.is_empty()
                || !matches!(f.return_to, ReturnTo::Caller | ReturnTo::Catch(_)))
    }

    pub(crate) fn summary_probe(&self, node_budget: u64) -> Self {
        let mut world = self.world.clone();
        world.collect_probe_facts();
        let mut probe = Self::with_records(world, self.records.clone(), Default::default());
        probe.generated_code = self.generated_code.clone();
        probe.execution = Execution::Summary;
        probe.projection_capture = Some(Rc::new(RefCell::new(crate::projection_reads::Capture::summary())));
        probe.track_string_identity();
        probe.region_materializations = Some(Default::default());
        probe.profile_run = self.profile_run.clone();
        probe.contracts = self.contracts.clone();
        probe.flows = self.flows.clone();
        probe.liveness = self.liveness.clone();
        probe.node_budget = node_budget;
        probe.block_versions = self.block_versions;
        probe
    }

    /// Use for source analysis that replaces selected core methods with intrinsics.
    pub fn with_baseline(world: World, baseline: World) -> Result<Self, String> {
        let mut machine = Self::new(world)?;
        machine.contracts = Some(crate::admission::Contracts::new(baseline));
        Ok(machine)
    }

    pub fn insert(&mut self, record: Record) {
        let id = record.id;
        self.world
            .records
            .insert(id, Rc::new(serde_json::to_value(&record).unwrap()));
        self.records.insert(id, Rc::new(record));
        self.ivar_readers.remove(&id);
        self.flows.borrow_mut().remove(&id);
        self.liveness = Default::default();
        *self.pure_summaries.borrow_mut() = Default::default();
        *self.recursive_methods.borrow_mut() = Default::default();
        self.restart_reuse = None;
    }
    pub(crate) fn profile_shortcut(&self, rid: u64, kind: &'static str) {
        edits::shortcut(self, rid);
        crate::load_hints::call(self, rid);
        if let Some(methods) = &self.profile_run.methods {
            if let Some(record) = self.records.get(&rid) { methods.borrow_mut().shortcut(record, kind); }
        }
    }

    pub fn enter(&mut self, c: Call) -> Result<(), Failure> {
        self.enter_with(c, ReturnTo::Caller)
    }
    pub(crate) fn flow_for(&self, r: &Rc<Record>) -> Rc<Flow> {
        let mut flows = self.flows.borrow_mut();
        let entry = flows.entry(r.id).or_insert_with(|| (r.clone(), Rc::new(Flow::decode(r))));
        if !Rc::ptr_eq(&entry.0, r) {
            *entry = (r.clone(), Rc::new(Flow::decode(r)));
        }
        entry.1.clone()
    }

    pub(crate) fn guarded_store(&mut self, call: &Call) -> Option<crate::guarded_store::Selection> {
        let r = self.records.get(&call.rid)?.clone();
        if !crate::guarded_store::candidate(&r) { return None; }
        let flow = self.flow_for(&r);
        crate::guarded_store::select(self, call, &r, &flow)
    }

    pub(crate) fn enter_with(&mut self, c: Call, return_to: ReturnTo) -> Result<(), Failure> {
        let arm = self.guarded_store(&c);
        self.enter_selected(c, return_to, arm, None)
    }

    pub(crate) fn enter_for(&mut self, c: Call, reason: &'static str) -> Result<(), Failure> {
        let arm = self.guarded_store(&c);
        self.enter_selected(c, ReturnTo::Caller, arm, Some(reason))
    }

    pub(crate) fn enter_selected(&mut self, c: Call, return_to: ReturnTo,
        arm: Option<crate::guarded_store::Selection>, reason: Option<&'static str>) -> Result<(), Failure> {
        self.enter_at(c, return_to, arm, reason, None)
    }

    pub(crate) fn enter_residual(&mut self, c: Call, pc: usize, registers: Vec<Value>) -> Result<(), Failure> {
        self.enter_at(c, ReturnTo::Caller, None, Some("residual continuation"), Some((pc, registers)))
    }

    fn enter_at(&mut self, c: Call, return_to: ReturnTo, arm: Option<crate::guarded_store::Selection>,
        reason: Option<&'static str>, residual: Option<(usize, Vec<Value>)>) -> Result<(), Failure> {
        self.edit_entry = edits::enter(self, &c, &return_to, residual.is_some());
        crate::load_hints::call(self, c.rid);
        let r = self.records.get(&c.rid).ok_or("missing method body")?.clone();
        let flow = self.flow_for(&r);
        if !flow.valid {
            return Err("invalid control flow".into());
        }
        self.prune_call_frame()?;
        let mut registers;
        let mut pc = 0;
        let mut deferred_prefix = None;
        if let Some((next, values)) = residual {
            // The partial evaluator already executed ENTER and the entire prefix.
            pc = next;
            registers = values;
        } else {
            registers = vec![Value::Nil; r.nregs];
            registers[0] = c.receiver.clone();
            if r.instructions.first().is_some_and(|x| x.op != Enter) {
                for (i, v) in c.args.iter().enumerate() {
                    if i + 1 >= registers.len() {
                        return Err("argument register overflow".into());
                    }
                    registers[i + 1] = v.clone();
                }
            }
            if let Some(arm) = arm {
                pc = arm.bind(&mut registers, &c.args[0]);
            } else if let Some(next) = crate::hash_delegate_prefix::apply(self, &c, &r, &flow, &mut registers) {
                pc = next;
            } else if let Some(next) = crate::call_prefix::guarded_entry(self, &c, &r, &flow, &mut registers) {
                pc = next;
            } else if let Some(prefix) = crate::call_prefix::applicable(self, &c, &r, &flow) {
                pc = prefix.next;
                if prefix.rest_from.is_some() || matches!(c.closure, Value::Block { .. }) {
                    deferred_prefix = Some(prefix);
                } else if let Some(next) = crate::call_prefix::guards::apply(self, &c, &r, &prefix, &mut registers) {
                    pc = next;
                } else {
                    prefix.initialize(&mut registers, &c, &Value::Nil, &r);
                }
            }
        }
        let parent = if let Value::Block { frame, .. } = &c.closure {
            Value::Local(*frame)
        } else {
            Value::Nil
        };
        let mut fields = IndexMap::from([
            ("parent".into(), parent.clone()),
            ("backref".into(), Value::Nil),
        ]);
        if !r.children.is_empty() {
            if let Some(entry) = &c.entry {
                fields.insert("method_entry".into(), Value::Symbol(entry.as_str().into()));
                fields.insert("method_block_given".into(), Value::Bool(c.block != Value::Nil));
            }
        }
        if let ReturnTo::DefinitionScope { owner, .. } = &return_to {
            fields.insert("definition_owner".into(), Value::Class(owner.as_str().into()));
        }
        let (frame, mut state) = self
            .state
            .allocate("Frame", "Frame", fields, registers.clone());
        // ENTER allocates one fresh rest Array after the frame, even if the
        // straight-line prefix overwrites or copies the rest register.
        if let Some(prefix) = deferred_prefix {
            let rest = if let Some(start) = prefix.rest_from {
                let (array, next) = state.allocate("Array", "Array", IndexMap::new(), c.args[start..].to_vec());
                state = next;
                array
            } else {
                Value::Nil
            };
            prefix.initialize(&mut registers, &c, &rest, &r);
        }
        let home = if matches!(&c.closure, Value::Block { strict: false, .. }) {
            state
                .object(&parent)?
                .ivars
                .get("return_home")
                .cloned()
                .unwrap_or(Value::Nil)
        } else {
            frame.clone()
        };
        let backref = if parent != Value::Nil {
            state
                .object(&parent)?
                .ivars
                .get("backref_owner")
                .cloned()
                .unwrap_or(Value::Nil)
        } else {
            frame.clone()
        };
        state = state.update_ivars(&frame, [("return_home", home), ("backref_owner", backref)])?;
        self.state = state;
        let entry_expression = self.expressions.borrow().nodes.len() as u32;
        let handler_entry = (!r.catch_handlers.is_empty()).then(|| Rc::new(self.state.clone()));
        let activation = Activation {
            record: r,
            flow,
            frame,
            receiver: c.receiver,
            args: c.args,
            closure: c.closure,
            block: c.block,
            entry: c.entry,
            keywords: c.keywords,
            registers,
            pc,
            fresh_split: None,
            return_to,
            exception_contexts: Vec::new(),
            inherited_exception: None,
            entry_expression,
            handler_entry,
            identity: Rc::new(()),
            handled: IndexSet::new(),
            visits: VisitCounts::default(),
            destination: if self.stack.is_empty() {
                None
            } else {
                Some(c.destination)
            },
        };
        if let Some(methods) = &self.profile_run.methods {
            methods.borrow_mut().enter(&activation, self.stack.last(), reason);
        }
        crate::observed_shapes::enter(&activation);
        self.stack.push(activation);
        Ok(())
    }
    pub(crate) fn prune_call_frame(&mut self) -> Result<(), Failure> {
        let Some(caller) = self.stack.last() else {
            return Ok(());
        };
        let live = self.register_liveness(caller);
        if let Some(mask) = live.as_ref().and_then(|live| live.after.get(caller.pc)) {
            let mut registers = self.state.object(&caller.frame)?.data.clone();
            if crate::frame_liveness::clear_dead(&mut registers, mask) {
                self.state.spill_registers(&caller.frame, &registers)?;
            }
            self.stack.last_mut().unwrap().registers = registers;
        }
        Ok(())
    }

    pub(crate) fn register_liveness(
        &self,
        activation: &Activation,
    ) -> Option<Rc<crate::frame_liveness::Liveness>> {
        let mut cache = self.liveness.borrow_mut();
        let record = &activation.record;
        if let Some((cached, live)) = cache.get(&record.id) {
            if Rc::ptr_eq(record, cached) {
                return live.clone();
            }
        }
        let live =
            crate::frame_liveness::analyze(&self.records, record, &activation.flow).map(Rc::new);
        cache.insert(record.id, (record.clone(), live.clone()));
        live
    }

    pub(crate) fn flush(&mut self) -> Result<(), Failure> {
        let a = self.stack.last().ok_or("empty activation stack")?;
        self.state.spill_registers(&a.frame, &a.registers)?;
        Ok(())
    }
    pub(crate) fn outer_block(state: &State, frame: u64, spec: i64) -> Result<Value, Failure> {
        let slot =
            1 + ((spec >> 11) & 63) + ((spec >> 10) & 1) + ((spec >> 5) & 31) + ((spec >> 4) & 1);
        let depth = ((spec & 15) as usize).checked_sub(1).ok_or("outer yield depth missing")?;
        crate::capture::read(state, frame, depth, slot as usize).map_err(Into::into)
    }
    pub(crate) fn yield_block(state: &State, frame: &Activation, spec: i64) -> Result<Value, Failure> {
        if spec & 15 == 0 {
            return Ok(frame.block.clone());
        }
        let Value::Block { frame, .. } = &frame.closure else {
            return Err("outer yield context missing".into());
        };
        Self::outer_block(state, *frame, spec)
    }
    pub(crate) fn reload(&mut self) -> Result<(), Failure> {
        let a = self.stack.last_mut().ok_or("empty activation stack")?;
        a.registers = self.state.object(&a.frame)?.data.clone();
        Ok(())
    }
    pub fn call(
        &mut self,
        mut receiver: Value,
        name: &str,
        mut args: Vec<Value>,
        block: Value,
        implicit: bool,
        keywords: Vec<(Value, Value)>,
        destination: usize,
    ) -> Result<Step, Failure> {
        use crate::class_union::{self, Selection};
        use crate::exception_union::{self, Alternatives};
        self.counts.calls += 1;
        if let Some(step) = crate::runtime_hashes::nested::send(self, &receiver, name, &args,
            block == Value::Nil && keywords.is_empty(), destination)?
        { return Ok(step); }
        if matches!(args.as_slice(), [Value::Record(tag, _)] if tag.as_ref() == crate::source_while::PATTERN) {
            let class = self.world.owner(&receiver, &self.state)?;
            if self.world.lookup(&class, name, implicit, true, false, None)?.is_some()
                || block != Value::Nil || !keywords.is_empty() {
                return Err("loop pattern would escape to Ruby code".into());
            }
            return crate::string_scanner::send(self, &receiver, name, &args, &keywords, destination)?
                .ok_or_else(|| "loop pattern requires a scanner primitive".into());
        }
        if let Value::Local(id) = &receiver {
            if self.state.heap.get(id).is_some_and(|object|
                object.kind == "Hash" && (object.site.contains_key(crate::hash_keys::PROBE_INTERRUPTED)
                    || name == "clear" && crate::hash_keys::rebuilding(self, &receiver)))
            {
                if keywords.is_empty() && args.is_empty() && matches!(&block, Value::Block { .. })
                    && matches!(name, "each" | "each_pair" | "each_key" | "each_value") {
                    let class = self.world.owner(&receiver, &self.state)?;
                    return self.ordered_hash_each(receiver, &class, name, block, implicit, destination);
                }
                if !keywords.is_empty() || block != Value::Nil { return Err("Hash rebuild call needs plain arguments".into()); }
                return crate::hash_keys::protected_send(self, &receiver, name, &args, implicit, destination);
            }
        }
        if std::iter::once(&receiver).chain(&args).chain(keywords.iter().flat_map(|(key, value)| [key, value]))
            .any(|value| matches!(value, Value::Local(_)) && crate::hash_keys::rebuilding(self, value)) {
            return Err("callback observes a Hash index during rebuild".into());
        }
        crate::native_blocks::validate_send(&receiver, &args, &keywords)?;
        if let Value::Dynamic { types, .. } = &receiver {
            if types.contains(crate::expr::Types::INSTANCE) {
                if types.contains(crate::expr::Types::NIL) {
                    return Ok(Step::Refine { value: receiver, nil_test: true });
                }
                if *types != crate::expr::Types::INSTANCE {
                    if types.contains(crate::expr::Types::ARRAY) {
                        return Err("instance and Array share an indistinguishable runtime tag".into());
                    }
                    return Ok(crate::runtime_hashes::refine_as(self, &receiver, crate::expr::Types::INSTANCE));
                }
                return crate::arrays::objects::live::call(self, receiver, name, args, block, implicit, keywords, destination);
            }
        }
        if matches!(&receiver, Value::Record(kind, _) if kind.as_ref() == crate::arrays::scan::KIND) {
            if !keywords.is_empty() || block != Value::Nil { return Err("indexed scan needs a plain access".into()); }
            return crate::arrays::scan::send(self, &receiver, name, &args, implicit, destination);
        }
        if matches!(&receiver, Value::Record(kind, _) if kind.as_ref() == crate::arrays::objects::KIND) {
            if !keywords.is_empty() { return Err("object Array call takes no keywords".into()); }
            return crate::arrays::objects::send(self, &receiver, name, &args, &block, implicit, destination);
        }
        if let Some(step) = crate::opaque_identity::observe(self, &receiver, name, &args, &block, &keywords, implicit, destination)? {
            return Ok(step);
        }
        if let Some(alternatives) = class_union::read(&receiver) {
            let mut selected = None;
            if keywords.is_empty() && block == Value::Nil {
                selected = class_union::send(self, &alternatives, name, &args, implicit)?;
            }
            if let Some(selected) = selected {
                return match selected {
                    Selection::Value(value) => crate::arrays::returning(self, value, destination)?
                        .ok_or("class union continuation".into()),
                    Selection::Refine(step) => Ok(step),
                };
            }
            let choices = alternatives.possible(self).into_iter()
                .map(|(code, value)| (code, value.clone())).collect();
            receiver = match class_union::select(self, &alternatives, choices)? {
                Selection::Value(value) => value,
                Selection::Refine(step) => return Ok(step),
            };
        } else if let Some(alternatives) = Alternatives::exception(&receiver) {
            if keywords.is_empty() && block == Value::Nil {
                if let Some(value) = exception_union::send(self, &alternatives, name, &args, implicit)? {
                    return crate::arrays::returning(self, value, destination)?
                        .ok_or("exception union continuation".into());
                }
            }
            let choices = alternatives.possible(self).into_iter()
                .map(|(code, value)| (code, value.clone())).collect();
            receiver = match class_union::select(self, &alternatives, choices)? {
                Selection::Value(value) => value,
                Selection::Refine(step) => return Ok(step),
            };
        }
        let single_argument = args.len() == 1;
        let projected_source = self.native_frame.as_ref().and_then(|frame| frame.projection.as_ref())
            .is_some_and(|(projected, projection)| projection.field.is_none()
                && projected.contains(&receiver) && !projected.exact_collection(&receiver) && !args.iter().any(|value| projected.contains(value)));
        // Use the same source dispatch as the projected receiver's ordinary
        // call path when resolving the operands would leave them unchanged.
        if projected_source && block == Value::Nil && keywords.is_empty()
            && !matches!(name, "[]" | "is_a?" | "kind_of?" | "instance_of?" | "raise" | "fail" | "throw")
            && !name.starts_with("__chiburu_")
            && (!self.fresh_strings || std::iter::once(&receiver).chain(&args).all(|value| {
                !matches!(value, Value::Saved(_)) && self.resolve(value) == *value
            }))
            && args.iter().enumerate().any(|(position, value)| {
                class_union::read(value).is_some() && class_union::exception_argument(self, &args, position).is_some()
            })
            && args.iter().enumerate().all(|(position, value)| {
                class_union::read(value).is_none() || class_union::exception_argument(self, &args, position).is_some()
            })
        {
            let owner = self.world.owner(&receiver, &self.state)?;
            if let Some((rid, closure, entry)) = self.world.lookup(&owner, name, implicit, false, false, None)? {
                if closure.is_null() && self.world.snapshot["core_methods"][&entry].as_u64() != Some(rid) {
                    return Ok(Step::Call(Call {
                        rid, receiver, args, closure: Value::Nil, block, entry: Some(entry), keywords, destination,
                    }));
                }
            }
        }
        for (index, argument) in args.iter_mut().enumerate() {
            let Some(alternatives) = class_union::read(argument) else { continue };
            if index == 0 && single_argument && block == Value::Nil && keywords.is_empty() {
                if let Some(selected) = class_union::hash_argument(self, &receiver, name, implicit, &alternatives)? {
                    return match selected {
                        Selection::Value(value) => crate::arrays::returning(self, value, destination)?
                            .ok_or("class key continuation".into()),
                        Selection::Refine(step) => Ok(step),
                    };
                }
            }
            let choices = alternatives.possible(self).into_iter()
                .map(|(code, value)| (code, value.clone())).collect();
            *argument = match class_union::select(self, &alternatives, choices)? {
                Selection::Value(value) => value,
                Selection::Refine(step) => return Ok(step),
            };
        }
        if matches!(receiver, Value::Local(_)) && self.state.object(&receiver)
            .is_ok_and(|o| o.kind == crate::projection_reads::symbol_cells::OWNER)
        {
            if block != Value::Nil || !keywords.is_empty() {
                return Err("shared Symbol Hash requires a plain selector".into());
            }
            return crate::projection_reads::symbol_cells::access(self, &receiver, name, &args, implicit, destination);
        }
        if let (Value::Saved(id), Value::Nil, []) = (&receiver, &block, keywords.as_slice()) {
            if let Some(step) = crate::runtime_hashes::snapshot::send(self, *id, name, &args, implicit, destination)? {
                return Ok(step);
            }
        }
        if let ("key?" | "has_key?" | "include?" | "member?", [key], Value::Nil, []) =
            (name, args.as_slice(), &block, keywords.as_slice())
        {
            if let Some(step) = self.finite_hash_lookup(&receiver, name, key, implicit, destination)? {
                return Ok(step);
            }
        }
        if let ("[]", [key], Value::Nil, []) = (name, args.as_slice(), &block, keywords.as_slice())
        {
            if let Some(value) = self.saved_hash_lookup(&receiver, key, implicit)? {
                // Evaluate a finite Symbol lookup once at the Ruby read. Its
                // String input can be modified before the result is used.
                if self.source_loop.is_some() && !self.pure_array_callback
                    && matches!(&value, Value::Dynamic { types, .. } if types.contains(crate::expr::Types::SYMBOL))
                {
                    let (symbol, action) = crate::predicate_values::snapshot(self, value)?;
                    return crate::arrays::returning_with_action(self, symbol, destination, Some(action))?
                        .ok_or("saved Symbol lookup continuation".into());
                }
                self.reload()?;
                let caller = self.stack.last_mut().ok_or("saved Hash continuation")?;
                caller.registers[destination] = value;
                caller.pc += 1;
                return Ok(Step::Continue);
            }
            if let Some(step) = self.finite_hash_lookup(&receiver, name, key, implicit, destination)? {
                return Ok(step);
            }
            if let (Some(trace), Value::Saved(id)) = (&self.trace_log, &receiver) {
                if self.world.objects[id]["kind"] == "Hash" {
                    trace.representation_demand(self, &format!("saved Hash #{id} lookup with {:?}",
                        crate::expr::types(&self.resolve(key))));
                }
            }
        }
        if let ("include?", [key], Value::Nil, []) = (name, args.as_slice(), &block, keywords.as_slice()) {
            if let Some(value) = self.saved_array_member(&receiver, key, implicit)? {
                return crate::arrays::returning(self, value, destination)?.ok_or("saved Array continuation".into());
            }
        }
        // String#% reads the format once. A constant format can use the
        // same checked positional lowering as sprintf without publishing
        // a private copy of a mutable saved String to a recursive body.
        if name == "%" && block == Value::Nil && keywords.is_empty() && self.native_frame.is_some()
            && matches!(&receiver, Value::Saved(id) if self.world.objects[id]["kind"] == "String"
                && self.world.objects[id]["singleton_class"].is_null()
                && self.world.objects[id].get("class").is_none_or(|c| c == "String"))
            && matches!(args.as_slice(), [arg] if crate::expr::types(arg)
                .is_some_and(|t| t.subset(crate::expr::Types::OPTIONAL_BYTES)))
        {
            let format = self.clone().materialize_readonly_string(&receiver)?;
            if let Some(step) = crate::decimal_format::positional(
                self, "String", &format, name, &[format.clone(), args[0].clone()], implicit, destination,
            )? {
                return Ok(step);
            }
        }
        // A class predicate observes neither the String's identity nor
        // its contents. Keep the snapshot alias private to this operation.
        let receiver = if self.fresh_strings && self.native_frame.is_some()
            && matches!(name, "is_a?" | "kind_of?" | "instance_of?") && block == Value::Nil
            && keywords.is_empty() && matches!(args.as_slice(), [Value::Class(_)])
            && matches!(&receiver, Value::Saved(id) if self.world.objects[id]["kind"] == "String"
                && self.world.objects[id]["singleton_class"].is_null()
                && self.world.objects[id].get("class").is_none_or(|c| c == "String"))
            && crate::exception_union::intrinsic(self, "String", name, implicit)?
        {
            let mut probe = self.clone();
            probe.materialize_readonly_string(&receiver)?
        } else if self.fresh_strings {
            self.materialize(&receiver)?
        } else {
            receiver
        };
        let mut args = if self.fresh_strings {
            let known_encoding_name = self.native_frame.is_some()
                && name == "force_encoding" && args.len() == 1 && block == Value::Nil && keywords.is_empty()
                && crate::expr::types(&receiver) == Some(crate::expr::Types::BYTES)
                && matches!(&args[0], Value::Saved(id) if self.world.objects[id]["kind"] == "String"
                    && self.world.objects[id]["singleton_class"].is_null())
                && crate::exception_union::intrinsic(self, "String", name, implicit)?;
            // A lexical recursive call may forward an exact initialized
            // encoding name captured by its block. Its String consumer still
            // checks the built-in contract before reading that snapshot.
            let forwards_encoding_name = self.native_frame.is_some() && implicit
                && block == Value::Nil && keywords.is_empty()
                && args.iter().any(|value| crate::string_encoding::saved_name(self, value).is_some())
                && self.world.owner(&receiver, &self.state).ok().is_some_and(|owner| {
                    self.world.lookup(&owner, name, implicit, false, false, None)
                        .is_ok_and(|target| target.is_some_and(|(rid, closure, entry)|
                            closure.is_null() && self.world.snapshot["core_methods"][&entry].as_u64() != Some(rid)
                                && (self.stack.iter().any(|frame| frame.record.id == rid)
                                    || self.suspended_methods.iter().any(|(record, _)| *record == rid))))
                });
            // An intrinsic send consumes the selector as text, without
            // exposing the identity of the initialization-time String.
            let text_argument = if matches!(name, "send" | "__send__" | "public_send") {
                match args.first() {
                    Some(value @ Value::Saved(id)) if self.world.objects[id]["kind"] == "String"
                        && self.world.objects[id]["singleton_class"].is_null()
                        && !self.state.forbidden_saved_reads.contains(value)
                        && !self.state.aliases.contains_key(value)
                        && self.world.owner(&receiver, &self.state).ok().is_some_and(|owner|
                            crate::exception_union::intrinsic(self, &owner, name, implicit).unwrap_or(false)) =>
                    {
                        let (bytes, _) = crate::saved::string_content(&self.world.objects[id])?;
                        Some(Value::Bytes(bytes.into()))
                    }
                    _ => None,
                }
            } else if (self.native_frame.is_some() || self.source_loop.is_some() || self.iterator_local_start.is_some())
                && block == Value::Nil && keywords.is_empty()
            {
                crate::hash_keys::snapshot_string_key(self, &receiver, name, &args, implicit)
            } else { None };
            // Appending to a fresh inline Array stores the reference.
            // Leave a saved String's identity intact until a consumer
            // actually reads or writes it. Never do this for an override
            // or for a store into a shared heap buffer.
            let keep_reference = matches!(name, "<<" | "push") && block == Value::Nil && keywords.is_empty()
                && matches!(args.as_slice(), [value @ Value::Saved(id)] if
                    self.world.objects[id]["kind"] == "String" && self.world.objects[id]["frozen"] != true
                    && !self.state.aliases.contains_key(value) && !self.state.forbidden_saved_reads.contains(value))
                && matches!(&receiver, Value::Local(id) if self.native_frame.as_ref().is_some_and(|f| *id >= f.first_local)
                    && !self.state.runtime_arrays.contains_key(id) && !self.state.escaped_arrays.contains(id)
                    && self.state.object(&receiver).is_ok_and(|o| o.kind == "Array" && o.class == "Array"
                        && !o.site.contains_key(crate::class_objects::SINGLETON_SLOT)))
                && crate::exception_union::intrinsic(self, "Array", name, implicit)?;
            let borrowed_text = name == "+" && self.native_frame.is_some()
                && block == Value::Nil && keywords.is_empty()
                && crate::expr::types(&receiver) == Some(crate::expr::Types::BYTES)
                && matches!(args.as_slice(), [Value::Saved(id)] if self.world.objects[id]["kind"] == "String"
                    && self.world.objects[id]["singleton_class"].is_null()
                    && self.world.objects[id].get("class").is_none_or(|c| c == "String"))
                && crate::exception_union::intrinsic(self, "String", name, implicit)?;
            args.iter().enumerate()
                .map(|(index, value)| if keep_reference {
                    Ok(value.clone())
                } else if borrowed_text {
                    self.clone().materialize_readonly_string(value)
                } else if index == 0 && text_argument.is_some() {
                    Ok(text_argument.clone().unwrap())
                } else if known_encoding_name {
                    self.materialize_readonly_string(value)
                } else if forwards_encoding_name && crate::string_encoding::saved_name(self, value).is_some() {
                    Ok(value.clone())
                } else {
                    self.materialize(value)
                })
                .collect::<Result<Vec<_>, _>>()?
        } else {
            args
        };
        if name == "hexdigest" && keywords.is_empty() && block == Value::Nil {
            if let Some(step) = crate::extension_adapters::hexdigest(self, &receiver, &args, implicit, destination)? {
                return Ok(step);
            }
        }
        if let Some((projected, projection)) = self.native_frame.as_ref().and_then(|frame| frame.projection.as_ref()) {
            let shared_projection = projection.field.is_none();
            let source_callback = shared_projection && keywords.is_empty() && match (name, &receiver) {
                    ("[]" | "call", Value::Block { frame, .. }) => self.stack.iter()
                        .any(|activation| activation.frame.local().ok() == Some(*frame)),
                    ("[]" | "call", Value::Saved(id)) => self.world.objects.get(id).is_some_and(|object| {
                        object["kind"] == "Closure" && object["singleton_class"].is_null()
                            && object.get("class").is_none_or(|class| class == "Proc")
                    }),
                    ("bind", Value::Saved(id)) if args.len() == 1 && block == Value::Nil =>
                        self.world.saved_method(*id, false).is_ok(),
                    _ => false,
                };
            // Pass a projected object only to a closed source method. The
            // ordinary proof checks its field accesses in the same activation
            // or rebases them at the next projected boundary.
            let pattern_input = shared_projection && block == Value::Nil && keywords.is_empty()
                && !args.is_empty() && args.iter().all(|v| match v {
                    // A union can mix a caller's projected pattern with
                    // a literal captured during initialization.
                    Value::Saved(id) => self.world.objects.get(id).is_some_and(|o|
                        o["kind"] == "Instance" && o["class"] == "Regexp" && o["singleton_class"].is_null()),
                    _ => self.state.object(v).is_ok_and(|o|
                        o.kind == "Instance" && o.class == "Regexp" && o.site.is_empty()),
                })
                && (matches!(&receiver, Value::Class(owner) if owner.as_ref() == "Regexp" && name == "union" && args.len() >= 2)
                    || args.len() == 1 && matches!(name, "scan" | "check" | "skip" | "scan_until" | "match?")
                        && self.state.object(&receiver).is_ok_and(|o| o.kind == "StringScanner"))
                && self.world.lookup(&self.world.owner(&receiver, &self.state)?, name, implicit, true, false, None)?.is_none();
            let borrowed = !source_callback && !pattern_input && args.iter().any(|value| projected.contains(value));
            // Source class methods can forward an ordinary projected instance.
            // Keep its original identity and field checks through construction.
            // A partial collection cannot be observed through this path.
            let class_helper = borrowed && shared_projection && block == Value::Nil && keywords.is_empty()
                && matches!(receiver, Value::Class(_))
                && args.iter().filter(|v| projected.contains(v)).all(|v|
                    projected.borrowed_operand(v) && crate::projection_reads::instance(&self.state, v));
            let forward = borrowed && shared_projection && block == Value::Nil && keywords.is_empty()
                // A recursive activation can lend its projected objects to
                // a source helper on self. Keep the helper in this projection:
                // missing fields demand their original paths on self or an argument.
                && (class_helper || projection.object_inputs || projection.graph.saved.is_some()
                    && implicit && projected.is_root(&receiver)
                    && args.iter().all(|v| !projected.contains(v) || projected.borrowed_operand(v)))
                && (projected.contains(&receiver) || crate::projection_reads::instance(&self.state, &receiver)
                    || matches!(receiver, Value::Class(_)));
            if (borrowed && !forward)
                || keywords.iter().any(|(key, value)| projected.contains(key) || projected.contains(value))
            {
                return Err("native binding receiver escapes its projection".into());
            }
            // An exact read-only projection has all entries. Use normal
            // collection dispatch, with mutations checked at method exit.
            if forward || projected.contains(&receiver) && !projected.exact_collection(&receiver) {
                let local_block = shared_projection && matches!(&block, Value::Block { frame, .. }
                    if self.stack.iter().any(|activation| activation.frame.local().ok() == Some(*frame)));
                let local_transfer = shared_projection && match name {
                    "catch" => local_block,
                    "throw" => block == Value::Nil,
                    "block_given?" => args.is_empty() && block == Value::Nil,
                    _ => false,
                };
                let shape_query = shared_projection && block == Value::Nil && keywords.is_empty()
                    && matches!((name, args.as_slice()),
                        ("class" | "nil?" | "!", [])
                        | ("is_a?" | "kind_of?" | "instance_of?", [Value::Class(_)]));
                // Selected Hash inputs contain only the requested keys.
                // Intercept verified lookups before normal Hash dispatch
                // can observe a partial set of entries.
                let partial = projected.contains(&receiver) && self.state.object(&receiver)
                    .is_ok_and(|o| o.kind == crate::projection_reads::SYMBOL_INPUT);
                if partial && !shape_query {
                    if !shared_projection || block != Value::Nil || !keywords.is_empty() {
                        return Err("projected Hash requires a checked Symbol read".into());
                    }
                    return crate::projection_reads::symbol_cells::access(self, &receiver, name, &args, implicit, destination);
                }
                let symbol_read = shared_projection && name == "[]" && block == Value::Nil
                    && keywords.is_empty() && matches!(args.as_slice(), [Value::Symbol(_)])
                    && crate::projection_reads::symbol_hash(&self.state, &receiver)
                    && self.world.lookup("Hash", "[]", implicit, true, false, None)?.is_none()
                    && self.world.lookup("Hash", "default", false, true, false, None)?.is_none()
                    && crate::dynamic::verify(self, "Hash", "[]", implicit).is_ok()
                    && crate::dynamic::verify(self, "Hash", "default", false).is_ok();
                // Reflective dispatch re-enters this guard with the actual
                // selector. It cannot use a projection as an opaque argument.
                let dispatch = shared_projection && matches!(name, "send" | "__send__" | "public_send")
                    && (block == Value::Nil || local_block) && self.world.owner(&receiver, &self.state)
                        .is_ok_and(|owner| crate::exception_union::intrinsic(self, &owner, name, implicit).unwrap_or(false));
                let pattern_read = shared_projection && block == Value::Nil && keywords.is_empty()
                    && args.is_empty() && matches!(name, "source" | "options" | "__host_metadata" | "to_s")
                    && self.state.object(&receiver).is_ok_and(|o| o.kind == "Instance" && o.class == "Regexp")
                    && self.world.lookup("Regexp", name, implicit, true, false, None)?.is_none();
                let verified = pattern_read || dispatch || symbol_read || shape_query || implicit && (name == "raise" || name == "fail"
                    || local_transfer || name.starts_with("__chiburu_regexp_literal_"));
                if forward || !verified {
                    // A known source body can keep using the same projected
                    // receiver. Keyword arguments already passed the escape
                    // check above and are bound by the normal Ruby prologue.
                    if (block == Value::Nil || local_block) && (keywords.is_empty() || shared_projection) {
                        if !forward && name.starts_with("__chiburu_defined_") {
                            if let Some(step) = crate::queries::send(self, &receiver, name, &args, &block, &keywords, destination)? {
                                return Ok(step);
                            }
                        }
                        let owner = self.world.owner(&receiver, &self.state)?;
                        if !forward && name == "method" && block == Value::Nil && keywords.is_empty() {
                            if let Some(step) = crate::method_value::projected_metadata(
                                self, &receiver, &owner, &args, implicit, destination,
                            )? { return Ok(step); }
                        }
                        // Kernel conversions use the operand, never the
                        // projected self. Source overrides still take priority
                        // and a borrowed operand cannot cross this boundary.
                        let conversion = !forward && implicit && block == Value::Nil && keywords.is_empty()
                            && crate::conversions::kernel_conversion(name);
                        // A literal block already captures its lexical self. Constructing
                        // a Proc does not inspect the receiver or bypass checks on calls
                        // made from the block.
                        let constructor = !forward && implicit && local_block && keywords.is_empty()
                            && matches!(name, "proc" | "lambda");
                        let source_constructor = class_helper && name == "new";
                        let target = self.world.lookup(&owner, name, implicit, conversion || constructor || source_constructor, false, None)?;
                        if target.is_none() && !forward && block == Value::Nil && !matches!(name, "string=" | "concat" | "<<")
                            && self.state.object(&receiver).is_ok_and(|obj| obj.kind == "StringScanner")
                        {
                            if let Some(step) = crate::string_scanner::send(self, &receiver, name, &args, &keywords, destination)? {
                                return Ok(step);
                            }
                        }
                        if let Some((rid, closure, entry)) = target {
                            if closure.is_null() && self.world.snapshot["core_methods"][&entry].as_u64() != Some(rid) {
                                return Ok(Step::Call(Call {
                                    rid, receiver, args, closure: Value::Nil, block, entry: Some(entry), keywords, destination,
                                }));
                            }
                        } else if constructor {
                            if let Some(step) = crate::proc_support::send(
                                self, &receiver, &owner, name, &args, &block, implicit, destination,
                            )? { return Ok(step); }
                        } else if source_constructor {
                            let Value::Class(target) = &receiver else { unreachable!() };
                            crate::saved_instance::plain_layout(&self.world, target, "Instance")?;
                            let Some((rid, init, entry)) = self.world.lookup(target, "initialize", true, true, false, None)? else {
                                return Err("borrowed constructor needs a source initializer".into());
                            };
                            if !init.is_null() || self.world.snapshot["core_methods"][&entry].as_u64() == Some(rid) {
                                return Err("borrowed constructor needs a source initializer".into());
                            }
                            if let Some(c) = &mut self.contracts { c.intrinsic(&mut self.world, &owner, name, implicit)?; }
                            return self.construct(target, name, args, block, keywords, destination);
                        } else if conversion {
                            if let Some(step) = crate::conversions::send(
                                self, &owner, name, &args, &keywords, implicit, destination,
                            )? { return Ok(step); }
                        }
                    }
                    return Err("native binding receiver escapes its projection".into());
                }
            }
        }
        if let Some(step) = crate::rack_response::encode(self, &receiver, name, &args, destination)? {
            return Ok(step);
        }
        if name == "each" && args.is_empty() && keywords.is_empty() && matches!(block, Value::Block { .. }) {
            if let Some(step) = crate::rack_response::snapshot_headers(self, &receiver, destination)? {
                return Ok(step);
            }
        }
        if let Value::Local(id) = &receiver {
            if !self.hash_callback && self.iterator_append_target == Some(*id)
                // A Ruby method on a promoted accumulator still needs normal
                // lookup, including overrides and argument checks.
                && !(self.state.runtime_hashes.contains_key(id)
                    && self.world.lookup(&self.world.owner(&receiver, &self.state)?, name, implicit, true, false, None)?
                        .is_some_and(|(rid, _, entry)| self.world.snapshot["core_methods"][entry].as_u64() != Some(rid)))
            {
                if self.state.runtime_hashes.contains_key(id) {
                    if block != Value::Nil || !keywords.is_empty() {
                        return Err("iterator Hash access has a block or keywords".into());
                    }
                    return crate::runtime_hashes::send(
                        self,
                        &receiver,
                        name,
                        &args,
                        &block,
                        implicit,
                        destination,
                    )?.ok_or("iterator Hash continuation".into());
                }
                return crate::host_each::append(
                    self,
                    *id,
                    name,
                    &args,
                    &block,
                    &keywords,
                    implicit,
                    destination,
                );
            }
        }
        if keywords.is_empty() && block == Value::Nil {
            if name == "respond_to?" {
                if let Some(value) = crate::reflection::union_response(self, &receiver, &args, implicit) {
                    return crate::arrays::returning(self, value, destination)?
                        .ok_or("union response query continuation".into());
                }
            }
            if let Some(value) =
                crate::dynamic::class_union_test(self, &receiver, name, &args, implicit)?
            {
                return crate::arrays::returning(self, value, destination)?
                    .ok_or("class test continuation".into());
            }
            if let Some(value) =
                crate::byte_comparisons::nullable(self, &receiver, name, &args, implicit)
            {
                return crate::arrays::returning(self, value, destination)?
                    .ok_or("comparison continuation".into());
            }
        }
        if matches!(name, "to_sym" | "intern") && args.is_empty() && keywords.is_empty() && block == Value::Nil
            && matches!(&receiver, Value::Dynamic { types, .. }
                if *types == crate::expr::Types::BYTES || name == "to_sym"
                    && *types == crate::expr::Types::BYTES.union(crate::expr::Types::SYMBOL))
            && self.expressions.borrow().literal_bytes(&receiver).is_none()
            && crate::dynamic::verify(self, "String", name, implicit).is_ok()
            && crate::dynamic::verify(self, "String", "__string_intern", true).is_ok()
            && (crate::expr::types(&receiver) == Some(crate::expr::Types::BYTES)
                || crate::dynamic::verify(self, "Symbol", name, implicit).is_ok())
        {
            if crate::expr::types(&receiver) != Some(crate::expr::Types::BYTES)
                && crate::host_each::partitioned_key(self, &receiver)
            {
                return Ok(crate::runtime_hashes::refine_as(self, &receiver, crate::expr::Types::SYMBOL));
            }
            if let Some(step) = crate::string_encoding::validate_bytes(self, &receiver)? {
                return Ok(step);
            }
            if !crate::branch_facts::ascii_content(self, &receiver)
                && self.expressions.borrow().non_ascii_encoding(&receiver) == Some(crate::expr::Encoding::Binary)
            {
                return Err("non-ASCII binary Symbol needs an encoding-aware representation".into());
            }
            // A Symbol owns the spelling at the time of conversion.
            // Never retag the caller's mutable String in place.
            let symbol = self.expressions.borrow_mut().fresh(crate::expr::Expr::Apply {
                op: crate::expr::PureOp::StringSymbol, args: vec![receiver.clone()],
            }, crate::expr::Types::SYMBOL);
            crate::branch_facts::interned(self, &receiver, &symbol);
            return crate::arrays::returning(self, symbol, destination)?
                .ok_or("missing Symbol conversion continuation".into());
        }
        if name == "index" && keywords.is_empty() {
            if let Some(step) =
                crate::regexp_index::send(self, &receiver, &args, implicit, destination)?
            {
                return Ok(step);
            }
        }
        if name == "to_s" && args.is_empty() && keywords.is_empty() && block == Value::Nil
            && crate::expr::types(&receiver) == Some(crate::expr::Types::INT.union(crate::expr::Types::NIL))
            && crate::dynamic::verify(self, "Integer", name, implicit).is_ok()
            && crate::dynamic::verify(self, "NilClass", name, implicit).is_ok()
        {
            // The same native String conversion handles both boxed tags.
            let value = self.expressions.borrow_mut().apply(
                crate::expr::PureOp::ToString, vec![receiver.clone()], crate::expr::Types::BYTES,
            );
            return crate::arrays::returning(self, value, destination)?
                .ok_or("nullable Integer text continuation".into());
        }
        if matches!(&receiver,Value::Dynamic{types,..}if types.contains(crate::expr::Types::NIL)&&*types!=crate::expr::Types::NIL)
            && !matches!(name, "==" | "nil?" | "!")
        {
            return Ok(Step::Refine {
                value: receiver,
                nil_test: true,
            });
        }
        if matches!(&receiver, Value::Dynamic { types: crate::expr::Types::BOOL, .. }) {
            // Both singleton classes share a Boolean representation. A
            // class object or an exact-class comparison needs the actual
            // singleton, even when neither class overrides the method.
            let mut concrete = matches!(name, "respond_to?" | "class" | "instance_of?") && keywords.is_empty();
            concrete |= ["TrueClass", "FalseClass"].iter().any(|owner| {
                match self.world.lookup(owner, name, implicit, true, false, None) {
                    Ok(Some((rid, _, entry))) => self.world.snapshot["core_methods"][&entry].as_u64() != Some(rid),
                    Err(_) => true,
                    // A missing call can observe the actual receiver through
                    // method_missing or the NoMethodError itself.
                    Ok(None) => matches!(crate::reflection::presence(&self.world, owner, name), Ok((false, _))),
                }
            });
            if concrete {
                return Ok(Step::Refine { value: receiver, nil_test: false });
            }
        }
        if name == "empty?" && args.is_empty() && keywords.is_empty() && block == Value::Nil {
            if let Some(step) = crate::runtime_hashes::union_empty(self, &receiver, implicit, destination)? {
                return Ok(step);
            }
        }
        // Keep shared tag operations intact. All other sends on a union of
        // represented runtime values use the usual Ruby lookup per domain.
        if !matches!(name, "!" | "nil?" | "==" | "!=" | "===" | "is_a?" | "kind_of?" | "instance_of?" | "equal?" | "__core_type" | "__core_nil") {
            if let Some(step) = crate::runtime_hashes::class_refinement(self, &receiver) {
                return Ok(step);
            }
        }
        if let Value::Pointer { domain, .. } = &receiver {
            if domain.as_deref() == Some("class:Hash")
                && matches!(name, "[]=" | "store")
                && args.len() == 2
            {
                self.effects.push(crate::plan::Effect::HeapSet {
                    target: receiver,
                    key: args[0].clone(),
                    value: args[1].clone(),
                });
                self.reload()?;
                let a = self.stack.last_mut().ok_or("missing continuation")?;
                a.registers[destination] = args[1].clone();
                a.pc += 1;
                return Ok(Step::Continue);
            }
        }
        let class = self.world.owner(&receiver, &self.state)?;
        let found = match self.world.lookup(&class, name, implicit, true, false, None) {
            Ok(found) => found,
            Err(error) if error == "native visibility" && matches!(name, "raise" | "fail")
                && matches!(&receiver, Value::Class(module) if module.as_ref() == "Kernel")
                && self.world.classes["Kernel"]["singleton_class"].is_null() => {
                return crate::exceptions::raise(self, "Kernel", name, &args, &block, &keywords);
            }
            Err(error) if error == "method visibility" => {
                if !crate::reflection::protected_access(self, &class, name)? {
                    return crate::reflection::inaccessible(self, receiver, &class, name, args, block, keywords, destination);
                }
                self.world.lookup(&class, name, true, true, false, None)?
            }
            Err(error) if error.starts_with("undefined_methods: ") => {
                return crate::reflection::missing(
                    self, receiver, &class, name, args, block, keywords, destination,
                );
            }
            Err(error) if error == "removed_native_methods: Integer#to_s" => {
                let chain = self.world.ancestors(&class)?;
                let index = chain.iter().position(|owner| owner == "Integer").ok_or("removed native owner missing")?;
                let inherited = &chain[index + 1..];
                let method = self.world.lookup(&class, name, implicit, true, false, Some(inherited))?;
                if method.is_none() && inherited.iter().any(|owner| owner == "Kernel") {
                    crate::dynamic::verify(self, "Kernel", "to_s", implicit)?;
                    let count = args.len() + usize::from(!keywords.is_empty());
                    if count != 0 { return Err(crate::exceptions::wrong_arguments(count, 0)); }
                    let value = crate::collection_text::default_inspect(self, &receiver)?
                        .ok_or("inherited Integer display needs the Kernel inspection layout")?;
                    return crate::arrays::returning(self, value, destination)?
                        .ok_or("inherited Integer display continuation".into());
                }
                method
            }
            Err(error) => {
                if let Some(entry) = error.strip_prefix("native alias: ") {
                    let binding = &self.world.snapshot["method_native_aliases"][entry];
                    if binding["owner"] == "Integer" && binding["name"] == "to_s" {
                        if !keywords.is_empty() { return Err("native alias needs positional arguments".into()); }
                        return crate::integer_limits::native_to_s(self, &receiver, &args, destination);
                    }
                }
                if let (Value::Class(target), Some(entry)) = (&receiver, error.strip_prefix("native alias: ")) {
                    let alias = &self.world.snapshot["method_native_aliases"][entry];
                    if alias["owner"] == "Class" && alias["name"] == "new" {
                        crate::dynamic::verify(self, "Class", "new", false)?;
                        return self.construct(target, "new", args, block, keywords, destination);
                    }
                }
                return Err(Failure::Refusal(error));
            }
        };
        if name == "require" && implicit && found.is_none() && block == Value::Nil
            && keywords.is_empty() && args.len() == 1
            && self.world.ancestors(&class)?.iter().any(|owner| owner == "Kernel" || owner == "Object")
        {
            let feature = self.expressions.borrow().literal_bytes(&args[0])
                .and_then(|bytes| String::from_utf8(bytes).ok());
            if feature.is_some_and(|key| {
                crate::load_hints::inputs::feature(&key);
                self.world.snapshot["loaded_features"][&key] == true
            }) {
                crate::dynamic::verify(self, &class, name, true)?;
                return crate::arrays::returning(self, Value::Bool(false), destination)?
                    .ok_or_else(|| "require continuation".into());
            }
        }
        if class == "Symbol" && found.is_none() && keywords.is_empty()
            && matches!(name, "[]" | "slice" | "=~" | "match" | "match?")
        {
            // Use the symbol's spelling even when Symbol#to_s is overridden.
            // Reuse the String send in this frame so $~ belongs to the caller.
            crate::dynamic::verify(self, "Symbol", name, implicit)?;
            let text = crate::dynamic::send(self, &receiver, "__symbol_text", &[], true)?
                .ok_or("Symbol needs a represented name")?;
            let method = if name == "[]" { "slice" } else { name };
            if method != "slice" { crate::dynamic::verify(self, "String", method, false)?; }
            return self.call(text, method, args, block, false, keywords, destination);
        }
        if class == "NilClass" && name == "=~" && found.is_none() && keywords.is_empty() {
            crate::dynamic::verify(self, "NilClass", name, implicit)?;
            if args.len() != 1 { return Err(crate::exceptions::wrong_arguments(args.len(), 1)); }
            return crate::arrays::returning(self, Value::Nil, destination)?
                .ok_or("nil match continuation".into());
        }
        if let (Value::Saved(id), "[]", [key], Value::Nil, []) =
            (&receiver, name, args.as_slice(), &block, keywords.as_slice())
        {
            if found.is_none() && self.world.objects[id]["guest_environment"] == "initial-v1" {
                // Only explicitly captured settings are public constants.
                // Never consult the compiler process or Worker bindings.
                let bytes = self.expressions.borrow().literal_bytes(key)
                    .ok_or("guest ENV read requires a constant string key")?;
                let name = std::str::from_utf8(&bytes).map_err(|_| "guest ENV key encoding")?;
                if name.contains('\0') {
                    return Err(Failure::Ruby(Value::error("ArgumentError")));
                }
                let value = match self.world.objects[id]["environment_values"].get(name) {
                    Some(text) => {
                        let value = self.expressions.borrow_mut().fresh_copy(
                            Value::text(text.as_str().ok_or("guest ENV value")?));
                        crate::string_mutability::intrinsically_frozen(self, &value);
                        value
                    }
                    None => Value::Nil,
                };
                return crate::arrays::returning(self, value, destination)?
                    .ok_or("guest ENV read continuation".into());
            }
        }
        if class == "ObjectSpace::WeakMap" && found.is_none() && matches!(name, "[]" | "[]=" | "delete") {
            let (Value::Saved(map), "[]", [key], Value::Nil, []) =
                (&receiver, name, args.as_slice(), &block, keywords.as_slice())
            else { return Err("WeakMap requires a captured read-only lookup".into()) };
            let value = self.saved_weak_lookup(*map, key)?;
            return crate::arrays::returning(self, value, destination)?
                .ok_or("saved WeakMap read continuation".into());
        }
        if matches!(&receiver, Value::Local(id) if self.state.heap.get(id).is_some_and(|o| o.kind == "StringScanner"))
            && found.is_none() && block == Value::Nil
        {
            if let Some(step) = crate::string_scanner::send(self, &receiver, name, &args, &keywords, destination)? {
                return Ok(step);
            }
        }
        let own_override = found.as_ref().is_some_and(|(_, _, entry)|
            entry.split_once('#').is_some_and(|(owner, _)| owner == class
                || self.state.object(&receiver).is_ok_and(|object| owner == object.class)));
        if let Some(step) = crate::class_copy::instance_send(
            self, &receiver, name, &args, &block, &keywords, own_override, implicit, destination,
        )? {
            return Ok(step);
        }
        if matches!(name, "object_id" | "__id__") && (!args.is_empty() || !keywords.is_empty())
            && found.is_none()
        {
            crate::dynamic::verify(self, &class, name, implicit)?;
            return Err(crate::exceptions::wrong_arguments(args.len() + usize::from(!keywords.is_empty()), 0));
        }
        if keywords.is_empty() && block == Value::Nil && found.as_ref().is_none_or(|(rid, closure, key)| {
            closure.is_null() && self.world.snapshot["core_methods"][key].as_u64() == Some(*rid)
        }) {
            if class == "SingletonClass:File" && matches!(&receiver, Value::Class(c) if c.as_ref() == "File") {
                if name == "join" {
                    if let Some(step) = crate::string_join::path(self, &args, implicit, destination)? {
                        return Ok(step);
                    }
                }
                if let Some(step) = crate::staged_call::path_operation(self, name, &args, implicit, destination)? {
                    return Ok(step);
                }
            }
            if let Some(step) = crate::constant_float::send(self, &receiver, name, &args, implicit, destination)? {
                return Ok(step);
            }
        }
        if keywords.is_empty() {
            if let Some(step) = crate::rack_input::send(self, &receiver, name, &args, &block, implicit, destination)? {
                return Ok(step);
            }
        }
        if keywords.is_empty() {
            if found.is_some() {
                if let Some(step) = crate::host::regexp_facade_arguments(
                    self, &receiver, name, &args, &block,
                )? {
                    return Ok(step);
                }
            }
            if let Some(step) =
                crate::regexp::search_spans(self, &receiver, name, &args, &block, destination)?
            {
                return Ok(step);
            }
            if let Some(step) =
                crate::regexp::native_test(self, &receiver, name, &args, &block, destination)?
            {
                return Ok(step);
            }
        }
        if keywords.is_empty() && block == Value::Nil {
            if let Some(step) =
                crate::returning_host::send(self, &receiver, &class, name, &args, implicit, destination)?
            {
                return Ok(step);
            }
        }
        if keywords.is_empty() {
            if let Some(step) = crate::host_delegation::send(
                self, &receiver, &class, name, found.as_ref(), &args, &block, destination,
            )? {
                return Ok(step);
            }
        }
        if let Some((rid, closure, key)) = &found {
            if args.len() == 1 && closure.is_null() && block == Value::Nil && keywords.is_empty()
            {
                if let Some(step) = crate::text_loop::send(self, *rid, &class, &args[0], destination)? {
                    return Ok(step);
                }
            }
            if key == "SingletonClass:Host::Regexp#split_state"
                && matches!(&receiver, Value::Class(owner) if owner.as_ref() == "Host::Regexp")
                && closure.is_null() && keywords.is_empty() && self.contracts.is_some()
            {
                if block != Value::Nil {
                    return Err("split Host block".into());
                }
                return crate::regexp_split::split_state(self, &args, destination);
            }
            // An isolated summary must see each source call. A projection
            // can still record the table lookup and the delegated Hash access.
            if self.execution != Execution::Summary && self.contracts.is_some()
                && class != "Hash" && closure.is_null() && block == Value::Nil && keywords.is_empty()
                && matches!((name, args.len()), ("[]" | "delete", 1) | ("[]=", 2))
                && crate::hash_delegate_prefix::direct_receiver(self, &receiver, name)
            {
                if let Some(normalized) = crate::hash_delegate_prefix::access_key(self, &class, name, &args[0]) {
                    let mut args = args;
                    args[0] = normalized;
                    return self.hash_delegate(&receiver, name, args, destination);
                }
            }
            if key == "SingletonClass:Host::Regexp#metadata_tuple"
                && matches!(&receiver, Value::Class(owner) if owner.as_ref() == "Host::Regexp")
                && closure.is_null()
                && block == Value::Nil
                && keywords.is_empty()
            {
                if let Some(step) = crate::regexp::metadata_tuple(self, &args, destination)? {
                    return Ok(step);
                }
            }
            if key == "SingletonClass:Host::Stdio#write"
                && matches!(&receiver, Value::Class(owner) if owner.as_ref() == "Host::Stdio")
                && keywords.is_empty()
            {
                if let Some(step) = crate::stdio_host::check(self, &class, &args, &block)? {
                    return Ok(step);
                }
            }

            if let Some(step) = crate::struct_values::saved_accessor(self, &receiver, *rid, closure, key, &args, &keywords, destination)? {
                return Ok(step);
            }
            if self.world.snapshot["core_methods"][key].as_u64() != Some(*rid) {
                if closure.is_null() && block == Value::Nil && keywords.is_empty() {
                    if let Some(step) = crate::ivar_getter::read_environment(self, *rid, &receiver, &args, destination)? {
                        return Ok(step);
                    }
                }
                let closure = self.saved_closure(closure, *rid, &receiver, true)?;
                if args.is_empty() && block == Value::Nil && keywords.is_empty() {
                    if let Some((value, action)) = crate::ivar_getter::call_result(self, *rid, &receiver, &closure)? {
                        self.reload()?;
                        let caller = self.stack.last_mut().ok_or("getter continuation")?;
                        caller.registers[destination] = value;
                        caller.pc += 1;
                        self.inlined_getters += 1;
                        return Ok(action.map_or(Step::Continue, Step::IteratorHash));
                    }
                }
                return Ok(Step::Call(Call {
                    rid: *rid,
                    receiver,
                    args,
                    closure,
                    block,
                    entry: Some(key.clone()),
                    keywords,
                    destination,
                }));
            }
        }
        if block == Value::Nil && keywords.is_empty() {
            if let Some(step) = crate::decimal_format::positional(
                self, &class, &receiver, name, &args, implicit, destination,
            )? {
                return Ok(step);
            }
            if let Some(step) = crate::process_clock::send(
                self, &class, &receiver, name, &args, implicit, destination,
            )? {
                return Ok(step);
            }
            if let Some(step) =
                crate::time_clock::send(self, &receiver, name, &args, implicit, destination)?
            {
                return Ok(step);
            }
        }
        if let Some(step) = crate::time_clock::body(
            self, &receiver, &class, name, &args, &block, &keywords, implicit, destination,
        )? {
            return Ok(step);
        }
        if keywords.is_empty() {
            if let Some(step) = crate::boolean_operators::send(
                self, &receiver, name, &args, implicit, destination,
            )? {
                return Ok(step);
            }
        }
        if keywords.is_empty() {
            if let Some(step) = crate::proc_support::send(
                self, &receiver, &class, name, &args, &block, implicit, destination,
            )? {
                return Ok(step);
            }
        }
        // A RubyState has a single running fiber, including across host
        // suspension. No competing caller can acquire this reentrant lock.
        // Invoke the original block so returns and exceptions unwind normally.
        if class == "Monitor" && name == "synchronize"
            && self.world.classes[&class]["monitor_core"] == "reentrant-lock-v1"
            && self.state.object(&receiver).is_ok_and(|o| o.kind == "OpaqueMonitor")
        {
            if !args.is_empty() || !keywords.is_empty() {
                return Err(Failure::Ruby(Value::error("ArgumentError")));
            }
            if block == Value::Nil {
                return Err(Failure::Ruby(Value::error("LocalJumpError")));
            }
            return self.call(block, "call", vec![], Value::Nil, false, vec![], destination);
        }
        if (class == "Proc" || matches!(receiver, Value::Block { .. }))
            && matches!(name, "call" | "[]" | "yield" | "===")
        {
            if let Value::Block { rid, receiver: target, .. } = &receiver {
                crate::dynamic::verify(self, &class, name, implicit)?;
                if *rid == crate::iteration::YIELD_RECORD && !self.records.contains_key(rid) {
                    if !keywords.is_empty() {
                        return Err("Enumerator yields with keywords need represented arguments".into());
                    }
                    return Ok(Step::EnumeratorYield {
                        target: target.as_ref().clone(), values: args, destination,
                    });
                }
                return Ok(Step::Call(Call {
                    rid: *rid,
                    receiver: target.as_ref().clone(),
                    args,
                    closure: receiver,
                    block,
                    entry: None,
                    keywords,
                    destination,
                }));
            }
            if let Value::Saved(id) = &receiver {
                let object = &self.world.objects[id];
                if object["kind"] == "Closure" && object["singleton_class"].is_null() {
                    let rid = object["irep"].as_u64().ok_or("saved Proc body missing")?;
                    crate::dynamic::verify(self, &class, name, implicit)?;
                    let closure =
                        self.saved_closure(&serde_json::json!({"ref": id}), rid, &receiver, false)?;
                    let Value::Block { receiver, .. } = &closure else {
                        return Err("saved Proc closure missing".into());
                    };
                    return Ok(Step::Call(Call {
                        rid,
                        receiver: receiver.as_ref().clone(),
                        args,
                        closure,
                        block,
                        entry: None,
                        keywords,
                        destination,
                    }));
                }
            }
        }
        if implicit && matches!(name, "__method__" | "__callee__") && keywords.is_empty() {
            crate::dynamic::verify(self, &class, name, true)?;
            if !args.is_empty() {
                return Err(Failure::Ruby(Value::error("ArgumentError")));
            }
            let value = self.stack.last()
                .and_then(|frame| crate::continuation_boundary::method_entry(&self.state, frame))
                .and_then(|entry| {
                    let (_, name) = entry.split_once('#')?;
                    let definition = self.world.snapshot["method_definition_names"][&entry]
                        .as_str().unwrap_or(name);
                    Some(Value::Symbol(definition.into()))
                }).unwrap_or(Value::Nil);
            return crate::arrays::returning(self, value, destination)?.ok_or("method name continuation".into());
        }
        if implicit && matches!(name, "raise" | "fail") {
            return crate::exceptions::raise(self, &class, name, &args, &block, &keywords);
        }
        if matches!(name, "block_given?" | "iterator?") && implicit && keywords.is_empty() {
            crate::dynamic::verify(self, &class, name, true)?;
            if !args.is_empty() {
                return Err(Failure::Ruby(Value::error("ArgumentError")));
            }
            let present = crate::proc_support::block_given(self)?;
            return crate::arrays::returning(self, Value::Bool(present), destination)?
                .ok_or_else(|| "block presence continuation missing".into());
        }
        if matches!(name, "local_variables" | "global_variables") && keywords.is_empty() {
            crate::dynamic::verify(self, &class, name, implicit)?;
            if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
            let names = if name == "local_variables" {
                let rid = self.stack.last().ok_or("local_variables caller missing")?.record.id;
                self.world.lexical_locals(rid)?
            } else {
                crate::request_globals::names(self)
            };
            let array = crate::method_value::array(self, names);
            return crate::arrays::returning(self, array, destination)?.ok_or("variable list continuation".into());
        }
        if name == "__ENCODING__" && implicit && keywords.is_empty()
            && self.world.ancestor_chain(&class)?.iter().any(|owner| owner == "Kernel")
        {
            crate::dynamic::verify(self, &class, name, implicit)?;
            if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
            return crate::arrays::returning(self, Value::text("UTF-8"), destination)?
                .ok_or("source encoding continuation".into());
        }
        if name == "__vm_float_decimal" && keywords.is_empty() && block == Value::Nil {
            if let Some(step) = crate::decimal_format::float_decimal(self, &class, &receiver, &args, implicit, destination)? {
                return Ok(step);
            }
        }
        if name == "caller" && keywords.is_empty() && (matches!(&receiver, Value::Class(name) if name.as_ref() == "Kernel")
            || self.world.ancestor_chain(&class)?.iter().any(|owner| owner == "Kernel"))
        {
            if self.execution == Execution::Summary { return Err("caller needs the source invocation stack".into()); }
            crate::dynamic::verify(self, &class, name, implicit)?;
            return crate::backtrace_values::caller(self, &args, destination);
        }
        if let Some(step) = crate::method_value::send(
            self, &receiver, &class, name, &args, &block, &keywords, implicit, destination,
        )? {
            return Ok(step);
        }
        if implicit && matches!(name, "catch" | "throw") {
            crate::dynamic::verify(self, &class, name, true)?;
            let (tag, values) = match args.as_slice() {
                [tag @ (Value::Symbol(_) | Value::Local(_) | Value::Nil | Value::Bool(_)), values @ ..] =>
                    (tag.clone(), values),
                [] if name == "catch" => {
                    let object = Value::Class("Object".into());
                    let owner = self.world.owner(&object, &self.state)?;
                    crate::dynamic::verify(self, &owner, "new", false)?;
                    crate::dynamic::verify(self, "Object", "initialize", true)?;
                    let (tag, state) = self.state.allocate("Object", "Instance", Default::default(), vec![]);
                    self.state = state;
                    (tag, &[][..])
                }
                _ => return Err("catch/throw requires a source-known tag identity".into()),
            };
            if !keywords.is_empty() {
                return Err("catch/throw keywords".into());
            }
            if name == "throw" {
                let live = self.stack.iter().any(|frame| matches!(&frame.return_to,
                    ReturnTo::Catch(caught) if caught == &tag));
                let native = matches!(&tag, Value::Symbol(name) if crate::native_transfers::has_target(self, name));
                if values.len() > 1 {
                    return Err(crate::exceptions::wrong_arguments(args.len(), "1..2"));
                }
                if !(live || native) {
                    let inspected = crate::collection_text::known_inspection(self, &tag)?;
                    let message = self.expressions.borrow_mut().apply(crate::expr::PureOp::Concat,
                        vec![Value::text("uncaught throw "), inspected], crate::expr::Types::BYTES);
                    let fields = IndexMap::from([
                        ("message".into(), message),
                        ("tag".into(), tag),
                        ("value".into(), values.first().cloned().unwrap_or(Value::Nil)),
                    ]);
                    return Err(Failure::Ruby(crate::exceptions::new_error(self, "UncaughtThrowError", fields)));
                }
                return Ok(Step::Complete(Self::transfer(
                    "throw",
                    values.first().cloned().unwrap_or(Value::Nil),
                    tag,
                )));
            }
            let Value::Block {
                rid,
                receiver,
                incoming,
                ..
            } = &block
            else {
                return Err("catch requires a lexical block".into());
            };
            if !values.is_empty() {
                return Err("catch arity".into());
            }
            let incoming = incoming.as_ref().clone();
            return Ok(Step::Catch(
                Call {
                    rid: *rid,
                    receiver: receiver.as_ref().clone(),
                    args: vec![tag.clone()],
                    closure: block,
                    block: incoming,
                    entry: None,
                    keywords,
                    destination,
                },
                tag,
            ));
        }
        if matches!(name, "send" | "__send__" | "public_send") {
            crate::dynamic::verify(self, &class, name, implicit)?;
            let Some((selector, args)) = args.split_first() else {
                return Err(crate::exceptions::wrong_arguments(0, "1+"));
            };
            let selector = if let Value::Symbol(name) = selector {
                name.to_string()
            } else if let Some(bytes) = self.expressions.borrow().literal_bytes(selector) {
                String::from_utf8(bytes).map_err(|_| "send selector encoding")?
            } else {
                let choices = crate::branch_facts::name_choices(self, selector)
                    .ok_or("send selector needs a source-known Symbol or String")?;
                if choices.len() > 1 { return Err(Failure::Refine(choices[0].0.clone())); }
                choices[0].1.to_string()
            };
            if name == "public_send" && matches!(crate::reflection::presence(&self.world, &class, &selector)?,
                (true, visibility) if visibility != "public") {
                return crate::reflection::inaccessible(self, receiver, &class, &selector,
                    args.to_vec(), block, keywords, destination);
            }
            return self.call(
                receiver,
                &selector,
                args.to_vec(),
                block,
                name != "public_send",
                keywords,
                destination,
            );
        }
        if let Some(step) = crate::regexp::literal(self, name, &args, &block, destination)? {
            return Ok(step);
        }
        if let Some(step) =
            crate::queries::send(self, &receiver, name, &args, &block, &keywords, destination)?
        {
            return Ok(step);
        }
        if name == "__to_int" && args.is_empty() && keywords.is_empty()
            && (matches!(receiver, Value::Symbol(_) | Value::Bool(_) | Value::Nil)
                || crate::expr::types(&receiver) == Some(crate::expr::Types::BYTES))
            && !crate::reflection::presence(&self.world, &class, "to_int")?.0
        {
            crate::dynamic::verify(self, &class, name, implicit)?;
            return Err(Failure::Ruby(Value::error_with_message("TypeError",
                Value::text(&format!("{class} cannot be converted to Integer")))));
        }
        if keywords.is_empty() {
            if let Some(step) = crate::introspection::send(self, &receiver, &class, name, &args, implicit, destination)? {
                return Ok(step);
            }
        }
        if let Some(step) = crate::pattern_matching::send(self, &receiver, &class, name, &args,
            &keywords, implicit, destination)? { return Ok(step); }
        if let Some(step) = crate::conversions::send(self, &class, name, &args,
            &keywords, implicit, destination)? { return Ok(step); }
        if let Some(step) = crate::data_values::send(self, &receiver, &class, name, &args,
            &block, &keywords, implicit, destination)? { return Ok(step); }
        if let Some(step) = crate::struct_values::send(self, &receiver, &class, name, &args,
            &block, &keywords, implicit, destination)? { return Ok(step); }
        if let Some(step) = crate::class_objects::execution_send(self, &receiver, &class, name, &args,
            &block, &keywords, implicit, destination)? { return Ok(step); }
        if !keywords.is_empty() && (matches!(name, "to_enum" | "enum_for") ||
            self.state.object(&receiver).is_ok_and(|obj| obj.kind == "MethodEnumerator")) {
            return Err("bound Enumerator keyword forwarding needs represented arguments".into());
        }
        if keywords.is_empty() {
            if let Some(step) = crate::iteration::send(self, &receiver, &class, name, &args, &block, implicit, destination)? {
                return Ok(step);
            }
        }
        if self.state.object(&receiver).is_ok_and(|obj| matches!(obj.kind.as_str(), "Instance" | "MethodEnumerator"))
            || (self.state.object(&receiver).is_ok_and(|obj| obj.kind == "Range") && crate::iteration::enumerable(name))
            || (class == "Array" && name == "each_with_object")
            || (crate::iteration::hash_method(name) && matches!(&receiver, Value::Local(id)
                if self.state.heap[id].kind == "Hash" && !self.state.runtime_hashes.contains_key(id))
                && (!matches!(name, "merge!" | "update") || block != Value::Nil))
            || crate::iteration::scalar_method(&receiver, name)
            || matches!(name, "tap" | "then" | "!~" | "`" | "clamp")
        {
            if let Some((rid, entry)) = crate::reflection::core_instance_body(self, &class, name, implicit)? {
                if matches!(entry.as_str(), "Enumerable#find" | "Enumerable#detect")
                    && args.is_empty() && keywords.is_empty() && class == "Range"
                {
                    if let Some(step) = crate::ranges::find_position(self, &receiver, &block, destination)? {
                        return Ok(step);
                    }
                }
                if entry == "Set#divide" {
                    if let Value::Block { rid, strict, .. } = &block {
                        crate::dynamic::verify(self, "Proc", "arity", false)?;
                        if crate::proc_support::arity(self, *rid, *strict)? == 2 {
                            return Err(Failure::Ruby(Value::error_with_message("NotImplementedError",
                                Value::text("Set#divide with 2 arity block is not implemented."))));
                        }
                    }
                }
                if matches!(entry.as_str(), "Set#intersect?" | "Set#disjoint?") {
                    if let [other] = args.as_slice() {
                        let other_owner = self.world.owner(other, &self.state)?;
                        if !self.world.ancestors(&other_owner)?.iter().any(|owner| owner == "Set") {
                            if matches!(other, Value::Dynamic { .. } | Value::Pointer { .. }) {
                                return Err("Set comparison needs a known operand class".into());
                            }
                            return Err(Failure::Ruby(Value::error_with_message("ArgumentError", Value::text("value must be a set"))));
                        }
                    }
                }
                let block = if entry.starts_with("Enumerable#") {
                    crate::proc_support::expand_symbol_block(self, block)?
                } else {
                    block
                };
                return Ok(Step::Call(Call { rid, receiver, args, block, keywords,
                    closure: Value::Nil, entry: Some(entry), destination }));
            }
        }
        if name == "[]" && matches!(&receiver, Value::Class(target)
            if self.world.ancestors(target)?.iter().any(|owner| owner == "Set")) {
            let entry = "SingletonClass:Set#[]".to_owned();
            if let Some(rid) = self.world.snapshot["core_methods"][&entry].as_u64() {
                crate::dynamic::verify(self, &class, name, implicit)?;
                return Ok(Step::Call(Call { rid, receiver, args, block, keywords,
                    closure: Value::Nil, entry: Some(entry), destination }));
            }
        }
        if keywords.is_empty() {
            if name == "delete" && args.len() != 1 && self.state.object(&receiver).is_ok_and(|o| o.kind == "Hash") {
                crate::dynamic::verify(self, &class, name, implicit)?;
                return Err(crate::exceptions::wrong_arguments(args.len(), 1));
            }
            if let Some(step) = crate::ivar_reflection::send(
                self, &receiver, &class, name, &args, implicit, destination,
            )? { return Ok(step); }
            if let Some(step) = crate::class_objects::send(
                self, &receiver, &class, name, &args, &block, implicit, destination,
            )? {
                return Ok(step);
            }
            if let Value::Class(target) = &receiver {
                if let Some(step) = crate::namespaces::send(self, target, &class, name, &args, implicit, destination)? {
                    return Ok(step);
                }
                if let Some(step) = crate::namespaces::variable_send(self, target, &class, name, &args, implicit, destination)? {
                    return Ok(step);
                }
            }
            if let Some(step) = crate::exceptions::object_send(
                self, &receiver, &class, name, &args, implicit, destination,
            )? {
                return Ok(step);
            }
        }
        if let Value::Class(target) = &receiver {
            if found.is_none() && keywords.is_empty() {
                if let Some(step) = crate::array_core::class_send(
                    self, target, &class, name, &args, implicit, destination,
                )? {
                    return Ok(step);
                }
            }
            if matches!(name, "<" | "<=" | ">" | ">=") && args.len() == 1
                && !matches!(args[0], Value::Class(_)) && keywords.is_empty() && block == Value::Nil
            {
                crate::dynamic::verify(self, &class, name, implicit)?;
                return Err(Failure::Ruby(Value::error_with_message(
                    "TypeError", Value::text("compared with non class/module"),
                )));
            }
            // The guest has one virtual process. Never expose the build
            // process ID or depend on a Node-specific global in a Worker.
            if target.as_ref() == "Process" && name == "pid" && found.is_none()
                && args.is_empty() && keywords.is_empty() && block == Value::Nil
                && self.world.classes["Process"]["native_methods"].as_array()
                    .is_some_and(|entries| entries.iter().any(|e| e == "pid"))
            {
                crate::dynamic::verify(self, &class, name, implicit)?;
                return crate::arrays::returning(self, Value::int(1), destination)?
                    .ok_or("Process.pid continuation".into());
            }
            if target.as_ref() == "Process" && name == "clock_gettime" && found.is_none()
                && block == Value::Nil && keywords.is_empty()
            {
                return crate::process_clock::read(self, &class, &args, implicit, destination);
            }
            if target.as_ref() == "Fiber" && name == "current" && found.is_none()
                && args.is_empty() && block == Value::Nil && keywords.is_empty()
            {
                return crate::current_fiber::current(self, &class, implicit, destination);
            }
            let copied_layout = crate::class_copy::native_origin(&self.world, target);
            if name == "[]" && copied_layout == Some("Array") {
                if !keywords.is_empty() { return Err("copied Array constructor needs positional arguments".into()); }
                crate::dynamic::verify(self, "SingletonClass:Array", name, implicit)?;
                let (value, state) = self.state.allocate(target, "Array", IndexMap::new(), args);
                self.state = state;
                return crate::arrays::returning(self, value, destination)?
                    .ok_or("copied Array constructor continuation".into());
            }
            if name == "[]"
                && (copied_layout == Some("Hash") || self.world.ancestors(target)?.iter().any(|ancestor| ancestor == "Hash"))
            {
                let mut positional = args;
                if !keywords.is_empty() {
                    let count = keywords.len();
                    positional.push(crate::hash_constructor::build(self, "Hash", keywords, count)?);
                }
                return crate::hash_constructor::brackets(
                    self, target, &class, &positional, &block, implicit, destination,
                );
            }
            if matches!(name, "new" | "allocate") && found.is_none() {
                if let Some(c) = &mut self.contracts {
                    c.intrinsic(&mut self.world, &class, name, implicit)?;
                }
                if name == "new" && self.world.ancestors(target)?.iter().any(|owner| owner == "Proc") {
                    return crate::proc_support::construct(self, target, &args, &block, &keywords, destination);
                }
                return self.construct(target, name, args, block, keywords, destination);
            }
        }
        if block == Value::Nil {
            if let Some(step) = crate::binary_codecs::send(
                self, &receiver, &class, name, &args, &keywords, implicit, destination,
            )? {
                return Ok(step);
            }
        }
        // These Hash operations accept positional hashes. Keep real keyword
        // arguments through Ruby method lookup, including subclass overrides.
        let mut keywords = keywords;
        if !keywords.is_empty() && matches!(name, "merge" | "merge!" | "update" | "replace")
            && (class == "Hash" || self.state.object(&receiver).is_ok_and(|o| o.kind == "Hash"))
        {
            let count = keywords.len();
            args.push(crate::hash_constructor::build(self, "Hash", std::mem::take(&mut keywords), count)?);
        }
        if class == "String" && matches!(name, "lines" | "each_line") {
            if let Some(step) = crate::string_lines::send(
                self, &receiver, name, &args, &keywords, &block, implicit, destination,
            )? {
                return Ok(step);
            }
        }
        if !keywords.is_empty() {
            if class == "String" && matches!(name, "lines" | "each_line") {
                if let Some((rid, entry)) = crate::reflection::core_extension_body(self, &class, name, implicit)? {
                    return Ok(Step::Call(Call {
                        rid, receiver, args, closure: Value::Nil, block,
                        entry: Some(entry), keywords, destination,
                    }));
                }
            }
            if found.is_none() && matches!(receiver, Value::Local(_) | Value::Saved(_))
                && !crate::reflection::presence(&self.world, &class, name)?.0
                && self.world.lookup(&class, "method_missing", true, true, true, None)?.is_some()
            {
                return crate::reflection::invoke_missing(self, receiver, &class, name, args, block, keywords, destination);
            }
            return Err("intrinsic keywords not migrated".into());
        }
        if name == "loop" && args.is_empty() && matches!(block, Value::Block { .. }) {
            crate::dynamic::verify(self, &class, name, implicit)?;
            let rid = self.world.snapshot["core_methods"]["Kernel#loop"].as_u64()
                .ok_or("missing canonical Kernel loop body")?;
            return Ok(Step::Call(Call {
                rid, receiver, args, closure: Value::Nil, block,
                entry: Some("Kernel#loop".into()), keywords, destination,
            }));
        }
        if matches!(receiver, Value::Local(_)) {
            if let Some(step) = crate::hash_keys::send(
                self, &receiver, &class, name, &args, &block, implicit, destination,
            )? {
                return Ok(step);
            }
            if matches!(name, "initialize" | "default" | "default=" | "default_proc" | "default_proc=" | "[]") {
                if let Some(step) = crate::hash_defaults::send(
                    self, &receiver, &class, name, &args, &block, implicit, destination,
                )? {
                    return Ok(step);
                }
            }
            if let Some(step) = crate::hash_selection::send(
                self, &receiver, &class, name, &args, &block, implicit, destination,
            )? {
                return Ok(step);
            }
            if block == Value::Nil {
                if let Some(step) = crate::hash_api::local(
                    self, &receiver, &class, name, &args, implicit, destination,
                )? {
                    return Ok(step);
                }
            }
        }
        if let Some(step) = crate::collection_hash::send(
            self, &receiver, &class, name, &args, implicit, destination,
        )? {
            return Ok(step);
        }
        if class == "Range" {
            if let Some(step) = crate::ranges::send(self, &receiver, name, &args, &block, implicit, destination)? {
                return Ok(step);
            }
        }
        let dynamic_hash_delete = matches!(name, "delete" | "__delete") && block == Value::Nil && matches!(args.as_slice(),
            [Value::Dynamic { types: crate::expr::Types::BYTES | crate::expr::Types::OPTIONAL_BYTES, .. }]);
        if name == "fetch" || name == "delete" && block != Value::Nil || dynamic_hash_delete {
            if let Some(step) = crate::collection_fetch::local(
                self, &receiver, &class, name, &args, &block, implicit, destination,
            )? {
                return Ok(step);
            }
        }
        if matches!(name, "merge" | "merge!" | "update")
            && matches!(&receiver, Value::Local(id) if self.state.heap[id].kind == "Hash"
                && (block == Value::Nil || !self.state.runtime_hashes.contains_key(id)))
        {
            return crate::runtime_hashes::merge_body(self, &receiver, &class, name, &args, &block, implicit, destination);
        }
        if name == "__merge"
            && block == Value::Nil
            && matches!(&receiver, Value::Local(id) if self.state.heap[id].kind == "Hash")
        {
            crate::dynamic::verify(self, &class, name, implicit)?;
            if args.is_empty() { return Err(crate::exceptions::wrong_arguments(0, "1+")); }
            if let Some(step) = crate::runtime_hashes::merge(self, &receiver, &args, destination)? {
                return Ok(step);
            }
            crate::dynamic::merge_hash_pairs(self, &receiver, &args)?;
            self.reload()?;
            let caller = self.stack.last_mut().ok_or("Hash merge continuation")?;
            caller.registers[destination] = receiver;
            caller.pc += 1;
            return Ok(Step::Continue);
        }
        if class == "Array" {
            if let Some(step) = crate::array_symbol::send(
                self, &receiver, name, &args, &block, implicit, destination,
            )? {
                return Ok(step);
            }
        }
        if (matches!(&receiver, Value::Local(id) if self.state.heap[id].kind == "Array")
                && matches!(name, "each" | "reverse_each" | "map!" | "collect!")
            || matches!(&receiver, Value::Local(id)
                if matches!(self.state.heap[id].kind.as_str(), "Array" | "Hash" | "Range"))
                && matches!(
                    name,
                    "all?" | "any?" | "map" | "collect" | "select" | "reject" | "find" | "detect"
                ))
            && args.is_empty()
            && matches!(&receiver, Value::Local(id) if !self.state.runtime_arrays.contains_key(id))
            && (matches!(&block, Value::Block { .. })
                || matches!(name, "map" | "collect" | "map!" | "collect!")
                    && (matches!(&block, Value::Symbol(_))
                        || self.world.owner(&block, &self.state).as_deref() == Ok("Method"))
                || name == "any?"
                    && block == Value::Nil
                    && matches!(&receiver, Value::Local(id) if self.state.heap[id].kind == "Hash"))
        {
            if self.world.owner(&block, &self.state).as_deref() == Ok("Method") {
                crate::dynamic::verify(self, "Method", "to_proc", false)?;
            }
            crate::dynamic::verify(self, &class, name, implicit)?;
            let (rid, key) = self
                .world
                .ancestors(&class)?
                .iter()
                .find_map(|owner| {
                    let entry = format!("{owner}#{name}");
                    self.world.snapshot["core_methods"][&entry]
                        .as_u64()
                        .map(|rid| (rid, entry))
                })
                .ok_or("missing canonical collection iterator body")?;
            return Ok(Step::Call(Call {
                rid,
                receiver,
                args,
                closure: Value::Nil,
                block,
                entry: Some(key),
                keywords,
                destination,
            }));
        }
        if matches!(name, "reduce" | "inject")
            && matches!(&receiver, Value::Local(id)
                if self.state.heap[id].kind == "Array" && !self.state.runtime_arrays.contains_key(id))
            && ((block == Value::Nil && matches!(args.as_slice(), [_, Value::Symbol(_)]))
                || (matches!(block, Value::Block { .. }) && args.len() == 1))
        {
            crate::dynamic::verify(self, &class, name, implicit)?;
            let entry = format!("Enumerable#{name}");
            let rid = self.world.snapshot["core_methods"][&entry]
                .as_u64()
                .ok_or("missing canonical Enumerable reduce body")?;
            return Ok(Step::Call(Call {
                rid,
                receiver,
                args,
                closure: Value::Nil,
                block,
                entry: Some(entry),
                keywords,
                destination,
            }));
        }
        if matches!(name, "each" | "each_pair" | "each_key" | "each_value")
            && args.is_empty()
            && matches!(&block, Value::Block { .. })
            && matches!(&receiver, Value::Local(id) if self.state.heap[id].kind == "Hash"
                && !self.state.runtime_hashes.contains_key(id))
        {
            return self.ordered_hash_each(receiver, &class, name, block, implicit, destination);
        }
        if name == "respond_to?" && keywords.is_empty() {
            crate::dynamic::verify(self, &class, name, implicit)?;
            return crate::reflection::respond_to(self, &receiver, &class, &args, destination);
        }
        if found.is_none() {
            if let Some(call) =
                crate::host::prepare(self, &receiver, name, &args, implicit, &block, destination)?
            {
                return Ok(Step::Host(call));
            }
        }

        if let ("==" | "!=" | "eql?", [other], Value::Nil, true) =
            (name, args.as_slice(), &block, keywords.is_empty())
        {
            if let Some(equal) = crate::collection_equality::residual_array(
                self, &receiver, other, name, implicit,
            )? {
                return crate::arrays::returning(self, equal, destination)?
                    .ok_or("Array equality continuation missing".into());
            }
        }
        if receiver == Value::Nil && name == "!" && args.is_empty() && keywords.is_empty() {
            crate::dynamic::verify(self, &class, name, implicit)?;
            return crate::arrays::returning(self, Value::Bool(true), destination)?
                .ok_or("nil truth continuation".into());
        }
        if let ("+", "Array" | "String", [right]) = (name, class.as_str(), args.as_slice()) {
            let conversion = if class == "Array" { "to_ary" } else { "to_str" };
            if crate::expr::types(right) == Some(crate::expr::Types::INT)
                && !crate::reflection::presence(&self.world, "Integer", conversion)?.0
            {
                crate::dynamic::verify(self, &class, name, implicit)?;
                return Err(Failure::Ruby(Value::error_with_message("TypeError",
                    Value::text(&format!("no implicit conversion of Integer into {class}")))));
            }
        }
        if (matches!(receiver, Value::Nil | Value::Bool(_)) || matches!(receiver, Value::Dynamic {
            types: crate::expr::Types::ARRAY | crate::expr::Types::HASH
                | crate::expr::Types::QUERY_PARAMS | crate::expr::Types::INDIFFERENT_HASH, ..
        }))
            && found.is_none()
            && !crate::reflection::presence(&self.world, &class, name)?.0
        {
            return crate::reflection::missing(self, receiver, &class, name, args, block, keywords, destination);
        }
        if block == Value::Nil && keywords.is_empty() {
            if let ("to_i", [base @ Value::Integer(_)]) = (name, args.as_slice()) {
                if crate::expr::types(&receiver) == Some(crate::expr::Types::BYTES)
                    && self.expressions.borrow().literal_bytes(&receiver).is_none()
                {
                    if let Ok(radix @ (0 | 2..=36)) = base.small() {
                        crate::dynamic::verify(self, "String", name, implicit)?;
                        crate::dynamic::verify(self, "Integer", "__to_int", false)?;
                        if let Some(step) = crate::conversions::parse_integer(self, receiver.clone(), radix as i8, false, destination)? {
                            return Ok(step);
                        }
                    }
                }
            }
            if name == "to_i" && args.is_empty() {
                if let Some(step) = crate::numeric::snapshot_decimal(
                    self, &receiver, implicit, destination,
                )? {
                    return Ok(step);
                }
            }
            if name == "getbyte" && class == "String" {
                return crate::core_bytes::send(self, receiver, args, implicit, destination);
            }
            if let ("replace", [source]) = (name, args.as_slice()) {
                if let Some(call) =
                    crate::string_replace::coercion(self, &receiver, source, implicit, destination)?
                {
                    return Ok(Step::Call(call));
                }
            }
            if let Some(step) = crate::regexp::backref(self, &class, name, &args, implicit, destination)? {
                return Ok(step);
            }
            if let Some(step) = crate::decimal_integer::send(
                self, &receiver, &class, name, &args, implicit, destination,
            )? {
                return Ok(step);
            }
        }
        if block == Value::Nil && keywords.is_empty() {
            if let Some(step) = crate::collection_ports::send(
                self, &class, &receiver, name, &args, implicit, destination,
            )? {
                return Ok(step);
            }
        }
        if let Some(step) =
            crate::arrays::send(self, &receiver, name, &args, &block, implicit, destination)?
        {
            return Ok(step);
        }
        if let Some(step) = crate::array_core::send(
            self, &receiver, &class, name, &args, &block, implicit, destination,
        )? {
            return Ok(step);
        }
        if block == Value::Nil {
            if let Some(step) = crate::collection_text::send(
                self, &receiver, &class, name, &args, implicit, destination,
            )? {
                return Ok(step);
            }
        }
        if keywords.is_empty() && class == "MatchData" {
            if let Some(step) = crate::regexp::match_capture(
                self,
                &receiver,
                name,
                &args,
                &block,
                implicit,
                destination,
            )? {
                return Ok(step);
            }
        }
        if class == "Regexp" && name == "options" && block == Value::Nil && args.is_empty() && keywords.is_empty() {
            if let Some(step) = crate::regexp::syntax_options(self, &receiver, implicit, destination)? {
                return Ok(step);
            }
        }
        let string_regexp = class == "String"
            && matches!(name, "[]" | "slice" | "=~" | "match" | "match?")
            && matches!(args.first(), Some(Value::Local(_) | Value::Saved(_)))
            && self.world.owner(&args[0], &self.state)? == "Regexp";
        // String#=~ forwards to the pattern. An intervening Ruby activation
        // would capture the new backreference instead of updating the caller.
        if class == "String" && name == "=~" && args.len() == 1 && keywords.is_empty()
            && (string_regexp || args[0] == Value::Nil)
        {
            crate::dynamic::verify(self, "String", name, implicit)?;
            return self.call(args[0].clone(), name, vec![receiver], Value::Nil, false, keywords, destination);
        }
        if string_regexp
            || matches!(
                (class.as_str(), name),
                ("SingletonClass:Regexp", "compile" | "union") | (
                    "Regexp",
                    "match"
                        | "match?"
                        | "__search"
                        | "=~"
                        | "==="
                        | "named_captures"
                        | "to_s" | "source" | "options"
                        | "__host_metadata"
                ) | (
                    "MatchData",
                    "[]" | "__group"
                        | "__pre_match" | "__post_match" | "__last_group"
                        | "pre_match" | "post_match"
                        | "offset"
                        | "byteoffset"
                        | "begin"
                        | "end"
                        | "size"
                        | "length"
                        | "captures"
                        | "regexp"
                        | "string"
                )
            )
        {
            crate::dynamic::verify(self, &class, name, implicit)?;
            let entry = format!("{class}#{name}");
            let rid = self.world.snapshot["core_methods"][&entry]
                .as_u64()
                .ok_or("missing canonical regexp method")?;
            return Ok(Step::Call(Call {
                rid,
                receiver,
                args,
                closure: Value::Nil,
                block,
                entry: Some(entry),
                keywords,
                destination,
            }));
        }
        if keywords.is_empty() && block == Value::Nil {
            if let Some(step) = crate::regexp::escape(self, &receiver, name, &args, implicit, destination)? {
                return Ok(step);
            }
            if let Some(step) =
                crate::constant_names::send(self, &receiver, name, &args, implicit, destination)?
            {
                return Ok(step);
            }
            if class == "String"
                && matches!(name, "count" | "delete" | "delete!" | "squeeze" | "squeeze!"
                | "tr" | "tr!" | "tr_s" | "tr_s!")
                && self.expressions.borrow().literal_content(&receiver).is_some()
                && args.iter().all(|arg| self.expressions.borrow().literal_content(arg).is_some())
            {
                let entry = format!("String#{name}");
                let rid = self.world.snapshot["core_methods"][&entry].as_u64()
                    .ok_or("missing String set method")?;
                if let Some(contracts) = self.contracts.as_mut() {
                    if contracts.source_entry(&self.world, rid, &entry).is_err() {
                        contracts.source_variant(&self.world, rid, &entry)?;
                    }
                }
                return Ok(Step::Call(Call {
                    rid, receiver, args, closure: Value::Nil, block, entry: Some(entry),
                    keywords, destination,
                }));
            }
            if let Some(step) =
                crate::string_ascii::send(self, &receiver, name, &args, implicit, destination)?
            {
                return Ok(step);
            }
            if let Some((rid, entry)) =
                crate::decimal_format::format_entry(self, &class, name, &receiver, &args, implicit)?
            {
                return Ok(Step::Call(Call {
                    rid,
                    receiver,
                    args,
                    closure: Value::Nil,
                    block,
                    entry: Some(entry.into()),
                    keywords,
                    destination,
                }));
            }
            if name == "__vm_format_field" {
                if let Some(step) =
                    crate::decimal_format::send(self, &class, &args, implicit, destination)?
                {
                    return Ok(step);
                }
            }
            if let ("Integer", [value]) = (name, args.as_slice()) {
                if let Some(step) =
                    crate::decimal_format::integer_argument(self, &class, value, implicit, destination)?
                {
                    return Ok(step);
                }
            }
        }
        if let ("+", [right]) = (name, args.as_slice()) {
            if let Some(step) =
                crate::string_composition::add(self, &receiver, right, implicit, destination)?
            {
                return Ok(step);
            }
        }
        if block == Value::Nil && keywords.is_empty() {
            if let Some(step) = crate::string_mutability::send(
                self, &receiver, name, &args, implicit, destination,
            )? {
                return Ok(step);
            }
        }
        if class == "String" && keywords.is_empty() {
            let source_string = self.expressions.borrow().literal_content(&receiver).is_some();
            if name == "rpartition" && block == Value::Nil {
                if let Some(step) = crate::character_strings::rpartition(self, &receiver, &args, implicit, destination)? {
                    return Ok(step);
                }
            }
            if source_string && block == Value::Nil {
                if matches!(name, "concat" | "<<" | "start_with?" | "end_with?")
                    && !matches!(args.as_slice(), [arg] if crate::expr::types(arg) == Some(crate::expr::Types::BYTES))
                {
                    if let Some((rid, entry)) = crate::reflection::core_extension_body(self, &class, name, implicit)? {
                        return Ok(Step::Call(Call {
                            rid, receiver, args, closure: Value::Nil, block, entry: Some(entry),
                            keywords, destination,
                        }));
                    }
                }
            }
            if name == "each_line"
                && matches!(block, Value::Block { .. })
                && source_string
            {
                let entry = "String#each_line";
                crate::dynamic::verify(self, "String", name, implicit)?;
                let rid = self.world.snapshot["core_methods"][entry].as_u64()
                    .ok_or("missing canonical String iterator")?;
                return Ok(Step::Call(Call {
                    rid, receiver, args, closure: Value::Nil, block, entry: Some(entry.into()),
                    keywords, destination,
                }));
            }
            if let Some(step) = crate::string_units::send(
                self, &receiver, name, &args, &block, implicit, destination,
            )? {
                return Ok(step);
            }
        }
        if class == "String" && block == Value::Nil && keywords.is_empty() {
            if let Some(step) = crate::string_edits::send(
                self, &receiver, name, &args, implicit, destination,
            )? {
                return Ok(step);
            }
            if let Some(step) = crate::string_replace::send(
                self, &receiver, name, &args, implicit, destination,
            )? {
                return Ok(step);
            }
            if name == "*" {
                if let Some(step) = crate::string_repeat::send(
                    self, &receiver, &args, implicit, destination,
                )? {
                    return Ok(step);
                }
            }
            if let Some(step) = crate::string_web::delete_edge(
                self, &receiver, name, &args, implicit, destination,
            )? {
                return Ok(step);
            }
            if let Some(step) = crate::string_transforms::send(
                self, &receiver, name, &args, implicit, destination,
            )? {
                return Ok(step);
            }
            if let ("force_encoding", [target]) = (name, args.as_slice()) {
                if let Some(step) = crate::string_encoding::scoped_slice(
                    self, &receiver, target, implicit, destination,
                )? {
                    return Ok(step);
                }
                if let Some(call) = crate::string_encoding::named_retag(
                    self, &receiver, target, implicit, destination,
                )? {
                    return Ok(Step::Call(call));
                }
            }
            if name == "__to_str" && args.is_empty() {
                let entry = "String#__to_str";
                if let Some(rid) = self.world.snapshot["core_methods"][entry].as_u64() {
                    crate::dynamic::verify(self, "String", name, implicit)?;
                    return Ok(Step::Call(Call {
                        rid, receiver, args, closure: Value::Nil, block,
                        entry: Some(entry.into()), keywords, destination,
                    }));
                }
            }
        }
        if name == "__to_str" && class != "String" && args.is_empty() && block == Value::Nil
            && crate::expr::types(&receiver).is_none_or(|types| !types.contains(crate::expr::Types::BYTES))
            && !crate::reflection::presence(&self.world, &class, "to_str")?.0
        {
            crate::dynamic::verify(self, &class, name, implicit)?;
            return Err(Failure::Ruby(Value::error("TypeError")));
        }
        if let ("encode" | "encode!" | "force_encoding", [target], Value::Nil, []) =
            (name, args.as_slice(), &block, keywords.as_slice())
        {
            if let Some(step) = crate::string_encoding::convert(
                self, &receiver, target, name, implicit, destination,
            )? {
                return Ok(step);
            }
        }
        if matches!(name, "ljust" | "rjust") {
            if let Some(step) =
                crate::string_padding::send(self, &receiver, name, &args, implicit, destination)?
            {
                return Ok(step);
            }
        }
        if let ("<=>" | "casecmp" | "casecmp?" | "<" | "<=" | ">" | ">=", [right]) = (name, args.as_slice()) {
            if let Some(value) =
                crate::byte_comparisons::send(self, &receiver, name, right, implicit)?
            {
                return crate::arrays::returning(self, value, destination)?
                    .ok_or("comparison continuation".into());
            }
        }
        if class == "Integer" {
            let step = if block == Value::Nil {
                crate::integer_limits::send(self, &receiver, name, &args, implicit, destination)?
            } else {
                crate::integer_limits::iterate(self, &receiver, name, &args, &block, implicit, destination)?
            };
            if let Some(step) = step {
                return Ok(step);
            }
        }
        if name == "encoding" && args.is_empty() {
            if let Some(step) =
                crate::string_encoding::observe_runtime(self, &receiver, implicit, destination)?
            {
                return Ok(step);
            }
        }
        if matches!(name, "dup" | "clone") && keywords.is_empty() {
            if let Some(step) = crate::object_copy::duplicate(
                self, &receiver, &class, name, &args, implicit, destination,
            )? {
                return Ok(step);
            }
        }
        if name == "!=" && args.len() == 1 && keywords.is_empty() && block == Value::Nil
            && (matches!(receiver, Value::Nil | Value::Saved(_))
                || self.state.object(&receiver).is_ok_and(|object| object.kind == "Instance"))
        {
            crate::dynamic::verify(self, &class, name, implicit)?;
            return match self.call(receiver, "==", args, Value::Nil, false, vec![], destination)? {
                Step::Call(call) => Ok(Step::Negate(call)),
                Step::Continue => {
                    let value = self.stack.last().ok_or("inequality continuation missing")?
                        .registers[destination].clone();
                    let negated = self.negate(value);
                    self.stack.last_mut().unwrap().registers[destination] = negated;
                    Ok(Step::Continue)
                }
                step @ Step::Complete(Completion::Raise(_)) => Ok(step),
                _ => Err("inequality needs an analyzed equality result".into()),
            };
        }
        if receiver == Value::Environment {
            if name == "fetch" {
                return crate::request_environment::fetch(self, &args, &block, implicit, destination);
            }
            if let Some(step) = crate::request_environment::send_cell(self, name, &args, implicit, destination)? {
                return Ok(step);
            }
        }
        let core = match (class.as_str(), name) {
            ("String", "gsub") if !matches!(block, Value::Block { .. }) || args.len() != 1
                || self.world.owner(&args[0], &self.state).as_deref() != Ok("Regexp") => None,
            ("String", "__string_sub") if !implicit
                || self.stack.last().and_then(|f| f.entry.as_deref()) != Some("String#gsub") => None,
            _ => crate::reflection::core_extension_body(self, &class, name, implicit)?,
        };
        if let Some((rid, entry)) = core {
            if entry == "String#gsub" {
                crate::regexp::verify_table_substitution(self, name, implicit)?;
            }
            if matches!(entry.as_str(), "String#scan" | "String#gsub") {
                // The core loop has its own lexical match state. Do not let
                // the caller observe a stale match through $~ or $1.
                crate::regexp::mark_backref(self)?;
            }
            return Ok(Step::Call(Call {
                rid, receiver, args, closure: Value::Nil, block,
                entry: Some(entry), keywords, destination,
            }));
        }
        if let ("+", [right], Value::Nil, []) = (name, args.as_slice(), &block, keywords.as_slice()) {
            if crate::expr::types(&receiver) == Some(crate::expr::Types::BYTES)
                && crate::expr::types(right) == Some(crate::expr::Types::BYTES)
                && !crate::branch_facts::compatible_strings(self, &receiver, right)
            {
                crate::dynamic::verify(self, "String", name, implicit)?;
                return Ok(crate::string_join::checked_concat(
                    &mut self.expressions.borrow_mut(), receiver, right.clone(), destination,
                ));
            }
        }
        match crate::dynamic::send(self, &receiver, name, &args, implicit) {
            Ok(Some(result)) => {
                return crate::arrays::returning(self, result, destination)?
                    .ok_or("missing dynamic continuation".into());
            }
            Ok(None) => {}
            // A joined textual value can still select different Ruby
            // methods. Split only when the combined operation failed,
            // then dispatch normally (including method_missing) per arm.
            Err(Failure::Refusal(_)) if matches!(&receiver, Value::Dynamic { types, .. }
                if *types == crate::expr::Types::BYTES.union(crate::expr::Types::SYMBOL)) =>
            {
                return Ok(crate::runtime_hashes::refine_as(self, &receiver, crate::expr::Types::SYMBOL));
            }
            Err(Failure::Refusal(_))
                if found.is_none()
                    && (matches!(&receiver, Value::Local(_) | Value::Saved(_))
                        || matches!(&receiver, Value::Dynamic {
                            types: crate::expr::Types::BYTES | crate::expr::Types::INT | crate::expr::Types::SYMBOL, ..
                        }))
                    && !crate::reflection::presence(&self.world, &class, name)?.0 =>
            {
                return crate::reflection::missing(self, receiver, &class, name, args, block, keywords, destination);
            }
            Err(error) => return Err(error),
        }
        // A missing selector on a BasicObject proxy has no Object intrinsic
        // to validate. Let the proxy forward the original block and arguments.
        if found.is_none() && matches!(receiver, Value::Local(_) | Value::Saved(_))
            && self.world.ancestor_chain(&class)?.last().is_some_and(|root| root == "BasicObject")
            && !crate::reflection::presence(&self.world, &class, name)?.0
        {
            return crate::reflection::invoke_missing(self, receiver, &class, name, args, block, keywords, destination);
        }
        if let Some(contracts) = &mut self.contracts {
            contracts.intrinsic(&mut self.world, &class, name, implicit)?;
            if class == "Integer" && name == "===" && matches!(receiver, Value::Integer(_)) {
                contracts.intrinsic(&mut self.world, "Integer", "==", false)?;
            }
        }
        match builtins::send(&receiver, name, &args, &self.state) {
            Ok((mut v, s)) => {
                if self.fresh_strings && matches!(v, Value::Bytes(_)) {
                    v = self.expressions.borrow_mut().fresh_copy(v);
                }
                self.state = s;
                self.reload()?;
                let a = self.stack.last_mut().unwrap();
                a.registers[destination] = v;
                a.pc += 1;
                Ok(Step::Continue)
            }
            Err(Failure::Refusal(_)) if found.is_some() => {
                let (rid, closure, key) = found.unwrap();
                let closure = self.saved_closure(&closure, rid, &receiver, true)?;
                Ok(Step::Call(Call {
                    rid,
                    receiver,
                    args,
                    closure,
                    block,
                    entry: Some(key),
                    keywords,
                    destination,
                }))
            }
            Err(Failure::Refusal(_))
                if found.is_none()
                    && !crate::reflection::presence(&self.world, &class, name)?.0 =>
            {
                crate::reflection::missing(self, receiver, &class, name, args, block, keywords, destination)
            }
            Err(e) => Err(e),
        }
    }
    fn transfer(kind: &str, value: Value, target: Value) -> Completion {
        Completion::Control(Value::Transfer {
            kind: kind.into(),
            value: Box::new(value),
            target: Box::new(target),
        })
    }
    fn negate(&self, value: Value) -> Value {
        let test = crate::symbolic::condition(self, &value, false);
        self.expressions.borrow_mut().apply(crate::expr::PureOp::Not, vec![test], crate::expr::Types::BOOL)
    }

    fn raw_ivar(
        world: &World,
        state: &State,
        receiver: &Value,
        key: &str,
    ) -> Result<Value, String> {
        crate::struct_values::check_capture_field(world, receiver, key)?;
        if state.forbidden_saved_reads.forbids_ivar(receiver, key) {
            return Err("recursive saved-object read needs an argument or state contract".into());
        }
        if let Some(value) = state
            .world_ivars
            .get(receiver)
            .and_then(|fields| fields.get(key))
        {
            return Ok(value.clone());
        }
        match receiver {
            Value::Class(name) => world
                .decode(&world.classes.get(name.as_ref()).ok_or("class receiver")?["ivars"][key]),
            Value::Saved(id) => {
                world.decode(&world.objects.get(id).ok_or("saved receiver")?["ivars"][key])
            }
            _ => Ok(state
                .object(receiver)?
                .ivars
                .get(key)
                .cloned()
                .unwrap_or(Value::Nil)),
        }
    }
    fn projected_field(
        frame: Option<&crate::recursive_methods::Frame>, receiver: &Value, key: &str, write: bool,
    ) -> Result<(), Failure> {
        if let Some((formal, projection)) = frame.and_then(|frame| frame.projection.as_ref()) {
            if formal.is_root(receiver) && projection.graph.saved.as_ref().is_some_and(|f| f.temporary(key) || !write && f.covers(key)) {
                return Ok(());
            }
            if write && projection.field.as_deref() == Some(key) && formal.is_root(receiver) {
                return Ok(());
            }
            formal.check(receiver, key, write)?;
        }
        Ok(())
    }

    fn projected_read(
        world: &World, state: &State, frame: Option<&crate::recursive_methods::Frame>,
        capture: Option<&Rc<RefCell<crate::projection_reads::Capture>>>, receiver: &Value, key: &str,
    ) -> Result<Value, Failure> {
        if let Some((formal, projection)) = frame.and_then(|f| f.projection.as_ref()) {
            if let Some(saved) = projection.graph.saved.as_ref().filter(|_| formal.is_root(receiver)) {
                saved.check(formal, state, receiver, key)?;
            }
        }
        let receiver = crate::exceptions::storage(receiver);
        Self::projected_field(frame, receiver, key, false)?;
        let value = Self::raw_ivar(world, state, receiver, key)?;
        if matches!(&value, Value::Record(kind, _) if kind.as_ref() == crate::host_each::UNREADABLE_FIELD) {
            return Err(format!("iterator field {key} is read before it is overwritten").into());
        }
        if let Some(capture) = capture {
            capture.borrow_mut().observe(receiver, key, &value, false);
        }
        Ok(value)
    }

    pub(crate) fn check_projected_field(&self, receiver: &Value, key: &str, write: bool) -> Result<(), Failure> {
        if let Some((formal, projection)) = self.native_frame.as_ref().and_then(|f| f.projection.as_ref()) {
            if let Some(saved) = projection.graph.saved.as_ref().filter(|_| formal.is_root(receiver)) {
                if write { saved.check_write(&self.state, receiver, key)?; }
                else { saved.check(formal, &self.state, receiver, key)?; }
            }
        }
        Self::projected_field(self.native_frame.as_ref(), receiver, key, write)
    }

    fn check_projected_store(&self, receiver: &Value, key: &str, value: &Value) -> Result<(), Failure> {
        if let Some((native, (formal, projection))) = self.native_frame.as_ref()
            .and_then(|f| f.projection.as_ref().map(|pair| (f, pair))) {
            if formal.is_root(receiver) && !self.state.frozen.contains(&receiver.local()?) {
                if let Some(saved) = &projection.graph.saved {
                    if self.state.object(receiver)?.ivars.get(key) == Some(value)
                        || saved.permits_rebinding(self, formal, key, value, native.first_local)
                    { return Ok(()); }
                }
            }
        }
        match self.check_projected_field(receiver, key, true) {
            Err(Failure::NeedProjection(mut demand)) if self.native_frame.as_ref().is_some_and(|frame| frame.environment) => {
                demand.domain = crate::request_environment::collection_store_domain(self, value);
                Err(Failure::NeedProjection(demand))
            }
            result => result,
        }
    }

    pub(crate) fn read_ivar(&self, receiver: &Value, key: &str) -> Result<Value, Failure> {
        let value = self.ivar_binding(receiver, key)?;
        if crate::request_environment::shared(&value).is_some() {
            return Err("shared instance field needs a source read".into());
        }
        crate::ivar_decimal::read(self, crate::instance_projection::slot_value(&value).clone())
    }

    pub(crate) fn ivar_binding(&self, receiver: &Value, key: &str) -> Result<Value, Failure> {
        let binding = Self::projected_read(&self.world, &self.state, self.native_frame.as_ref(),
            self.projection_capture.as_ref(), receiver, key)?;
        crate::branch_census::observe(self, receiver, key, &binding);
        crate::observed_shapes::read(self, receiver, key, &binding);
        Ok(binding)
    }

    pub(crate) fn local_ivar_presence(&self, receiver: &Value, key: &str) -> Result<Value, Failure> {
        let object = self.state.object(receiver)?;
        if !matches!(object.kind.as_str(), "Struct" | "Instance") {
            return Err("ivar existence needs an ordinary instance shape".into());
        }
        if let Some(capture) = &self.projection_capture {
            capture.borrow_mut().observe(receiver, key, &Value::Nil, false);
        }
        Ok(object.ivars.get(key).map_or(Value::Bool(false), crate::instance_projection::slot_presence))
    }

    pub(crate) fn construct(
        &mut self, target: &str, name: &str, args: Vec<Value>, block: Value,
        keywords: Vec<(Value, Value)>, destination: usize,
    ) -> Result<Step, Failure> {
        let target = target.to_string();
        let meta = self.world.classes.get(&target).ok_or("constructor class")?;
        if !meta["singleton_of"].is_null() || self.world.request_singletons.contains_key(&target) {
            return Err(Failure::Ruby(Value::error_with_message("TypeError", Value::text("can't create instance of singleton class"))));
        }
        if meta["module"] == true {
            return Err(Failure::Ruby(Value::error("NoMethodError")));
        }
        if target == "Monitor" && name == "new" && meta["monitor_core"] == "reentrant-lock-v1" {
            if meta["builtin"] != true || meta["super"].as_u64().and_then(|id| self.world.names.get(&id))
                .is_none_or(|name| name != "Object")
                || !meta["native_methods"].as_array().is_some_and(|methods|
                    ["initialize", "enter", "exit", "synchronize"].iter()
                        .all(|selector| methods.iter().any(|method| method.as_str() == Some(*selector))))
            {
                return Err("Monitor constructor layout changed".into());
            }
            if !args.is_empty() || !keywords.is_empty() || block != Value::Nil {
                return Err(Failure::Ruby(Value::error("ArgumentError")));
            }
            let (value, state) = self.state.allocate(&target, "OpaqueMonitor", Default::default(), vec![]);
            self.state = state;
            return crate::arrays::returning(self, value, destination)?
                .ok_or("Monitor constructor continuation".into());
        }
        let native = crate::class_copy::native_origin(&self.world, &target).map(str::to_owned);
        let ancestry = self.world.ancestors(&target)?;
        if native.is_none() && ancestry.iter().any(|parent|
            crate::class_copy::native_origin(&self.world, parent).is_some())
        {
            return Err("subclass of a copied native class needs its allocator".into());
        }
        let kind = if let Some(native) = &native {
            native.as_str()
        } else if ancestry.iter().any(|name| name == "Hash") {
            "Hash"
        } else if ancestry.iter().any(|name| name == "Array") {
            "Array"
        } else if ancestry.iter().any(|name| name == "Struct") {
            "Struct"
        } else if ancestry.iter().any(|owner| owner == "StringScanner"
            && self.world.classes[owner]["host_initialization_api"] == "strscan")
        {
            "StringScanner"
        } else if target == "Range" {
            "Range"
        } else if target == "String" && name == "new" && keywords.is_empty() {
            crate::dynamic::verify(self, "String", "initialize", true)?;
            let value = crate::class_copy::string_storage(self, &args)?;
            return crate::arrays::returning(self, value, destination)?
                .ok_or("String constructor continuation".into());
        } else {
            "Instance"
        };
        crate::saved_instance::plain_layout(&self.world, &target, kind)?;
        if name == "allocate" && (!args.is_empty() || !keywords.is_empty() || block != Value::Nil) {
            return Err(Failure::Ruby(Value::error("ArgumentError")));
        }
        let data = if kind == "String" {
            vec![crate::class_copy::string_storage(self, &[])?]
        } else {
            Vec::new()
        };
        let (v, state) = self.state.allocate(&target, kind, IndexMap::new(), data);
        self.state = state;
        if kind == "Struct" { crate::struct_values::allocate_storage(self, &v, &target)?; }
        if name == "new" {
            let mut initializer =
                self.world
                    .lookup(&target, "initialize", true, true, false, None)?;
            if kind == "Struct" && initializer.as_ref().is_none_or(|(id,_,key)| self.world.snapshot["core_methods"][key].as_u64() == Some(*id)) {
                crate::dynamic::verify(self, &target, "initialize", true)?;
                crate::struct_values::initialize(self, &v, &target, &args, &keywords)?;
                return crate::arrays::returning(self, v, destination)?.ok_or("Struct constructor continuation".into());
            }
            if native.is_some() && initializer.as_ref().is_some_and(|(_, _, key)|
                !key.split_once('#').is_some_and(|(owner, _)| owner == target))
            {
                initializer = None;
            }
            let origin = native.as_deref().unwrap_or(&target);
            if initializer.is_none() && (matches!(origin, "Regexp" | "MatchData" | "Range"
                | "Enumerator::Generator" | "Enumerator::Yielder") || ancestry.iter().any(|owner| owner == "Set")) {
                let initializer_owner = if ancestry.iter().any(|owner| owner == "Set") { "Set" } else { origin };
                let key = format!("{initializer_owner}#initialize");
                crate::dynamic::verify(self, initializer_owner, "initialize", true)?;
                let rid = self.world.snapshot["core_methods"][&key]
                    .as_u64()
                    .ok_or("missing canonical constructor")?;
                initializer = Some((rid, serde_json::Value::Null, key));
            }
            if let Some((rid, closure, key)) = initializer {
                let closure = self.saved_closure(&closure, rid, &v, true)?;
                return Ok(Step::Construct(Call {
                    rid,
                    receiver: v,
                    args,
                    closure,
                    block,
                    entry: Some(key),
                    keywords,
                    destination,
                }));
            } else if kind == "StringScanner" && block == Value::Nil {
                return crate::string_scanner::initialize(self, &v, &args, &keywords, destination);
            } else if kind == "String" && keywords.is_empty() {
                crate::dynamic::verify(self, origin, "initialize", true)?;
                let contents = crate::class_copy::string_storage(self, &args)?;
                self.state = self.state.replace_data(&v, vec![contents])?;
            } else if kind == "Array" && keywords.is_empty() {
                if let Some(step) = crate::array_core::initialize(self, &v, origin, &args, &block, destination)? {
                    return Ok(step);
                }
                return Err(Failure::Ruby(Value::error("ArgumentError")));
            } else if kind == "Hash" && keywords.is_empty() {
                crate::hash_defaults::initialize(self, &v, origin, &args, &block, true)?;
            } else if !args.is_empty()
                || !keywords.is_empty()
                || (matches!(kind, "Hash" | "Array") && block != Value::Nil)
            {
                return Err(Failure::Ruby(Value::error("ArgumentError")));
            }
        }
        self.reload()?;
        let a = self.stack.last_mut().ok_or("constructor continuation")?;
        a.registers[destination] = v;
        a.pc += 1;
        Ok(Step::Continue)
    }

    // The effect planner has proved dispatch, key equivalence and
    // mutability. Reuse ordinary key materialization and String copying.
    pub(crate) fn store_local_key(&mut self, receiver: &Value, key: Value, value: Value) -> Result<(), Failure> {
        let mut args = vec![key, value];
        self.materialize_hash_key("[]=", &mut args)?;
        self.hash_super_value(receiver, "[]=", args)?;
        Ok(())
    }

    pub(crate) fn materialize_hash_key(&mut self, selector: &str, args: &mut [Value]) -> Result<(), Failure> {
        // A table hit can supply an unmaterialized saved String key.
        if self.fresh_strings && selector != "default" {
            if let Some(key) = args.first_mut() {
                if matches!(&*key, Value::Saved(id) if self.world.objects[id]["kind"] == "String") {
                    *key = self.materialize(key)?;
                }
            }
        }
        Ok(())
    }

    fn hash_delegate(
        &mut self, receiver: &Value, selector: &str, mut args: Vec<Value>, dest: usize,
    ) -> Result<Step, Failure> {
        self.materialize_hash_key(selector, &mut args)?;
        if let Some(step) = crate::runtime_hashes::super_access(self, receiver, selector, &args, dest)? {
            return Ok(step);
        }
        let value = self.hash_super_value(receiver, selector, args)?;
        self.reload()?;
        let caller = self.stack.last_mut().ok_or("super Hash continuation")?;
        caller.registers[dest] = value;
        caller.pc += 1;
        Ok(Step::Continue)
    }

    fn hash_super_value(
        &mut self, receiver: &Value, selector: &str, args: Vec<Value>,
    ) -> Result<Value, Failure> {
        if let Some(value) = crate::dynamic::send(self, receiver, selector, &args, true)? {
            return Ok(value);
        }
        let (value, state) = builtins::send(receiver, selector, &args, &self.state)?;
        self.state = state;
        Ok(value)
    }
    pub fn resolve(&self, value: &Value) -> Value {
        Self::resolve_change(&self.state, &self.shared_saved_collections, value).unwrap_or_else(|| value.clone())
    }
    fn resolve_change(
        state: &State, saved_collections: &std::collections::BTreeMap<u64, Value>, original: &Value,
    ) -> Option<Value> {
        let value = state.resolve_alias(original);
        if let Value::Saved(id) = value {
            // A relink may also promote a formerly unshared collection.
            crate::load_hints::inputs::object(*id);
            if let Some(pointer) = saved_collections.get(id) {
                return Some(pointer.clone());
            }
        }
        if let Value::Dynamic { types, .. } = value {
            if *types == crate::expr::Types::NIL {
                return Some(Value::Nil);
            }
            if *types == crate::expr::Types::BOOL {
                if let Some(result) = state.assumptions.get(value) {
                    return Some(result.clone());
                }
            }
        }
        (!std::ptr::eq(original, value)).then(|| value.clone())
    }
    pub(crate) fn replace_string_alias(
        &mut self,
        value: &Value,
        replacement: Value,
    ) -> Result<(), Failure> {
        if self.state.world_ivars.get(value).is_some_and(|fields| fields.contains_key(crate::class_objects::SINGLETON_SLOT)) {
            return Err("mutation of a String with singleton methods requires a preserved identity".into());
        }
        if crate::string_mutability::shared(self, value) {
            return Err("mutation of escaped String".into());
        }
        self.state = self.state.put_alias(value.clone(), replacement)?;
        Ok(())
    }
    pub(crate) fn ordered_hash_each(
        &mut self, receiver: Value, class: &str, name: &str, block: Value, implicit: bool, destination: usize,
    ) -> Result<Step, Failure> {
        crate::dynamic::verify(self, class, name, implicit)?;
        if name == "each_pair" {
            crate::dynamic::verify(self, class, "each", true)?;
        }
        if name != "each_value" {
            crate::dynamic::verify(self, class, "keys", false)?;
        }
        if name != "each_key" {
            crate::dynamic::verify(self, class, "values", false)?;
        }
        if matches!(name, "each" | "each_pair") {
            crate::dynamic::verify(self, class, "size", false)?;
            crate::dynamic::verify(self, "Array", "[]", false)?;
        } else {
            crate::dynamic::verify(self, "Array", "each", false)?;
        }
        let source = self.state.heap[&receiver.local()?].clone();
        if source.pairs.len() > 512 {
            return Err("static Hash iteration exceeds bound".into());
        }
        if source.pairs.is_empty() {
            return crate::arrays::returning(self, receiver, destination)?
                .ok_or("empty Hash iteration continuation".into());
        }
        let item = match name {
            "each_key" => HashItem::Key,
            "each_value" => HashItem::Value,
            _ => HashItem::Pair,
        };
        Ok(Step::HashEach(
            HashIteration {
                receiver,
                block,
                source,
                index: 0,
                item,
            },
            destination,
        ))
    }
    pub(crate) fn enter_hash_iteration(
        &mut self,
        mut iteration: HashIteration,
        destination: usize,
    ) -> Result<bool, Failure> {
        let Some((key, value)) = iteration.source.pairs.get(iteration.index) else {
            return Ok(false);
        };
        let value = match iteration.item {
            HashItem::Key => key.clone(),
            HashItem::Value => value.clone(),
            HashItem::Pair => {
                let (pair, state) = self.state.allocate("Array", "Array", IndexMap::new(),
                                                        vec![key.clone(), value.clone()]);
                self.state = state;
                pair
            }
        };
        let Value::Block {
            rid,
            receiver,
            incoming,
            ..
        } = &iteration.block
        else {
            return Err("Hash iteration needs a lexical block".into());
        };
        let call = Call {
            rid: *rid,
            receiver: receiver.as_ref().clone(),
            args: vec![value],
            closure: iteration.block.clone(),
            block: incoming.as_ref().clone(),
            entry: None,
            keywords: vec![],
            destination,
        };
        iteration.index += 1;
        self.enter_with(call, ReturnTo::HashEach(iteration))?;
        Ok(true)
    }
    pub(crate) fn resolve_registers(&mut self) -> Result<(), Failure> {
        let frame = self.stack.last_mut().ok_or("empty activation stack")?;
        for value in &mut frame.registers {
            if let Some(resolved) = Self::resolve_change(&self.state, &self.shared_saved_collections, value) {
                *value = resolved;
            }
        }
        Ok(())
    }
    fn charge_instruction(&mut self) -> Result<(), Failure> {
        self.counts.instructions += 1;
        if self.counts.instructions > self.node_budget {
            return Err("static analysis budget".into());
        }
        Ok(())
    }
    pub(crate) fn begin_instruction(&mut self) -> Result<(), Failure> {
        self.charge_instruction()?;
        self.resolve_registers()?;
        self.prepare_instruction()
    }
    /// Only for a transfer whose previous instruction normalized every other
    /// register and whose state contains no aliases or predicate assumptions.
    pub(crate) fn begin_transfer_instruction(&mut self, dirty: Option<usize>) -> Result<(), Failure> {
        debug_assert!(self.state.aliases.is_empty() && self.state.assumptions.is_empty());
        self.charge_instruction()?;
        if let Some(slot) = dirty {
            let frame = self.stack.last_mut().ok_or("empty activation stack")?;
            if let Some(value) = Self::resolve_change(&self.state, &self.shared_saved_collections, &frame.registers[slot]) {
                frame.registers[slot] = value;
            }
        }
        self.prepare_instruction()
    }
    pub(crate) fn prepare_instruction(&mut self) -> Result<(), Failure> {
        let a = self.stack.last_mut().ok_or("empty activation stack")?;
        let pc = a.pc;
        if a.fresh_split
            .is_some_and(|(_, map_pc)| pc != map_pc - 1 && pc != map_pc)
        {
            a.fresh_split = None;
        }
        a.record.instructions.get(pc).ok_or("missing return")?;
        let count = a.visits.increment(pc);
        let bounded_collection = count > 512 && (matches!((a.entry.as_deref(), &a.receiver),
            (Some("Integer#times"), Value::Integer(limit)) if limit <= &4096.into())
            || (a.entry.as_deref() == Some("Range#each") && self.state.object(&a.receiver).ok().is_some_and(|range| {
                matches!(range.data.as_slice(), [Value::Integer(start), Value::Integer(end), Value::Bool(_)]
                    if end - start <= 4095.into())
            })) || (a.entry.as_deref() == Some("String#upto")
                && a.args.first().is_some_and(|end| {
                    let arena = self.expressions.borrow();
                    arena.literal_bytes(&a.receiver).is_some() && arena.literal_bytes(end).is_some()
                })));
        let limit = if bounded_collection { 4096 } else { 512 };
        if count > limit {
            return Err("loop exceeds static iteration budget".into());
        }
        for i in &a.flow.protection[pc] {
            a.handled.shift_remove(i);
        }
        crate::control_context::normalize(a);
        Ok(())
    }
    /// Determine the shape of a packed send to a known, fixed-arity Ruby
    /// method. The usual prologue still binds the unpacked operands.
    fn packed_arity(
        &mut self, receiver: &Value, selector: &str, implicit: bool, array: &Value,
    ) -> Result<std::ops::ControlFlow<(crate::runtime_hashes::Action, Value), usize>, Failure> {
        use crate::expr::{PureOp, Types};
        // For a known count, the ordinary Ruby send can bind or reject the
        // actual arguments itself. Destructured operands use u8 field indices.
        if let Some(count) = self.array_facts.length(array).filter(|n| *n <= usize::from(u8::MAX) + 1) {
            return Ok(std::ops::ControlFlow::Continue(count));
        }
        let owner = self.world.owner(receiver, &self.state)?;
        let (rid, closure, entry) = self.world.lookup(&owner, selector, implicit, false, false, None)?
            .ok_or("shared Array splat requires a known Ruby method")?;
        if !closure.is_null() || self.world.snapshot["core_methods"][&entry].as_u64() == Some(rid) {
            return Err("shared Array splat requires a plain Ruby method".into());
        }
        let spec = self.records.get(&rid).and_then(|record| record.instructions.first())
            .filter(|row| row.op == Enter).and_then(|row| row.args.first()).copied()
            .ok_or("shared Array splat needs a Ruby argument prologue")?;
        let required = ((spec >> 18) & 31) + ((spec >> 7) & 31);
        let maximum = required + ((spec >> 13) & 31);
        if spec & ((1 << 12) | 126) != 0 || maximum > 4 {
            return Err("shared Array splat needs a small, fixed Ruby arity".into());
        }
        let size = self.expressions.borrow_mut().apply(PureOp::ArrayLength, vec![array.clone()], Types::INT);
        for count in 0..=maximum {
            let test = self.expressions.borrow_mut().apply(
                PureOp::Equal, vec![size.clone(), Value::int(count)], Types::BOOL,
            );
            match crate::branch_facts::known(self, &test) {
                Some(true) => return Ok(std::ops::ControlFlow::Continue(count as usize)),
                Some(false) => {}
                None => return Err(Failure::Refine(test)),
            }
        }
        let (size, action) = crate::predicate_values::snapshot(self, size)?;
        let mut arena = self.expressions.borrow_mut();
        let actual = arena.apply(PureOp::ToString, vec![size], Types::BYTES);
        let message = arena.apply(
            PureOp::Concat, vec![Value::text("wrong number of arguments (given "), actual], Types::BYTES,
        );
        let message = arena.apply(
            PureOp::Concat, vec![message, Value::text(&format!(", expected {required})"))], Types::BYTES,
        );
        let error = Value::error_with_message("ArgumentError", message);
        Ok(std::ops::ControlFlow::Break((action, error)))
    }

    fn pack_shared_array(
        &mut self, instruction: &crate::flow::Instruction, destination: usize,
    ) -> Result<Option<Step>, Failure> {
        let frame = self.stack.last().ok_or("packed call needs an activation")?;
        if instruction.op == ArrayConcat {
            let next = frame.pc + 1;
            if !frame.packs_shared_array(frame.pc, destination) {
                return Ok(None);
            }
            let tail = frame.registers.get(destination + 1).ok_or("missing Array splat operand")?;
            let Some(array) = crate::runtime_hashes::shared_array(self, &self.resolve(tail)) else { return Ok(None) };
            // The next send snapshots the elements. The temporary packing
            // Array itself is never visible to the called method.
            return self.resume_value(array, destination, next).map(Some);
        }
        let slot = destination + 1;
        if !Activation::packed_send(instruction) || slot < frame.record.nlocals
            || !frame.pc.checked_sub(1).and_then(|prior| frame.record.instructions.get(prior))
                .is_some_and(|prior| prior.op == ArrayConcat && prior.args.first() == Some(&(slot as i64)))
        {
            return Ok(None);
        }
        let packed = frame.registers.get(slot).ok_or("missing packed call operands")?;
        let Some(array) = crate::runtime_hashes::shared_array(self, &self.resolve(packed)) else { return Ok(None) };
        let implicit = instruction.op == SendSelf;
        let receiver = if implicit { frame.receiver.clone() } else {
            frame.registers.get(destination).ok_or("missing packed call receiver")?.clone()
        };
        let selector = frame.record.symbols[instruction.args[1] as usize].clone();
        let count = match self.packed_arity(&self.resolve(&receiver), &selector, implicit, &array)? {
            std::ops::ControlFlow::Continue(count) => count,
            std::ops::ControlFlow::Break((action, error)) => return Ok(Some(Step::IteratorHashRaise(action, error))),
        };
        let (operands, action) = crate::runtime_hashes::destructure(self, array, count);
        let (packed, state) = self.state.allocate("Array", "Array", IndexMap::new(), operands);
        self.state = state;
        self.stack.last_mut().unwrap().registers[slot] = packed;
        Ok(Some(Step::IteratorHash(action)))
    }

    /// Complete an adjacent, unprotected return without re-entering the
    /// interpreter's instruction dispatch. The work queue still owns unwind.
    pub(crate) fn finish_tail_return(
        &mut self, record: u64, previous: usize, depth: usize, stop: Option<usize>,
    ) -> Result<Option<Completion>, Failure> {
        let Some(frame) = self.stack.last() else { return Ok(None) };
        let pc = frame.pc;
        if !self.source_transfers_enabled || self.stack.len() != depth || frame.record.id != record
            || pc != previous + 1 || stop == Some(pc) || !frame.flow.valid
            || matches!(frame.return_to, ReturnTo::RegexpSubstitution(_))
            || !self.effects.is_empty()
            || self.handler_arrival.is_some() || !frame.flow.protection.get(pc).is_some_and(Vec::is_empty)
            || !frame.exception_contexts.is_empty() || frame.fresh_split.is_some()
        {
            return Ok(None);
        }
        let Some(row) = frame.record.instructions.get(pc) else { return Ok(None) };
        if row.aot_jump_target.is_some() || row.core_operation.is_some() || row.core_fixed.is_some() {
            return Ok(None);
        }
        use crate::opcode::Opcode::*;
        let value = match row.op {
            Return => {
                let Some(value) = row.args.first().and_then(|slot| frame.registers.get(*slot as usize))
                    else { return Ok(None) };
                self.resolve(value)
            }
            ReturnNil => Value::Nil,
            ReturnTrue => Value::Bool(true),
            ReturnFalse => Value::Bool(false),
            ReturnSelf => frame.receiver.clone(),
            _ => return Ok(None),
        };
        self.resolve_registers()?;
        self.prepare_instruction()?;
        Ok(Some(Self::transfer("return", value, Value::Nil)))
    }

    pub(crate) fn allocate_literal_array(&mut self, data: Vec<Value>) -> Value {
        let (array, state) = self.state.allocate("Array", "Array", IndexMap::new(), data);
        self.state = state;
        array
    }

    pub(crate) fn rescue_match(&self, error: &Value, target: &Value) -> Result<Value, Failure> {
        let class = match target {
            Value::Class(name) => name.as_ref(),
            Value::Saved(id) => self.world.objects.get(id).and_then(|object| object["name"].as_str())
                .ok_or("rescue class")?,
            _ => return Err("rescue class".into()),
        };
        if let Some(alternatives) = crate::exception_union::Alternatives::exception(error) {
            crate::exception_union::matches(self, &alternatives, class)
        } else if let Value::Error { class: error, .. } = error {
            Ok(Value::Bool(self.world.ancestors(error)?.iter().any(|ancestor| ancestor == class)))
        } else {
            Ok(Value::Bool(false))
        }
    }

    pub(crate) fn intern_symbol(&self, value: &Value) -> Result<Value, Failure> {
        let (raw, encoding) = self.expressions.borrow().literal_content(value)
            .ok_or("dynamic Symbol intern not migrated")?;
        if encoding != crate::expr::Encoding::Utf8 && !raw.is_ascii() {
            return Err("non-UTF-8 Symbol needs encoding-aware identity".into());
        }
        Ok(Value::Symbol(std::str::from_utf8(&raw).map_err(|_| "symbol encoding")?.into()))
    }

    pub fn step(&mut self) -> Result<Step, Failure> {
        self.begin_instruction()?;
        self.step_prepared()
    }

    pub(crate) fn step_prepared(&mut self) -> Result<Step, Failure> {
        if self.native_frame.is_some() && crate::recursive_methods::saved_fields::step(self)? {
            return Ok(Step::Continue);
        }
        let a = self.stack.last().unwrap();
        let pc = a.pc;
        let ins = a.record.instructions[pc].clone();
        let q = &ins.args;
        let dest = q.first().copied().unwrap_or(0) as usize;
        let op = ins.op.clone();
        if matches!(op, Return | ReturnNil | ReturnTrue | ReturnFalse | ReturnSelf) {
            if let ReturnTo::RegexpSubstitution(sub) = &a.return_to {
                if let Some(value) = sub.return_test(self) {
                    return Ok(Step::Refine { value, nil_test: false });
                }
            }
        }
        if matches!(op, GetIvar | SetIvar) {
            let field = &a.record.symbols[q[1] as usize];
            if matches!(a.receiver, Value::Dynamic { types: crate::expr::Types::INSTANCE, .. }) {
                let receiver = a.receiver.clone();
                let field = field.clone();
                let write = (op == SetIvar).then(|| a.registers[dest].clone());
                let (value, action) = crate::arrays::objects::live::field(self, receiver, &field, write)?;
                let frame = self.stack.last_mut().ok_or("instance accessor frame")?;
                frame.registers[dest] = value;
                frame.pc += 1;
                return Ok(action.map_or(Step::Continue, Step::IteratorHash));
            }
            if let Some(index) = field.strip_prefix("$struct:") {
                let index = index.parse::<usize>().map_err(|_| "invalid Struct accessor")?;
                let receiver = a.receiver.clone();
                let write = (op == SetIvar).then(|| a.registers[dest].clone());
                let value = crate::struct_values::slot(self, &receiver, index, write)?;
                let frame = self.stack.last_mut().ok_or("Struct accessor frame")?;
                frame.registers[dest] = value;
                frame.pc += 1;
                return Ok(Step::Continue);
            }
            if op == SetIvar && crate::struct_values::class(self, &a.receiver)?.is_some() {
                return Err(Failure::Ruby(Value::error_with_message("ArgumentError", Value::text("cannot set instance variable"))));
            }
            crate::struct_values::check_capture_field(&self.world, &a.receiver, field)?;
            crate::ivar_reflection::check_set_storage(self, &a.receiver, field)?;
        }
        if let Some((frame, stop, register)) = self.iterator_return {
            if a.frame == Value::Local(frame) && pc == stop {
                let value = a.registers.get(register).ok_or("register outside frame")?.clone();
                return Ok(Step::Complete(Completion::Return(value)));
            }
        }
        let mut destructured = None;
        let mut block_subject = None;
        let mut effect = None;
        if op == Enter {
            let spec = q[0];
            let required = (spec >> 18) & 31;
            let optional = (spec >> 13) & 31;
            let rest = (spec >> 12) & 1;
            let post = (spec >> 7) & 31;
            let count = (required + optional + rest + post) as usize;
            if count > 1 && matches!(a.closure, Value::Block { strict: false, .. }) {
                if let [subject] = a.args.as_slice() {
                    let subject = self.resolve(subject);
                    if crate::expr::types(&subject).is_some_and(|types|
                        types != crate::expr::Types::ARRAY && types.contains(crate::expr::Types::ARRAY))
                    {
                        let value = self.expressions.borrow_mut().intern(crate::expr::Expr::TypeTest {
                            value: subject, accepted: 16,
                        }, crate::expr::Types::BOOL);
                        return Ok(Step::Refine { value, nil_test: false });
                    }
                    if let Some(array) = crate::runtime_hashes::shared_array(self, &subject) {
                        if rest != 0 {
                            return Err("runtime block destructuring with rest needs an Array slice".into());
                        }
                        let (values, action) = crate::runtime_hashes::destructure(self, array, count);
                        destructured = Some(values);
                        effect = Some(action);
                    } else {
                        block_subject = Some(subject);
                    }
                }
            }
        }
        let splat_subject = if matches!(op, ArrayConcat | ArraySplat) {
            let slot = dest + usize::from(op == ArrayConcat);
            let subject = self.stack.last().and_then(|frame| frame.registers.get(slot))
                .ok_or("missing Array splat operand")?;
            let value = self.resolve(subject);
            if matches!(&value, Value::Dynamic { types, .. }
                if *types != crate::expr::Types::NIL && types.contains(crate::expr::Types::NIL))
            {
                return Ok(Step::Refine { value, nil_test: true });
            }
            Some(value)
        } else {
            None
        };
        if matches!(op, ArrayConcat | Send | SendSelf) {
            if let Some(step) = self.pack_shared_array(&ins, dest)? {
                return Ok(step);
            }
        }
        let a = self.stack.last_mut().unwrap();
        let reg = |i: usize| {
            a.registers
                .get(i)
                .cloned()
                .ok_or_else(|| Failure::Refusal("register outside frame".into()))
        };
        let symbols = &a.record.symbols;
        let mut next = pc + 1;
        let mut known_guard = None;
        let accepts_mutable_saved = self.native_frame.as_ref()
            .is_none_or(|frame| frame.environment || frame.string_producer);
        let result = match op {
            Nop => None,
            Move => Some(reg(q[1] as usize)?),
            LoadSelf => Some(a.receiver.clone()),
            LoadNil => {
                // mrbc can emit the nil block sentinel in the scratch slot
                // immediately past nregs. SUPER already reads it as nil.
                let implicit_super_block = dest == a.registers.len() && a.record.instructions.get(pc + 1)
                    .filter(|next| next.op == Super)
                    .is_some_and(|next| {
                        let [base, spec] = next.args.as_ref() else { return false; };
                        let positional = spec & 15;
                        let keywords = spec >> 4;
                        let args = if positional == 15 { 1 } else { positional };
                        let keys = if keywords == 15 { 1 } else { keywords * 2 };
                        base + 1 + args + keys == dest as i64
                    });
                (!implicit_super_block).then_some(Value::Nil)
            }
            LoadTrue => Some(Value::Bool(true)),
            LoadFalse => Some(Value::Bool(false)),
            LoadI8 => Some(Value::int(q[1])),
            LoadINeg => Some(Value::int(-q[1])),
            LoadI16 => Some(Value::int(if q[1] >= 32768 { q[1] - 65536 } else { q[1] })),
            LoadI32 => Some(Value::int(
                (if q[1] >= 32768 { q[1] - 65536 } else { q[1] }) * 65536 + q[2],
            )),
            LoadIM1 => Some(Value::int(-1)),
            LoadI0 | LoadI1 | LoadI2 | LoadI3 | LoadI4 | LoadI5 | LoadI6 | LoadI7 => {
                Some(Value::int(match op {
                    LoadI0 => 0,
                    LoadI1 => 1,
                    LoadI2 => 2,
                    LoadI3 => 3,
                    LoadI4 => 4,
                    LoadI5 => 5,
                    LoadI6 => 6,
                    LoadI7 => 7,
                    _ => unreachable!(),
                }))
            }
            LoadLiteral => {
                let p = &a.record.pool[q[1] as usize];
                Some(if p["type"] == 5 {
                    Value::Float(p["float_bits"].as_u64().ok_or("float literal")?)
                } else {
                    Value::Integer(
                        p["integer"]
                            .to_string()
                            .parse()
                            .map_err(|_| "integer literal")?,
                    )
                })
            }
            LoadSymbol => Some(Value::Symbol(symbols[q[1] as usize].as_str().into())),
            EditPredicate => {
                use crate::expr::{self, PureOp, Types};
                let key = u32::try_from(*q.get(1).ok_or("missing predicate key")?)
                    .map_err(|_| "invalid predicate key")?;
                if std::env::var_os("CHIBURU_EDIT_SESSION").is_none() {
                    return Err("unexpected edit predicate".into());
                }
                let inputs = [reg(dest)?, reg(dest + 1)?];
                {
                    let arena = self.expressions.borrow();
                    for input in &inputs {
                        if expr::types(input) != Some(Types::INT)
                            || !crate::decimal_integer::already_exact(&arena, input)
                            || matches!(input, Value::Integer(_) if input.small().is_err())
                        {
                            return Err("edit predicate requires exact integers".into());
                        }
                    }
                    edit_inputs::observe(key, &arena, &inputs);
                }
                // Admit the entire replacement language at every call
                // site. Overrides and visibility changes invalidate it.
                let operators = &["==", "<", "<=", ">", ">=", "+", "-", "*"];
                if !crate::host_delegation::intrinsics(self, &[("Integer", operators)], false) {
                    return Err("edit predicate requires core integer dispatch".into());
                }
                Some(self.expressions.borrow_mut().apply(
                    PureOp::EditPredicate { key }, inputs.into(), Types::BOOL,
                ))
            }
            TextParameter | DecimalParameter => {
                use crate::expr::{Expr, PureOp, Types};
                let [_, key] = q.as_ref() else { return Err("invalid edit parameter".into()) };
                let key = u32::try_from(*key).map_err(|_| "invalid edit parameter")?;
                let mut arena = self.expressions.borrow_mut();
                let text = arena.fresh(Expr::TextParameter(key), Types::BYTES);
                // The editor links canonical decimal i32 immediates. Use
                // the existing Wasm conversion, with no Ruby dispatch.
                Some(if op == DecimalParameter {
                    let value = arena.apply(PureOp::ExactDecimal, vec![text], Types::INT);
                    let bounds = PureOp::BoundedInteger { low: i32::MIN.into(), high: i32::MAX.into() };
                    arena.apply(bounds, vec![value], Types::INT)
                } else {
                    text
                })
            }
            StringLiteral | Symbol => {
                let raw = crate::value::unhex(
                    a.record.pool[q[1] as usize]["bytes"]
                        .as_str()
                        .ok_or("literal bytes")?,
                )?;
                Some(if op == Symbol {
                    Value::Symbol(
                        String::from_utf8(raw)
                            .map_err(|_| "symbol encoding")?
                            .into(),
                    )
                } else {
                    if self.fresh_strings {
                        self.expressions
                            .borrow_mut()
                            .fresh_copy(Value::Bytes(Rc::new(raw)))
                    } else {
                        Value::Bytes(Rc::new(raw))
                    }
                })
            }
            Intern => {
                let value = reg(dest)?;
                Some(self.intern_symbol(&value)?)
            }
            Block | Lambda => Some(a.closure_literal(q[1] as usize, op == Lambda)?),
            GetIvar => {
                let receiver = a.receiver.clone();
                let field = symbols[q[1] as usize].clone();
                let binding = self.ivar_binding(&receiver, &field).map_err(|mut error| {
                    if let Failure::NeedProjection(demand) = &mut error {
                        if let Some(owner) = &self.native_frame {
                            owner.batch_reads(self.stack.last().unwrap(), pc, demand);
                        }
                    }
                    error
                })?;
                if let Some((pointer, encoding)) = crate::request_environment::shared(&binding) {
                    let (value, action) = crate::request_environment::read_field(self, pointer.clone(), encoding);
                    effect = action;
                    Some(value)
                } else {
                    Some(crate::ivar_decimal::read(self, crate::instance_projection::slot_value(&binding).clone())?)
                }
            }
            SetIvar => {
                let receiver = crate::exceptions::storage(&a.receiver).clone();
                let field = symbols[q[1] as usize].clone();
                let value = reg(dest)?;
                self.check_projected_store(&receiver, &field, &value)?;
                match &receiver {
                    Value::Saved(id) => {
                        crate::saved_instance::writable(&self.world, &self.state, *id)?;
                    }
                    Value::Class(name) => {
                        if self.world.classes[name.as_ref()]["frozen"] == true || self.world.objects.values().any(|o| {
                            o["kind"] == "ClassRef"
                                && o["name"] == name.as_ref()
                                && o["frozen"] == true
                        }) {
                            return Err(Failure::Ruby(Value::error("FrozenError")));
                        }
                    }
                    _ => {}
                }
                if let Value::Local(id) = &receiver {
                    if self.state.frozen.contains(id) {
                        return Err(Failure::Ruby(Value::error("FrozenError")));
                    }
                }
                let shared = self.state.object(&receiver).ok()
                    .and_then(|object| object.ivars.get(&field))
                    .and_then(crate::request_environment::shared)
                    .map(|(pointer, encoding)| (pointer.clone(), encoding));
                if let Some((pointer, domain)) = shared {
                    let formal = self.native_frame.as_ref().and_then(|frame| frame.projection.as_ref())
                        .map(|(formal, _)| formal.clone());
                    match crate::request_environment::write_cell(self, pointer, &value, domain, |domain| {
                        formal.map_or_else(|| "shared instance field domain changed".into(),
                            |formal| formal.widen(&receiver, &field, domain))
                    }) {
                        Ok(action) => effect = Some(action),
                        Err(Failure::Refusal(_)) if self.native_frame.is_none() => {
                            self.state = self.state.write(&receiver, &field, value)?;
                        }
                        Err(error) => return Err(error),
                    }
                } else if matches!(receiver, Value::Saved(_) | Value::Class(_)) {
                    let mut ivars = self
                        .state
                        .world_ivars
                        .get(&receiver)
                        .cloned()
                        .unwrap_or_default();
                    ivars.insert(field.clone(), value);
                    self.state.world_ivars.insert(receiver.clone(), ivars);
                } else {
                    self.state =
                        self.state
                            .write(&receiver, &field, value)?;
                }
                if let Some(capture) = &self.projection_capture {
                    capture.borrow_mut().observe(&receiver, &field, &Value::Nil, true);
                }
                self.counts.heap_writes += 1;
                None
            }
            GetUpvar | SetUpvar => {
                let Value::Block { frame, .. } = &a.closure else {
                    return Err("saved capture not migrated".into());
                };
                let index = usize::try_from(q[1]).map_err(|_| "capture coordinates")?;
                let depth = usize::try_from(q[2]).map_err(|_| "capture coordinates")?;
                if op == GetUpvar {
                    let v = crate::capture::read(&self.state, *frame, depth, index)?;
                    if let Some((pointer, domain)) = crate::request_environment::shared(&v) {
                        let (value, read) = crate::request_environment::read_cell(self, pointer.clone(), domain);
                        effect = Some(read);
                        Some(value)
                    } else { Some(v) }
                } else {
                    let (target, cell) = crate::capture::slot(&self.state, *frame, depth, index)?
                        .ok_or("capture write has no lexical slot")?;
                    let value = reg(dest)?;
                    let raw = crate::capture::read(&self.state, *frame, depth, index)?;
                    if let Some((pointer, domain)) = crate::request_environment::shared(&raw) {
                        effect = Some(crate::request_environment::write_cell(self, pointer.clone(), &value, domain,
                            |_| "recursive capture changes its value domain".into())?);
                    } else {
                        crate::capture::write(&mut self.state, &target, index, cell, value)?;
                    }
                    self.counts.heap_writes += 1;
                    None
                }
            }
            Array | Array2 => {
                let (start, count) = if op == Array {
                    (dest, q[1] as usize)
                } else {
                    (q[1] as usize, q[2] as usize)
                };
                let mut data = a
                    .registers
                    .get(start..start + count)
                    .ok_or("array registers")?
                    .to_vec();
                if let std::ops::ControlFlow::Break(step) =
                    crate::decimal_integer::exact_values(self, &mut data)?
                {
                    return Ok(step);
                }
                Some(self.allocate_literal_array(data))
            }
            ArraySplat => {
                let subject = splat_subject.ok_or("missing Array splat operand")?;
                self.flush()?;
                let data = crate::array_core::splat(self, &subject, accepts_mutable_saved)?;
                let (value, state) = self.state.allocate("Array", "Array", IndexMap::new(), data);
                self.state = state;
                return self.resume_value(value, dest, next);
            }
            ArrayConcat | ArrayPush => {
                let mut target = reg(dest)?;
                let tail = splat_subject.unwrap_or(Value::Nil);
                if target == Value::Nil {
                    let (v, s) = self
                        .state
                        .allocate("Array", "Array", IndexMap::new(), vec![]);
                    self.state = s;
                    target = v;
                }
                let target_id = target.local()?;
                if self.state.object(&target)?.kind != "Array" {
                    return Err("splat target needs a private Array".into());
                }
                if (op == ArrayPush || crate::expr::types(&tail) == Some(crate::expr::Types::ARRAY)) && self.state.frozen.contains(&target_id) {
                    let error = Value::error_with_message("FrozenError", Value::text("can't modify frozen Array"));
                    return Err(Failure::Ruby(error));
                }
                if crate::expr::types(&tail) == Some(crate::expr::Types::ARRAY) {
                    crate::arrays::append_backtrace(self, &target, &tail)?;
                } else if op == ArrayPush {
                    let mut data = self.state.object(&target)?.data.clone();
                    data.extend_from_slice(a.registers.get(dest + 1..dest + 1 + q[1] as usize).ok_or("array registers")?);
                    self.state = self.state.replace_data(&target, data)?;
                } else {
                    self.flush()?;
                    let items = crate::array_core::splat(self, &tail, accepts_mutable_saved)?;
                    crate::array_edits::mutable(self, &target)?;
                    let mut data = self.state.object(&target)?.data.clone();
                    data.extend(items);
                    self.state = self.state.replace_data(&target, data)?;
                    return self.resume_value(target, dest, next);
                }
                Some(target)
            }
            ArrayRef => {
                use crate::expr::{PureOp, Types};
                let mut value = reg(q[1] as usize)?;
                let index = q[2] as usize;
                // AREF is a bytecode read. Unlike a Ruby send it has not
                // spilled its registers. Reloading the frame here would lose
                // both the source tuple and earlier assignment destinations.
                if let Some(array) = crate::runtime_hashes::shared_array(self, &value) {
                    let (item, read) = crate::runtime_hashes::array_read(self, array, Value::int(index as i64));
                    effect = Some(read);
                    Some(item)
                } else {
                    if let Value::Local(id) = value {
                        if self.iterator_append_target == Some(id) {
                            return Err("iterator collector read needs a carried prefix".into());
                        }
                        if let Some(array) = self.state.runtime_arrays.get(&id) {
                            value = array.clone();
                        }
                    }
                    Some(match &value {
                        Value::Local(_) if self.state.object(&value)?.kind == "Array" => self
                            .state
                            .object(&value)?
                            .data
                            .get(index)
                            .cloned()
                            .unwrap_or(Value::Nil),
                        Value::Saved(id) if self.world.objects[id]["kind"] == "Array" => {
                            let elements = self.world.objects[id]["elements"]
                                .as_array()
                                .ok_or("saved Array elements")?;
                            elements
                                .get(index)
                                .map(|element| self.world.decode(element))
                                .transpose()?
                                .unwrap_or(Value::Nil)
                        }
                        Value::Dynamic { types, .. } if types.contains(Types::ARRAY) => {
                            if !types.subset(Types::ARRAY.union(Types::NIL)) {
                                return Err("mixed Array destructuring needs type refinement".into());
                            }
                            let mut arena = self.expressions.borrow_mut();
                            let (element, _) = arena
                                .element(&value)
                                .ok_or("runtime Array destructuring needs a known element type")?;
                            arena.apply(
                                PureOp::ArrayAt,
                                vec![value, Value::int(index as i64)],
                                element.union(Types::NIL),
                            )
                        }
                        _ if index == 0 => value,
                        _ => Value::Nil,
                    })
                }
            }
            ArrayPost => {
                let [_, pre, post] = q.as_ref() else { return Err("rest assignment operands".into()) };
                let pre = usize::try_from(*pre).map_err(|_| "rest assignment prefix")?;
                let post = usize::try_from(*post).map_err(|_| "rest assignment suffix")?;
                if !dest.checked_add(post).is_some_and(|last| last < a.registers.len()) {
                    return Err("rest assignment register overflow".into());
                }
                let input = reg(dest)?;
                if crate::expr::types(&input).is_some_and(|types| types.contains(crate::expr::Types::ARRAY))
                    || matches!(&input, Value::Local(id) if self.state.runtime_arrays.contains_key(id))
                {
                    let (rest, suffix, read) = crate::array_slices::rest_assignment(self, &input, pre, post)?;
                    let frame = self.stack.last_mut().unwrap();
                    frame.registers[dest + 1..dest + 1 + post].clone_from_slice(&suffix);
                    effect = read;
                    Some(rest)
                } else {
                    let represented_array = matches!(&input, Value::Local(_) if self.state.object(&input)
                        .is_ok_and(|object| object.kind == "Array"))
                        || matches!(&input, Value::Saved(id) if self.world.objects[id]["kind"] == "Array");
                    let items = if represented_array {
                        crate::saved::activation_collection(
                            &self.state, &self.world, &input, "Array", accepts_mutable_saved,
                        )?.data.clone()
                    } else {
                        vec![input]
                    };
                    let front = pre.min(items.len());
                    let rest_end = items.len().saturating_sub(post).max(front);
                    let (rest, state) = self.state.allocate(
                        "Array", "Array", IndexMap::new(), items[front..rest_end].to_vec(),
                    );
                    self.state = state;
                    for index in 0..post {
                        *a.registers.get_mut(dest + index + 1).ok_or("rest assignment register overflow")? =
                            items.get(rest_end + index).cloned().unwrap_or(Value::Nil);
                    }
                    Some(rest)
                }
            }
            TargetDef | SingletonDef => {
                let [_, symbol, child] = q.as_ref() else { return Err("method definition operands".into()) };
                let name = symbols.get(*symbol as usize).ok_or("method definition selector missing")?.clone();
                let rid = *a.record.children.get(*child as usize).ok_or("method definition record missing")?;
                let owner = if op == SingletonDef {
                    let target = reg(dest)?;
                    crate::class_objects::singleton(self, &target)?
                } else {
                    crate::method_definitions::owner(self)?
                };
                if let Some(step) = crate::method_definitions::define_with_hook(
                    self, &owner, &name, rid, serde_json::Value::Null, dest,
                )? {
                    self.flush()?;
                    return Ok(step);
                }
                let frame = self.stack.last_mut().ok_or("method definition continuation missing")?;
                // Some class-body TDEF instructions write a discarded temporary
                // just beyond the declared register window.
                if let Some(slot) = frame.registers.get_mut(dest) {
                    *slot = Value::Symbol(name.into());
                }
                frame.pc = next;
                return Ok(Step::Continue);
            }
            SingletonClass => {
                let receiver = reg(dest)?;
                let owner = crate::class_objects::singleton(self, &receiver)?;
                return self.resume_value(Value::Class(owner.into()), dest, next);
            }
            DeclareClass | DeclareModule => {
                let name = symbols.get(q[1] as usize).ok_or("class name missing")?.clone();
                let parent = if op == DeclareClass { reg(dest + 1)? } else { Value::Nil };
                let outer = reg(dest)?;
                let outer = if outer == Value::Nil { Value::Class(self.world.lexical_scope(a.record.id)?.1.into()) } else { outer };
                self.flush()?;
                let value = crate::namespaces::declare(self, &outer, &name, &parent, op == DeclareModule)?;
                return self.resume_value(value, dest, next);
            }
            ClassExec => {
                let receiver = reg(dest)?;
                let Value::Class(owner) = &receiver else { return Err("class body receiver".into()) };
                let owner = owner.to_string();
                let index = *q.get(1).ok_or("class body operand missing")? as usize;
                let rid = *a.record.children.get(index).ok_or("class body record missing")?;
                let parent = a.record.id;
                if !crate::method_definitions::editable(self, &owner) {
                    return Err("existing class body depends on runtime execution".into());
                }
                crate::namespaces::bind_body(self, parent, rid, &owner)?;
                self.flush()?;
                return Ok(Step::DefinitionScope(Call {
                    rid, receiver, args: vec![], closure: Value::Nil, block: Value::Nil,
                    entry: None, keywords: vec![], destination: dest,
                }, owner, None));
            }
            Alias | Undef => {
                let (symbol, original) = match (op, q.as_ref()) {
                    (Alias, [symbol, original]) => (*symbol, Some(*original)),
                    (Undef, [symbol]) => (*symbol, None),
                    _ => return Err("method table operands".into()),
                };
                let name = symbols.get(symbol as usize).ok_or("method selector missing")?.clone();
                let original = original.map(|symbol| {
                    symbols.get(symbol as usize).cloned().ok_or("alias source selector missing")
                }).transpose()?;
                let owner = crate::method_definitions::owner(self)?;
                if let Some(original) = original {
                    crate::method_definitions::alias(self, &owner, &name, &original)?;
                } else {
                    crate::method_definitions::undefine(self, &owner, &name)?;
                }
                self.stack.last_mut().ok_or("method definition continuation missing")?.pc = next;
                return Ok(Step::Continue);
            }
            Hash => {
                let inputs = (0..q[1] as usize)
                    .map(|i| Ok((reg(dest + 2 * i)?, reg(dest + 2 * i + 1)?)))
                    .collect::<Result<Vec<_>, Failure>>()?;
                if inputs.iter().any(|(key, _)| crate::hash_keys::special_key(key)) {
                    let capacity = inputs.len();
                    let hash = crate::hash_keys::build(self, "Hash", inputs, capacity)?;
                    return self.resume_value(hash, dest, next);
                }
                Some(crate::hash_keys::build_scalar_literal(self, inputs)?)
            }
            HashAdd | HashConcat => {
                let target = reg(dest)?;
                let object = self.state.object(&target)?;
                if object.kind != "Hash" {
                    return Err("keyword splat target needs a private Hash".into());
                }
                if self.state.frozen.contains(&target.local()?) {
                    let error = Value::error_with_message("FrozenError", Value::text("can't modify frozen Hash"));
                    return Err(Failure::Ruby(error));
                }
                let existing = object.pairs.clone();
                let source = if matches!(op, HashAdd) {
                    (0..q[1] as usize)
                        .map(|i| Ok((reg(dest + 1 + 2 * i)?, reg(dest + 2 + 2 * i)?)))
                        .collect::<Result<Vec<_>, Failure>>()?
                } else {
                    crate::saved::activation_collection(
                        &self.state, &self.world, &reg(dest + 1)?, "Hash", accepts_mutable_saved,
                    )?.pairs.clone()
                };
                if existing.len() + source.len() > crate::hash_keys::INLINE_CAPACITY || crate::hash_keys::custom(object)
                    || source.iter().any(|(key, _)| crate::hash_keys::special_key(key))
                {
                    for (key, value) in source { crate::hash_keys::insert(self, &target, &key, value)?; }
                    return self.resume_value(target, dest, next);
                }
                let mut pairs = Vec::with_capacity(existing.len() + source.len());
                for (original, value) in existing.into_iter().chain(source) {
                    let key = self.materialize(&original)?;
                    let owner = self.world.owner(&key, &self.state)?;
                    let content = self.expressions.borrow().literal_content(&key);
                    if content.is_none() && !matches!(
                        key, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Symbol(_) | Value::Class(_)
                    ) {
                        return Err("keyword splat needs source-known scalar Hash keys".into());
                    }
                    crate::dynamic::verify(self, &owner, "hash", false)?;
                    crate::dynamic::verify(self, &owner, "eql?", false)?;
                    let prior = pairs.iter_mut().find(|(candidate, _)| {
                        *candidate == key || content.as_ref().is_some_and(|(bytes, mode)| {
                            self.expressions.borrow().literal_content(candidate).is_some_and(
                                |(other, encoding)| *bytes == other && (bytes.is_ascii() || *mode == encoding),
                            )
                        })
                    });
                    if let Some((_, prior)) = prior {
                        *prior = value;
                    } else {
                        pairs.push((key, value));
                    }
                }
                self.state = self.state.update(&target, |o| o.pairs = pairs)?;
                None
            }
            RangeInclusive | RangeExclusive => {
                let mut endpoints = [reg(dest)?, reg(dest + 1)?];
                if let std::ops::ControlFlow::Break(step) = crate::decimal_integer::exact_values(self, &mut endpoints)? {
                    return Ok(step);
                }
                let [start, end] = endpoints;
                Some(crate::ranges::literal(self, start, end, op == RangeExclusive)?)
            }
            Jump | JumpIf | JumpNot | JumpNil | JumpUnwind => {
                let target = a.flow.targets[pc].ok_or("invalid jump target")?;
                let take = match op {
                    JumpIf => reg(dest)?
                        .truth_known()
                        .ok_or("symbolic branch requires path split")?,
                    JumpNot => !reg(dest)?
                        .truth_known()
                        .ok_or("symbolic branch requires path split")?,
                    JumpNil => reg(dest)?
                        .nil_known()
                        .ok_or("symbolic nil branch requires path split")?,
                    _ => true,
                };
                if matches!(op, JumpIf | JumpNot | JumpNil) {
                    known_guard = Some(((a.record.id, pc), take != (op == JumpNot)));
                }
                if op == JumpUnwind {
                    return Ok(Step::Complete(Self::transfer(
                        "jump",
                        Value::Nil,
                        Value::int(target as i64),
                    )));
                }
                if take {
                    next = target
                }
                None
            }
            Return | ReturnNil | ReturnTrue | ReturnFalse | ReturnSelf => {
                let v = match op {
                    ReturnNil => Value::Nil,
                    ReturnTrue => Value::Bool(true),
                    ReturnFalse => Value::Bool(false),
                    ReturnSelf => a.receiver.clone(),
                    _ => reg(dest)?,
                };
                return Ok(Step::Complete(Self::transfer("return", v, Value::Nil)));
            }
            ReturnBlock | Break => {
                let v = reg(dest)?;
                let strict = matches!(&a.closure, Value::Nil | Value::Block { strict: true, .. });
                if strict {
                    return Ok(Step::Complete(Self::transfer("return", v, Value::Nil)));
                }
                if op == Break {
                    let block = a.closure.clone();
                    if self.native_frame.is_none() && self.outer_homes.is_empty()
                        && self.iterator_blocks.is_empty()
                        && !self.stack.windows(2).any(|frames| {
                            crate::proc_support::break_target(&frames[0].frame, &frames[1].block, &block)
                        })
                        && !self.stack.iter().any(|frame| match &frame.return_to {
                            ReturnTo::ArrayInitialize(iteration) => iteration.accepts_break(&block),
                            ReturnTo::StringSubstitution(iteration) => iteration.accepts_break(&block),
                            ReturnTo::RegexpSubstitution(sub) => sub.block == block,
                            _ => false,
                        })
                    {
                        return Err(Failure::Ruby(Value::error_with_message(
                            "LocalJumpError", Value::text("break from proc-closure"),
                        )));
                    }
                    return Ok(Step::Complete(Self::transfer("break", v, block)));
                }
                let home = self
                    .state
                    .object(&a.frame)?
                    .ivars
                    .get("return_home")
                    .cloned()
                    .unwrap_or(Value::Nil);
                if home == Value::Nil {
                    return Err("saved block return needs lexical home".into());
                }
                if !self.stack.iter().any(|f| f.frame == home) && !self.outer_homes.contains(&home)
                {
                    return Err(Failure::Ruby(Value::error("LocalJumpError")));
                }
                return Ok(Step::Complete(Self::transfer("nonlocal_return", v, home)));
            }
            Exception => {
                let frame = a.frame.clone();
                let pending = self
                    .state
                    .object(&frame)?
                    .ivars
                    .get("pending")
                    .cloned()
                    .unwrap_or(Value::Nil);
                self.state = self.state.update(&frame, |frame| {
                    frame.ivars.shift_remove("pending");
                })?;
                Some(pending)
            }
            RaiseIf => {
                let pending = reg(dest)?;
                if let Some(completion) = crate::continuation_boundary::completion(pending)? {
                    return Ok(Step::Complete(completion));
                }
                None
            }
            MatchError => {
                let operand = reg(dest)?;
                let matched = self.resolve(&operand);
                match crate::branch_facts::known(self, &matched) {
                    Some(true) => None,
                    Some(false) => {
                        let class = "NoMatchingPatternError";
                        let original = self.world.constant("Object", class, false)?
                            .ok_or("pattern exception constant missing")?;
                        if self.world.decode(&original)? != Value::Class(class.into()) {
                            return Err("pattern exception constant rebound".into());
                        }
                        return Err(Failure::Ruby(Value::error_with_message(class, Value::text("pattern not matched"))));
                    }
                    None => return Ok(Step::Refine { value: matched, nil_test: false }),
                }
            }
            Enter => {
                let spec = q[0];
                let req = ((spec >> 18) & 31) as usize;
                let opt = ((spec >> 13) & 31) as usize;
                let rest = ((spec >> 12) & 1) as usize;
                let post = ((spec >> 7) & 31) as usize;
                let strict = !matches!(&a.closure, Value::Block { strict: false, .. });
                let mut args = destructured.unwrap_or_else(|| a.args.clone());
                if let Some(subject) = block_subject {
                    args[0] = subject;
                }
                let count = req + opt + rest + post;
                let accepts_keywords = spec & 126 != 0;
                if spec & (1 << 23) != 0 && a.block != Value::Nil {
                    return Err(Failure::Ruby(Value::error_with_message(
                        "ArgumentError", Value::text("no block accepted"),
                    )));
                }
                if !accepts_keywords && !a.keywords.is_empty() {
                    let pairs = a.keywords.clone();
                    if pairs.len() > crate::hash_keys::INLINE_CAPACITY
                        || pairs.iter().any(|(key, _)| crate::hash_keys::special_key(key))
                    {
                        return Err("keyword to positional conversion needs represented Hash storage".into());
                    }
                    let (hash, state) = self.state.allocate("Hash", "Hash", IndexMap::new(), vec![]);
                    self.state = state.update(&hash, |object| object.pairs = pairs)?;
                    args.push(hash);
                }
                if strict && (args.len() < req + post || (rest == 0 && args.len() > count)) {
                    // mruby reports a sole keyword dictionary in the diagnostic,
                    // even when ENTER keeps it separate for argument binding.
                    let given = args.len() + usize::from(args.is_empty() && !a.keywords.is_empty());
                    return Err(crate::exceptions::wrong_arguments(given, req + post));
                }
                if !strict && count > 1 && args.len() == 1 {
                    let subject = args[0].clone();
                    if matches!(&subject, Value::Local(id)
                        if self.state.heap.get(id).is_some_and(|object| object.kind == "Array"))
                        || matches!(&subject, Value::Saved(id) if self.world.objects[id]["kind"] == "Array")
                    {
                        args = crate::saved::activation_collection(
                            &self.state, &self.world, &subject, "Array", accepts_mutable_saved,
                        )?.data.clone();
                    } else if crate::expr::types(&subject) == Some(crate::expr::Types::ARRAY) {
                        let mut arena = self.expressions.borrow_mut();
                        let fields = if let Some(pair) = arena.pair(&subject) {
                            pair.into_iter().map(|(types, _)| types).collect()
                        } else {
                            if arena.split_result(&subject).is_none()
                                && !matches!(&subject, Value::Dynamic { id, .. }
                                    if matches!(arena.nodes[id.0 as usize], crate::expr::Expr::CaptureList { .. }))
                            {
                                return Err("runtime block destructuring requires known storage".into());
                            }
                            if rest != 0 {
                                return Err("runtime block destructuring with rest needs an Array slice".into());
                            }
                            let (element, _) = arena.element(&subject)
                                .ok_or("runtime block destructuring needs a known element type")?;
                            vec![element.union(crate::expr::Types::NIL); count]
                        };
                        args = fields.into_iter().enumerate().map(|(index, types)| {
                            arena.apply(
                                crate::expr::PureOp::ArrayAt,
                                vec![subject.clone(), Value::int(index as i64)],
                                types,
                            )
                        }).collect();
                    }
                }
                if !strict && rest == 0 {
                    args.truncate(count)
                }
                let available = post.min(args.len().saturating_sub(req));
                let front = args.len() - available;
                let mut bound = vec![Value::Nil; count];
                for j in 0..(req + opt).min(front) {
                    bound[j] = args[j].clone()
                }
                for j in 0..available {
                    bound[req + opt + rest + j] = args[front + j].clone()
                }
                if rest != 0 {
                    let start = (req + opt).min(front);
                    let (v, s) = self.state.allocate(
                        "Array",
                        "Array",
                        IndexMap::new(),
                        args[start..front].to_vec(),
                    );
                    self.state = s;
                    bound[req + opt] = v;
                }
                for (j, v) in bound.into_iter().enumerate() {
                    *a.registers.get_mut(j + 1).ok_or("argument register overflow")? = v
                }
                let mut block_slot = count + 1;
                if accepts_keywords {
                    let mut pairs: Vec<(Value, Value)> = vec![];
                    for (k, v) in &a.keywords {
                        if let Some(p) = pairs.iter_mut().find(|(q, _)| q == k) {
                            p.1 = v.clone()
                        } else {
                            pairs.push((k.clone(), v.clone()))
                        }
                    }
                    let (kw, s) = self.state.allocate("Hash", "Hash", IndexMap::new(), vec![]);
                    self.state = s.update(&kw, |o| o.pairs = pairs)?;
                    self.state = self.state.write(&a.frame, "keywords", kw.clone())?;
                    *a.registers.get_mut(block_slot).ok_or("keyword register overflow")? = kw;
                    block_slot += 1;
                }
                if block_slot < a.registers.len() {
                    a.registers[block_slot] = a.block.clone()
                }
                next = pc + 1 + opt.min(args.len().saturating_sub(req + post));
                None
            }
            KeywordPresent | KeywordArg | KeywordEnd => {
                let kw = self
                    .state
                    .object(&a.frame)?
                    .ivars
                    .get("keywords")
                    .ok_or("keyword without ENTER")?
                    .clone();
                let mut pairs = self.state.object(&kw)?.pairs.clone();
                if op == KeywordEnd {
                    if let Some((key, _)) = pairs.first() {
                        let key = key.clone();
                        let message = match key {
                            Value::Symbol(name) => Value::text(&format!("unknown keyword: {name}")),
                            Value::Nil => {
                                crate::dynamic::verify(self, "NilClass", "to_s", false)?;
                                Value::text("unknown keyword: ")
                            }
                            key => {
                                let rendered = if crate::expr::types(&key) == Some(crate::expr::Types::BYTES) {
                                    key
                                } else if let Value::Integer(number) = key {
                                    Value::text(&number.to_string())
                                } else if matches!(key, Value::Bool(_) | Value::Float(_))
                                    || crate::collection_equality::known_kind(self, &key)?.is_some()
                                {
                                    let owner = self.world.owner(&key, &self.state)?;
                                    crate::dynamic::verify(self, &owner, "to_s", false)?;
                                    crate::collection_text::known_inspection(self, &key)?
                                } else {
                                    return Err("unknown keyword needs represented key formatting".into());
                                };
                                self.expressions.borrow_mut().apply(crate::expr::PureOp::Concat,
                                    vec![Value::text("unknown keyword: "), rendered], crate::expr::Types::BYTES)
                            }
                        };
                        return Err(Failure::Ruby(Value::error_with_message("ArgumentError", message)));
                    }
                    None
                } else {
                    let name = symbols[q[1] as usize].as_str();
                    let key = Value::Symbol(name.into());
                    let i = pairs.iter().position(|(k, _)| k == &key);
                    if op == KeywordPresent {
                        Some(Value::Bool(i.is_some()))
                    } else {
                        let Some(i) = i else {
                            let message = Value::text(&format!("missing keyword: {name}"));
                            return Err(Failure::Ruby(Value::error_with_message("ArgumentError", message)));
                        };
                        let (_, v) = pairs.remove(i);
                        self.state = self.state.update(&kw, |o| o.pairs = pairs)?;
                        Some(v)
                    }
                }
            }
            ArgumentArray => {
                let spec = q[1];
                let first = ((spec >> 11) & 63) as usize;
                let rest = ((spec >> 10) & 1) as usize;
                let post = ((spec >> 5) & 31) as usize;
                let keys = spec & 16 != 0;
                let level = (spec & 15) as usize;
                let original_args = spec & (1 << 30) != 0;
                if !original_args && crate::continuation_boundary::method_entry(&self.state, a).is_none() {
                    return Err(crate::exceptions::super_without_method());
                }
                let argument = |index| {
                    if level == 0 { return reg(index); }
                    let Value::Block { frame, .. } = &a.closure else {
                        return Err(crate::exceptions::super_without_method());
                    };
                    let Some((target, _)) = crate::capture::slot(&self.state, *frame, level - 1, index)? else {
                        return Err(crate::exceptions::super_without_method());
                    };
                    if self.state.object(&target)?.data.len() <= index {
                        return Err(crate::exceptions::super_without_method());
                    }
                    let value = crate::capture::read(&self.state, *frame, level - 1, index)?;
                    Ok(Self::resolve_change(&self.state, &self.shared_saved_collections, &value).unwrap_or(value))
                };
                let mut values = (1..1 + first).map(argument).collect::<Result<Vec<_>, _>>()?;
                if rest != 0 {
                    let array = crate::saved::activation_collection(
                        &self.state, &self.world, &argument(first + 1)?, "Array", accepts_mutable_saved,
                    )?;
                    values.extend_from_slice(&array.data);
                }
                for index in first + rest + 1..first + rest + post + 1 {
                    values.push(argument(index)?);
                }
                let mut one = argument(first + rest + post + 1)?;
                let mut two = if keys {
                    argument(first + rest + post + 2)?
                } else {
                    Value::Nil
                };
                if original_args {
                    values = a.args.clone();
                    if keys {
                        two = a.block.clone()
                    } else {
                        one = a.block.clone()
                    }
                }
                let (v, s) = self
                    .state
                    .allocate("Array", "Array", IndexMap::new(), values);
                self.state = s;
                a.registers[dest + 1] = one;
                if keys {
                    a.registers[dest + 2] = two
                }
                Some(v)
            }
            BlockPush => {
                let value = Self::yield_block(&self.state, a, q[1])?;
                if value == Value::Nil {
                    return Err(Failure::Ruby(Value::error_with_message(
                        "LocalJumpError", Value::text("unexpected yield"),
                    )));
                }
                Some(value)
            }
            ObjectClass => Some(Value::Class("Object".into())),
            TargetClass => {
                let current = a.record.id;
                let target = crate::method_definitions::scope(self)?.map(|(_, owner)| owner);
                Some(Value::Class(match target {
                    Some(owner) => owner,
                    None => self.world.lexical_scope(current)?.1,
                }.into()))
            }
            GetGlobal => {
                let name = symbols[q[1] as usize].clone();
                if name == "$!" {
                    Some(crate::native_ambient::observe(&self.stack)?)
                } else {
                    if name != "$~"
                        && name != "$&"
                        && !name.strip_prefix('$').is_some_and(|s| {
                            !s.is_empty()
                                && !s.starts_with('0')
                                && s.bytes().all(|c| c.is_ascii_digit())
                        })
                    {
                        let value = crate::request_globals::read(self, &name)?;
                        self.flush()?;
                        return self.resume_value(value, dest, next);
                    }
                    let home = self
                        .state
                        .object(&a.frame)?
                        .ivars
                        .get("backref_owner")
                        .cloned()
                        .ok_or("backref owner")?;
                    let backref = match crate::regexp::read_backref(self, &home)? {
                        crate::regexp::BackrefRead::Ready(value) => value,
                        crate::regexp::BackrefRead::Refine { value, nil_test } => {
                            return Ok(Step::Refine { value, nil_test });
                        }
                    };
                    if name != "$~" && backref != Value::Nil {
                        let index = if name == "$&" {
                            0
                        } else {
                            name[1..]
                                .parse::<i64>()
                                .map_err(|_| "backreference index")?
                        };
                        crate::dynamic::verify(self, "MatchData", "__group", true)?;
                        self.flush()?;
                        return self.call(
                            backref,
                            "__group",
                            vec![Value::int(index)],
                            Value::Nil,
                            true,
                            vec![],
                            dest,
                        );
                    }
                    Some(backref)
                }
            }
            SetGlobal => {
                let name = symbols.get(q[1] as usize).ok_or("global variable name missing")?.clone();
                let value = reg(dest)?;
                self.flush()?;
                crate::request_globals::assign(self, &name, value)?;
                self.reload()?;
                self.stack.last_mut().ok_or("global assignment frame missing")?.pc = next;
                return Ok(Step::Continue);
            }
            Rescue => {
                let target = q[1] as usize;
                let (error, class) = (reg(dest)?, reg(target)?);
                let matches = self.rescue_match(&error, &class)?;
                return self.resume_value(matches, target, next);
            }
            Divide => {
                let (left, right) = (reg(dest)?, reg(dest + 1)?);
                if let Some(value) = crate::constant_float::divide_values(&left, &right)? {
                    Some(value)
                } else {
                    self.flush()?;
                    return self.call(left, "/", vec![right], Value::Nil, false, vec![], dest);
                }
            }
            GetConstant | GetQualifiedConstant => {
                let name = symbols[q[1] as usize].clone();
                let rid = a.record.id;
                let qualified = if op == GetQualifiedConstant {
                    Some(crate::namespaces::as_namespace(&reg(dest)?)?.to_owned())
                } else {
                    None
                };
                if qualified.as_deref().map_or(
                    self.world.request_constants_changed || !self.world.request_lexical.is_empty(),
                    |owner| crate::namespaces::is_local(self, owner) || self.world.request_constants_changed,
                ) {
                    self.flush()?;
                    return crate::namespaces::load(self, rid, &name, qualified.as_deref(), dest);
                }
                match self.world.read_initialized_constant(rid, &name, qualified.as_deref()) {
                    Ok(value) => Some(value),
                    Err(reason) if qualified.is_none() && crate::namespaces::singleton_constant_owner(self).is_some()
                        && reason == format!("missing constant may invoke const_missing: {name}") => {
                        self.flush()?;
                        return crate::namespaces::load(self, rid, &name, None, dest);
                    }
                    Err(reason) => return Err(reason.into()),
                }
            }
            SetConstant | SetQualifiedConstant => {
                let name = symbols.get(q[1] as usize).ok_or("constant name missing")?.clone();
                let value = reg(dest)?;
                let namespace = if op == SetQualifiedConstant {
                    crate::namespaces::as_namespace(&reg(dest + 1)?)?.to_owned()
                } else {
                    self.world.lexical_scope(a.record.id)?.1
                };
                self.flush()?;
                crate::namespaces::set(self, &namespace, &name, value)?;
                self.reload()?;
                self.stack.last_mut().ok_or("constant assignment frame missing")?.pc = next;
                return Ok(Step::Continue);
            }
            GetClassVariable | SetClassVariable => {
                let name = symbols.get(q[1] as usize).ok_or("class variable name missing")?.clone();
                let input = if op == SetClassVariable { Some(reg(dest)?) } else { None };
                let rid = a.record.id;
                let owner = crate::namespaces::class_variable_owner(self, rid)?;
                if let Some(value) = input {
                    crate::namespaces::class_variable_set(self, &owner, &name, value)?;
                    None
                } else {
                    Some(crate::namespaces::class_variable_get(self, &owner, &name)?)
                }
            }
            _ => {
                let (receiver, name, args, passed, implicit, keywords) = match op {
                    Add | Subtract | Multiply | Equal | Less | LessEqual | Greater
                    | GreaterEqual | GetIndex => {
                        let name = match op {
                            Add => "+",
                            Subtract => "-",
                            Multiply => "*",
                            Equal => "==",
                            Less => "<",
                            LessEqual => "<=",
                            Greater => ">",
                            GreaterEqual => ">=",
                            GetIndex => "[]",
                            _ => "+",
                        };
                        let right = reg(dest + 1)?;
                        (
                            reg(dest)?,
                            name.to_owned(),
                            vec![right],
                            Value::Nil,
                            false,
                            vec![],
                        )
                    }
                    StringConcat => {
                        let left = reg(dest)?;
                        let right = reg(dest + 1)?;
                        self.flush()?;
                        // Interpolation consumes only the bytes. Read the
                        // visible snapshot after checking String#to_s and
                        // the same exclusions as an encoding-name read.
                        let right = if matches!(&right, Value::Saved(id) if self.native_frame.is_some()
                            && self.world.objects[id]["kind"] == "String"
                            && self.world.objects[id]["singleton_class"].is_null()
                            && self.world.objects[id].get("class").is_none_or(|v| v == "String"))
                        {
                            crate::dynamic::verify(self, "String", "to_s", false)?;
                            self.materialize_readonly_string(&right)?
                        } else { right };
                        return match self.call(
                            right.clone(),
                            "to_s",
                            vec![],
                            Value::Nil,
                            false,
                            vec![],
                            dest + 1,
                        )? {
                            step @ (Step::Continue | Step::IteratorHash(_)) => {
                                let text = self
                                    .stack
                                    .last()
                                    .ok_or("interpolation continuation")?
                                    .registers[dest + 1]
                                    .clone();
                                let left = self.materialize(&left)?;
                                let text = self.materialize(&text)?;
                                if [&left, &text].iter().all(|value| {
                                    crate::expr::types(value) == Some(crate::expr::Types::BYTES)
                                }) && !crate::branch_facts::compatible_strings(self, &left, &text)
                                {
                                    crate::dynamic::verify(self, "String", "+", false)?;
                                    let caller = self.stack.last_mut().ok_or("interpolation continuation")?;
                                    caller.pc -= 1;
                                    caller.registers[dest + 1] = right;
                                    self.flush()?;
                                    let concat = crate::string_join::checked_concat(
                                        &mut self.expressions.borrow_mut(), left, text, dest,
                                    );
                                    // The ordered conversion must precede even
                                    // the encoding check on the two strings.
                                    return Ok(match (step, concat) {
                                        (Step::IteratorHash(action), Step::Checked { test, result, failure, destination, .. }) =>
                                            Step::CheckedHash { action, test, result, failure, destination },
                                        (_, concat) => concat,
                                    });
                                }
                                let value = self.finish_interpolation(&left, &text)?;
                                let caller = self.stack.last_mut().unwrap();
                                caller.registers[dest] = value;
                                caller.registers[dest + 1] = right;
                                Ok(step)
                            }
                            Step::Call(mut call) => {
                                call.destination = dest;
                                Ok(Step::Interpolate(call, left))
                            }
                            step @ (Step::Refine { .. } | Step::Complete(_)) => Ok(step),
                            _ => {
                                Err("interpolation to_s requires a Ruby or scalar continuation"
                                    .into())
                            }
                        };
                    }
                    AddImmediate
                    | SubtractImmediate
                    | AddImmediateLocal
                    | SubtractImmediateLocal => (
                        reg(dest)?,
                        if matches!(op, AddImmediate | AddImmediateLocal) {
                            "+"
                        } else {
                            "-"
                        }
                        .into(),
                        vec![Value::int(
                            q[if matches!(op, AddImmediateLocal | SubtractImmediateLocal) {
                                2
                            } else {
                                1
                            }],
                        )],
                        Value::Nil,
                        false,
                        vec![],
                    ),
                    GetIndexZero => (
                        reg(q[1] as usize)?,
                        "[]".into(),
                        vec![Value::int(0)],
                        Value::Nil,
                        false,
                        vec![],
                    ),
                    SetIndex => (
                        reg(dest)?,
                        "[]=".into(),
                        vec![reg(dest + 1)?, reg(dest + 2)?],
                        Value::Nil,
                        false,
                        vec![],
                    ),
                    BlockCall => {
                        let receiver = reg(dest)?;
                        let args = a
                            .registers
                            .get(dest + 1..dest + 1 + q[1] as usize)
                            .ok_or("block call registers")?;
                        if let Value::Symbol(selector) = receiver {
                            let (receiver, args) = args
                                .split_first()
                                .ok_or_else(|| Failure::Ruby(Value::error("ArgumentError")))?;
                            let receiver = receiver.clone();
                            let args = args.to_vec();
                            crate::dynamic::verify(self, "Symbol", "to_proc", false)?;
                            (
                                receiver,
                                selector.to_string(),
                                args,
                                Value::Nil,
                                false,
                                vec![],
                            )
                        } else {
                            (
                                receiver,
                                "call".into(),
                                args.to_vec(),
                                Value::Nil,
                                false,
                                vec![],
                            )
                        }
                    }
                    Send | SendZero | SendBlock | SendSelf | SendSelfZero | SendSelfBlock => {
                        let encoded = if matches!(op, SendZero | SendSelfZero) {
                            0
                        } else {
                            q[2] as usize
                        };
                        let n = encoded & 15;
                        let nk = (encoded >> 4) & 15;
                        let mut key_slot = dest + 1 + n;
                        let values = if n == 15 {
                            key_slot = dest + 2;
                            let packed = reg(dest + 1)?;
                            crate::saved::activation_collection(
                                &self.state, &self.world, &packed, "Array", accepts_mutable_saved,
                            )?.data.clone()
                        } else {
                            a.registers.get(dest + 1..dest + 1 + n)
                                .ok_or("call arguments outside activation")?.to_vec()
                        };
                        let block_slot = key_slot + if nk == 15 { 1 } else { 2 * nk };
                        let pairs = if nk == 15 {
                            crate::saved::activation_collection(
                                &self.state, &self.world, &reg(key_slot)?, "Hash", accepts_mutable_saved,
                            )?.pairs.clone()
                        } else {
                            (0..nk)
                                .map(|j| Ok((reg(key_slot + 2 * j)?, reg(key_slot + 2 * j + 1)?)))
                                .collect::<Result<_, Failure>>()?
                        };
                        let implicit = matches!(op, SendSelf | SendSelfZero | SendSelfBlock);
                        (
                            if implicit {
                                a.receiver.clone()
                            } else {
                                reg(dest)?
                            },
                            symbols[q[1] as usize].clone(),
                            values,
                            if matches!(op, SendBlock | SendSelfBlock) {
                                reg(block_slot)?
                            } else {
                                Value::Nil
                            },
                            implicit,
                            pairs,
                        )
                    }
                    Super => {
                        let entry = crate::continuation_boundary::method_entry(&self.state, a)
                            .ok_or_else(crate::exceptions::super_without_method)?;
                        let (owner, name) = entry.split_once('#').ok_or("super entry")?;
                        let owner = self.world.request_method_owners.get(&entry).cloned()
                            .unwrap_or_else(|| owner.to_owned());
                        let owner = owner.as_str();
                        let name = self.world.snapshot["method_definition_names"][&entry]
                            .as_str()
                            .unwrap_or(name)
                            .to_owned();
                        let receiver = a.receiver.clone();
                        let class = self.world.owner(&receiver, &self.state)?;
                        let chain = self.world.ancestor_chain(&class)?;
                        let index = chain
                            .iter()
                            .position(|c| c == owner)
                            .ok_or("super owner not in ancestry")?;
                        let rest = &chain[index + 1..];
                        let found =
                            self.world
                                .lookup(owner, &name, true, true, true, Some(rest))?;
                        let positional = q[1] & 15;
                        let keyword_count = q[1] >> 4;
                        let args = if positional == 15 {
                            crate::saved::activation_collection(
                                &self.state, &self.world, &reg(dest + 1)?, "Array", accepts_mutable_saved,
                            )?.data.clone()
                        } else {
                            a.registers.get(dest + 1..dest + 1 + positional as usize)
                                .ok_or("super arguments outside activation")?.to_vec()
                        };
                        let first_keyword = dest + 1 + if positional == 15 { 1 } else { positional as usize };
                        let (keywords, block_slot) = if keyword_count == 15 {
                            let source = reg(first_keyword)?;
                            let object = self.state.object(&source)?;
                            if object.kind != "Hash" { return Err("super keywords need a represented Hash".into()); }
                            (object.pairs.clone(), first_keyword + 1)
                        } else {
                            let mut pairs = Vec::new();
                            for i in 0..keyword_count as usize {
                                pairs.push((reg(first_keyword + 2 * i)?, reg(first_keyword + 2 * i + 1)?));
                            }
                            (pairs, first_keyword + 2 * keyword_count as usize)
                        };
                        let block = reg(block_slot).unwrap_or(Value::Nil);
                        if !keywords.is_empty() && found.is_none() && name != "method_missing"
                            && crate::reflection::presence_in(&self.world, rest, &name)?.0
                        {
                            return Err("super keyword arguments need an analyzed Ruby method".into());
                        }
                        if found.is_none() && name == "method_missing"
                            && rest.iter().any(|owner| owner == "Kernel" || owner == "BasicObject")
                            && rest.iter().all(|owner| self.world.snapshot["core_methods"]
                                .get(format!("{owner}#method_missing")).is_none())
                        {
                            self.flush()?;
                            let Some((selector, tail)) = args.split_first() else {
                                return Err(crate::exceptions::wrong_arguments(0, "1+"));
                            };
                            let Value::Symbol(selector) = selector else {
                                return Err("method_missing super needs a known name".into());
                            };
                            return crate::reflection::default_missing(self, receiver, &class, selector, tail.to_vec(), keywords);
                        }
                        if found.is_none()
                            && matches!(name.as_str(), "initialize_dup" | "initialize_copy")
                            && block == Value::Nil
                            && matches!(receiver, Value::Local(_))
                            && self.state.object(&receiver).is_ok_and(|object|
                                matches!(object.kind.as_str(), "Instance" | "Array" | "Hash"))
                            && rest.iter().any(|owner| owner == "Kernel")
                            && !rest.iter().any(|owner| {
                                self.world.snapshot["core_methods"].get(format!("{owner}#{name}")).is_some()
                            })
                        {
                            self.flush()?;
                            crate::dynamic::verify(self, "Kernel", &name, true)?;
                            return crate::object_copy::super_hook(self, receiver, &name, &args, dest);
                        }
                        if found.is_none()
                            && name == "respond_to?"
                            && block == Value::Nil
                            && rest.iter().any(|owner| owner == "Kernel")
                            && !rest.iter().any(|owner| {
                                self.world.snapshot["core_methods"]
                                    .get(format!("{owner}#respond_to?"))
                                    .is_some()
                            })
                        {
                            crate::dynamic::verify(self, "Kernel", &name, true)?;
                            self.flush()?;
                            return crate::reflection::respond_to(self, &receiver, &class, &args, dest);
                        }
                        if found.is_none()
                            && rest.first().is_some_and(|owner| owner == "Hash")
                            && matches!(name.as_str(), "[]" | "[]=" | "store" | "default"
                                | "key?" | "has_key?" | "include?" | "member?")
                            && block == Value::Nil
                            && (matches!(&receiver, Value::Local(id)
                                if self.state.heap.get(id).is_some_and(|object| object.kind == "Hash"))
                                || crate::runtime_hashes::identity(self, &receiver).is_some())
                        {
                            crate::dynamic::verify(self, "Hash", &name, true)?;
                            self.flush()?;
                            return self.hash_delegate(&receiver, &name, args, dest);
                        }
                        if found.is_none() && block == Value::Nil
                            && self.state.object(&receiver).is_ok_and(|o| o.kind == "StringScanner")
                            && rest.first().is_some_and(|owner| owner == "StringScanner")
                        {
                            self.flush()?;
                            if name == "initialize" {
                                return crate::string_scanner::initialize(self, &receiver, &args, &keywords, dest);
                            }
                            return crate::string_scanner::send(self, &receiver, &name, &args, &keywords, dest)?
                                .ok_or("super needs a supported StringScanner method".into());
                        }
                        if found.is_none() && name == "initialize" && block == Value::Nil && keywords.is_empty()
                            && matches!(receiver, Value::Error { .. }) && rest.iter().any(|owner| owner == "Exception")
                        {
                            let owner = rest[0].clone();
                            self.flush()?;
                            return crate::exceptions::object_send(self, &receiver, &owner, &name, &args, true, dest)?
                                .ok_or("missing native exception initializer".into());
                        }
                        if found.is_none() && name == "initialize"
                            && self.state.object(&receiver).is_ok_and(|o| o.kind == "Instance")
                            && rest.iter().all(|name| {
                                let class = &self.world.classes[name];
                                (matches!(name.as_str(), "Object" | "Kernel" | "BasicObject")
                                    || (class["builtin"] != true && class["native_base"].is_null()))
                                && !class["native_methods"].as_array().is_some_and(|xs| xs.iter().any(|x| x == "initialize"))
                                && self.world.snapshot["core_methods"].get(format!("{name}#initialize")).is_none()
                            })
                        {
                            // The remaining chain can start with included modules.
                            // No Ruby body or native initializer was found above;
                            // verify the default constructor on the root class.
                            if let Some(root) = rest.iter().find(|owner| matches!(owner.as_str(), "Object" | "BasicObject")) {
                                crate::dynamic::verify(self, root, &name, true)?;
                                if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
                                return self.resume_value(Value::Nil, dest, next);
                            }
                        }
                        let (rid, closure, entry) = if let Some((rid, saved, entry)) = found {
                            let closure = self.saved_closure(&saved, rid, &receiver, true)?;
                            (rid, closure, entry)
                        } else {
                            let body = rest
                                .iter()
                                .find_map(|ancestor| {
                                    let key = format!("{ancestor}#{name}");
                                    self.world.snapshot["core_methods"][&key]
                                        .as_u64()
                                        .map(|rid| (rid, key))
                                });
                            let Some((rid, entry)) = body else {
                                if crate::reflection::presence_in(&self.world, rest, &name)?.0 {
                                    return Err("super method needs its native operation".into());
                                }
                                self.flush()?;
                                if name != "method_missing" && self.world.lookup(&class, "method_missing", true, true, true, None)?.is_some() {
                                    return crate::reflection::invoke_missing(self, receiver, &class, &name, args, block, keywords, dest);
                                }
                                return crate::native_error_messages::missing_super(self, &receiver, &class, &name, args);
                            };
                            crate::dynamic::verify(self, &rest[0], &name, true)?;
                            (rid, Value::Nil, entry)
                        };
                        if entry.strip_prefix("Data#") == Some(name.as_str())
                            && self.world.snapshot["core_methods"][&entry].as_u64() == Some(rid)
                        {
                            self.flush()?;
                            return crate::data_values::send(self, &receiver, "Data", &name, &args, &block, &keywords, true, dest)?
                                .ok_or("Data super needs its native operation".into());
                        }
                        let call = Call {
                            rid,
                            receiver,
                            args,
                            closure,
                            block,
                            entry: Some(entry),
                            keywords,
                            destination: dest,
                        };
                        self.flush()?;
                        return Ok(Step::Call(call));
                    }
                    _ => return Err(format!("opcode not migrated: {op:?}").into()),
                };
                let link = ins.core_fixed.map(crate::core_calls::Link::Fixed)
                    .or_else(|| ins.core_operation.map(crate::core_calls::Link::Primitive));
                self.flush()?;
                if let Some(link) = link {
                    return crate::core_calls::send(self, link, receiver, &name, args, passed, keywords, dest);
                }
                let passed = crate::proc_support::coerce_block(self, passed)?;
                if implicit && passed == Value::Nil && keywords.is_empty() {
                    if let Some(step) = crate::staged_call::try_stage(self, &receiver, &name, &args, dest)? {
                        return Ok(step);
                    }
                }
                return self.call(receiver, &name, args, passed, implicit, keywords, dest);
            }
        };
        let a = self.stack.last_mut().unwrap();
        if let Some(v) = result {
            let slot = a.registers.get_mut(dest)
                .ok_or_else(|| format!("{} writes outside register window at slot {dest}", op.as_str()))?;
            *slot = v;
        }
        a.pc = next;
        if let Some((site, outcome)) = known_guard {
            crate::observed_shapes::guard(self, site, Some(outcome));
        }
        Ok(effect.map_or(Step::Continue, Step::IteratorHash))
    }
    pub(crate) fn resume_value(&mut self, value: Value, destination: usize, next: usize) -> Result<Step, Failure> {
        let caller = self.stack.last_mut().ok_or("missing instruction continuation")?;
        caller.registers[destination] = value;
        caller.pc = next;
        Ok(Step::Continue)
    }
    pub fn unwind(&mut self, completion: Completion) -> Result<Option<Completion>, Failure> {
        self.unwind_to(completion, 0)
    }
    /// Stop before applying a return or exception to the caller of an outlined region.
    pub(crate) fn unwind_to(
        &mut self,
        completion: Completion,
        boundary: usize,
    ) -> Result<Option<Completion>, Failure> {
        self.unwind_with_effect(completion, boundary, None)
    }

    /// A continuation can commit a heap update on the return edge. Keep
    /// probes without a residual graph from silently discarding the update.
    pub(crate) fn unwind_with_effect(
        &mut self,
        mut completion: Completion,
        boundary: usize,
        mut emit: Option<&mut dyn FnMut(crate::runtime_hashes::Action)>,
    ) -> Result<Option<Completion>, Failure> {
        self.handler_arrival = None;
        if let Completion::Raise(error) = &mut completion {
            crate::exceptions::capture_cause(self, error);
            crate::backtrace_values::capture(self, error)?;
        }
        loop {
            if self.stack.len() == boundary {
                return Ok(Some(completion));
            }
            self.flush()?;
            let parent_frame = self.stack.iter().rev().nth(1).map(|frame| frame.frame.clone());
            let a = self.stack.last_mut().ok_or("empty activation stack")?;
            let (value, transfer, jump) = match &completion {
                Completion::Raise(v) => (v.clone(), false, None),
                Completion::Control(v) => {
                    let jump = if let Value::Transfer { kind, target, .. } = v {
                        if kind.as_ref() == "jump" {
                            Some(target.small()? as usize)
                        } else {
                            None
                        }
                    } else {
                        None
                    };
                    (v.clone(), true, jump)
                }
                Completion::Return(v) => (
                    Value::Transfer {
                        kind: "return".into(),
                        value: Box::new(v.clone()),
                        target: Box::new(Value::Nil),
                    },
                    true,
                    None,
                ),
            };
            if let Some(i) = a.flow.handler(&a.record, a.pc, &a.handled, transfer, jump) {
                self.state = crate::continuation_boundary::HandlerArrival {
                    handler: i,
                    pending: value,
                }
                .resume(a, &self.state)?;
                self.handler_arrival = Some(i);
                return Ok(None);
            }
            if let Completion::Control(Value::Transfer {
                kind,
                target,
                value,
            }) = &completion
            {
                if kind.as_ref() == "jump" {
                    a.pc = target.small()? as usize;
                    return Ok(None);
                }
                if kind.as_ref() == "return"
                    || (kind.as_ref() == "nonlocal_return" && **target == a.frame)
                    || (kind.as_ref() == "break" && parent_frame.as_ref().is_some_and(|parent|
                        crate::proc_support::break_target(parent, &a.block, target)))
                    || (kind.as_ref() == "throw"
                        && matches!(&a.return_to, ReturnTo::Catch(tag) if tag == target.as_ref()))
                {
                    completion = Completion::Return(value.as_ref().clone());
                }
            }
            let finished = self.stack.pop().unwrap();
            if finished.record.children.is_empty() {
                // A frame with no nested code cannot be retained by a closure
                // it created. The return/handler decision above has finished.
                self.state.heap.remove(&finished.frame.local()?);
            }
            completion = match (finished.return_to, completion) {
                (ReturnTo::RackResponse, Completion::Return(value)) => {
                    if crate::rack_response::start(self, &value)? {
                        return Ok(None);
                    }
                    Completion::Return(value)
                }
                (ReturnTo::Constructor(instance), Completion::Return(_))
                | (ReturnTo::DefinitionScope { result: Some(instance), .. }, Completion::Return(_)) => {
                    Completion::Return(instance)
                }
                (ReturnTo::DefinedMethod(selector), Completion::Return(receiver)) => {
                    Completion::Return(crate::queries::defined_method(self, &receiver, &selector)?)
                }
                (ReturnTo::RespondTo, Completion::Return(value)) => {
                    Completion::Return(crate::reflection::truth(self, value))
                }
                (ReturnTo::Negate, Completion::Return(value)) => {
                    Completion::Return(self.negate(value))
                }
                (ReturnTo::DefinedMethod(_), Completion::Raise(_)) => {
                    Completion::Return(Value::Nil)
                }
                (ReturnTo::Interpolate(left), Completion::Return(text)) => {
                    Completion::Return(self.finish_interpolation(&left, &text)?)
                }
                (ReturnTo::RegexpIndex, Completion::Return(found)) if found != Value::Nil => {
                    let destination = finished
                        .destination
                        .ok_or("missing Regexp index continuation")?;
                    self.reload()?;
                    match self.call(
                        found,
                        "begin",
                        vec![Value::int(0)],
                        Value::Nil,
                        false,
                        vec![],
                        destination,
                    ) {
                        Ok(Step::Call(call)) => {
                            self.enter(call)?;
                            return Ok(None);
                        }
                        Ok(Step::Continue) => return Ok(None),
                        Err(Failure::Ruby(mut error)) => {
                            crate::exceptions::capture_cause(self, &mut error);
                            crate::backtrace_values::capture(self, &mut error)?;
                            Completion::Raise(error)
                        }
                        Err(error) => return Err(error),
                        _ => {
                            return Err("Regexp index requires a MatchData begin continuation".into())
                        }
                    }
                }
                (ReturnTo::ArrayInitialize(iteration), Completion::Return(value)) => {
                    let destination = finished.destination.ok_or("missing Array initialization continuation")?;
                    match iteration.resume(self, value, destination) {
                        Ok(Some(value)) => Completion::Return(value),
                        Ok(None) => return Ok(None),
                        Err(Failure::Ruby(mut error)) => {
                            crate::exceptions::capture_cause(self, &mut error);
                            crate::backtrace_values::capture(self, &mut error)?;
                            Completion::Raise(error)
                        }
                        Err(error) => return Err(error),
                    }
                }
                (ReturnTo::ArrayInitialize(iteration), Completion::Control(Value::Transfer {
                    kind, target, value,
                })) if kind.as_ref() == "break" && iteration.accepts_break(&target) => {
                    Completion::Return(*value)
                }
                (ReturnTo::RegexpSubstitution(sub), Completion::Return(value)) => {
                    match sub.finish(self, value, emit.take()) {
                        Ok(value) => Completion::Return(value),
                        Err(Failure::Ruby(mut error)) => {
                            crate::exceptions::capture_cause(self, &mut error);
                            crate::backtrace_values::capture(self, &mut error)?;
                            Completion::Raise(error)
                        }
                        Err(Failure::Refusal(reason)) => return Err(crate::analysis_refusal::at(self, reason)),
                        // Never retry an outer call with a predicate whose
                        // operands were defined inside this callback.
                        Err(Failure::Refine(_)) => return Err(crate::analysis_refusal::at(self,
                            "substitution needs a local frozen check on the return edge".into())),
                        Err(error) => return Err(error),
                    }
                }
                (ReturnTo::RegexpSubstitution(sub), Completion::Control(Value::Transfer {
                    kind, target, value,
                })) if kind.as_ref() == "break" && sub.block == *target => Completion::Return(*value),
                (ReturnTo::StringSubstitution(iteration), Completion::Return(value)) => {
                    let destination = finished.destination.ok_or("missing String substitution continuation")?;
                    match iteration.resume(self, value, destination) {
                        Ok(Some(value)) => Completion::Return(value),
                        Ok(None) => return Ok(None),
                        Err(Failure::Ruby(mut error)) => {
                            crate::exceptions::capture_cause(self, &mut error);
                            crate::backtrace_values::capture(self, &mut error)?;
                            Completion::Raise(error)
                        }
                        Err(error) => return Err(error),
                    }
                }
                (ReturnTo::StringSubstitution(iteration), Completion::Control(Value::Transfer {
                    kind, target, value,
                })) if kind.as_ref() == "break" && iteration.accepts_break(&target) => {
                    Completion::Return(*value)
                }
                (ReturnTo::HashEach(iteration), Completion::Return(_)) => {
                    let result = iteration.receiver.clone();
                    if self.enter_hash_iteration(
                        iteration,
                        finished.destination.ok_or("missing Hash continuation")?,
                    )? {
                        return Ok(None);
                    }
                    Completion::Return(result)
                }
                (_, completion) => completion,
            };
            if self.stack.len() == boundary {
                return Ok(Some(completion));
            }
            // The callee may have assigned a captured local in the suspended
            // caller. Restore those writes before this frame can unwind too.
            self.reload()?;
            if let Completion::Return(v) = completion {
                self.accept_return(finished.destination, v)?;
                return Ok(None);
            }
        }
    }
    fn accept_return(&mut self, destination: Option<usize>, v: Value) -> Result<(), Failure> {
        let parent = self.stack.last_mut().unwrap();
        let destination = destination.ok_or("missing continuation")?;
        if let Some(slot) = parent.registers.get_mut(destination) {
            *slot = v;
        } else if !parent.record.instructions.get(parent.pc).is_some_and(|ins| ins.op == crate::opcode::Opcode::TargetDef) {
            return Err("continuation register outside activation".into());
        }
        parent.pc += 1;
        Ok(())
    }

    // A projected sequence has already proved every normal return up to
    // this depth. A childless frame is discarded by unwind_to, so neither
    // spilling it nor reloading a forwarding temporary can be observed.
    pub(crate) fn projected_return(&mut self, depth: usize, mut value: Value) -> Result<(), Failure> {
        debug_assert!(depth > 0 && depth < self.stack.len());
        let destination = self.stack[depth].destination;
        while self.stack.len() > depth {
            let a = self.stack.pop().unwrap();
            debug_assert!(a.record.children.is_empty() && a.return_to == ReturnTo::Caller);
            self.state.heap.remove(&a.frame.local()?);
            if self.stack.len() > depth { value = self.resolve(&value); }
        }
        self.reload()?;
        self.accept_return(destination, value)
    }

    /// Finish a source-known callback without advancing the caller instruction.
    pub(crate) fn known_callback(&mut self, call: Call) -> Result<Value, Failure> {
        let boundary = self.stack.len();
        if boundary >= 64 {
            return Err(Failure::Budget("source callback exceeds nesting budget".into()));
        }
        let mut child = self.clone();
        child.flush()?;
        child.enter(call)?;
        let completion = child.run_until(boundary)?;
        if child.effects.len() != self.effects.len() {
            return Err("source callback needs an ordered runtime effect".into());
        }
        child.stack = self.stack.clone();
        child.reload()?;
        *self = child;
        match completion {
            Completion::Return(value) => self.materialize(&value).map_err(Into::into),
            Completion::Raise(error) => Err(Failure::Ruby(error)),
            Completion::Control(value) => Err(Failure::Control(value)),
        }
    }

    fn finish_interpolation(&mut self, left: &Value, text: &Value) -> Result<Value, Failure> {
        let left = self.materialize(left)?;
        let text = self.materialize(text)?;
        if [&left, &text]
            .iter()
            .any(|value| crate::expr::types(value) != Some(crate::expr::Types::BYTES))
        {
            return Err("interpolation requires String values".into());
        }
        crate::dynamic::verify(self, "String", "+", false)?;
        if let Some(value) =
            crate::dynamic::send(self, &left, "+", std::slice::from_ref(&text), false)?
        {
            return Ok(value);
        }
        let (value, state) = builtins::send(&left, "+", &[text], &self.state)?;
        self.state = state;
        Ok(value)
    }
    pub fn run(&mut self) -> Result<Completion, Failure> {
        self.run_until(0)
    }

    pub(crate) fn run_until(&mut self, boundary: usize) -> Result<Completion, Failure> {
        match self.run_until_yield(boundary, None)? {
            SourceRun::Complete(completion) => Ok(completion),
            SourceRun::Yield(..) => Err("Enumerator yield outside its active producer".into()),
        }
    }

    pub(crate) fn run_until_yield(&mut self, boundary: usize, target: Option<&Value>) -> Result<SourceRun, Failure> {
        loop {
            if crate::block_reuse::run(self, 32, None)? != 0 {
                continue;
            }
            let step = match self.step() {
                Ok(s) => s,
                Err(Failure::Ruby(e)) => Step::Complete(Completion::Raise(e)),
                Err(Failure::Control(v)) => Step::Complete(Completion::Control(v)),
                Err(Failure::Refine(value)) => Step::Refine { value, nil_test: false },
                Err(e) => return Err(e),
            };
            match step {
                Step::Continue => {}
                Step::EnumeratorYield { target: yielded_to, values, destination } => {
                    if Some(&yielded_to) != target {
                        return Err("Enumerator yield outside its active producer".into());
                    }
                    self.flush()?;
                    return Ok(SourceRun::Yield(values, destination));
                }
                Step::Checked { .. } | Step::Refine { .. } => {
                    return Err("symbolic call needs control graph".into())
                }
                Step::Host(_) => {
                    return Err("effectful Host invocation needs symbolic control graph".into())
                }
                Step::ArrayEach(_) | Step::IteratorHash(_) | Step::IteratorHashRaise(..) | Step::CheckedHash { .. } => {
                    return Err("effectful Array iteration needs symbolic control graph".into())
                }
                Step::MethodResult(c, value) => {
                    self.flush()?;
                    self.enter_with(c, ReturnTo::Constructor(value))?;
                }
                Step::DefinitionScope(c, owner, result) => {
                    self.flush()?;
                    self.enter_with(c, ReturnTo::DefinitionScope { owner, result })?;
                }
                Step::Construct(c) => {
                    let value = c.receiver.clone();
                    self.flush()?;
                    self.enter_with(c, ReturnTo::Constructor(value))?;
                }
                Step::Call(c) => {
                    self.flush()?;
                    self.enter(c)?
                }
                Step::Catch(c, tag) => {
                    self.flush()?;
                    self.enter_with(c, ReturnTo::Catch(tag))?;
                }
                Step::DefinedMethod(c, selector) => {
                    self.flush()?;
                    self.enter_with(c, ReturnTo::DefinedMethod(selector))?;
                }
                Step::RespondTo(c) => {
                    self.flush()?;
                    self.enter_with(c, ReturnTo::RespondTo)?;
                }
                Step::Negate(c) => {
                    self.flush()?;
                    self.enter_with(c, ReturnTo::Negate)?;
                }
                Step::ArrayInitialize(iteration, destination) => {
                    self.flush()?;
                    iteration.enter(self, destination)?;
                }
                Step::StringSubstitution(iteration, destination) => {
                    self.flush()?;
                    iteration.enter(self, destination)?;
                }
                Step::HashEach(iteration, destination) => {
                    self.flush()?;
                    self.enter_hash_iteration(iteration, destination)?;
                }
                Step::Interpolate(c, left) => {
                    self.flush()?;
                    self.enter_with(c, ReturnTo::Interpolate(left))?;
                }
                Step::RegexpIndex(call) => {
                    self.flush()?;
                    self.enter_with(call, ReturnTo::RegexpIndex)?;
                }
                Step::RackHeaders(_, _) | Step::RackEncode(_, _) => {
                    return Err("Rack response requires symbolic control graph".into());
                }
                Step::Complete(c) => {
                    if let Some(c) = self.unwind_to(c, boundary)? {
                        return Ok(SourceRun::Complete(c));
                    }
                }
            }
        }
    }
}
