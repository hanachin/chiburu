//! Outline an ordinary Ruby call after proving that its normal exits return
//! scalar values or private collection graphs, and leave the caller's state intact.
use crate::{
    analysis_limits::Branches,
    analysis_profile::Profile,
    arrays::project_caller,
    builtins::Failure,
    expr::{self, Expr, Expressions, PureOp, Types},
    heap_strings::{self, Modes},
    ids::NodeId,
    instance_projection::{Bindings, Slot},
    join_diagnostics::Status,
    machine::{Call, Completion, Machine},
    opcode::Opcode,
    plan::{Node, Plan},
    state::{Instance, State},
    value::Value,
};
use std::rc::Rc;

mod collection;
mod partition;

pub(crate) struct Region<'a> {
    pub(crate) boundary: usize,
    caller: &'a Machine,
    first_expression: usize,
    inherited_arrays: crate::array_facts::Facts,
    inherited_hashes: crate::hash_read_facts::Facts,
    outputs: Vec<Output>,
    normal_exits: Vec<(NodeId, Vec<ExitValue>)>,
    arguments: Vec<Value>,
    binding: Option<Bindings>,
    fields: Vec<Slot>,
    exits: Vec<(NodeId, Machine, Completion)>,
    opaque_block: bool,
    joining_returns: bool,
    return_shape: Option<collection::Shape>,
    other_shapes: Vec<partition::Group>,
    rejected: Option<&'static str>,
    references: crate::reference_scan::Scan,
}

struct Output {
    types: Types,
    alphabet: Option<std::rc::Rc<crate::constant_names::Alphabet>>,
    modes: Modes,
    bounds: Option<(i64, i64)>,
    exact: Option<Value>,
    decimal: bool,
    ordinary: Types,
    collection: Option<crate::heap_regions::Regions>,
}

struct ExitValue {
    value: Value,
    cell: Option<(Value, Value)>,
}

impl Default for Output {
    fn default() -> Self {
        Self { types: Types(0), alphabet: None, modes: Modes::default(), bounds: None, exact: None, decimal: false, ordinary: Types(0), collection: None }
    }
}

impl Output {
    fn record(
        &mut self, types: Types, modes: Modes,
        bounds: Option<(i64, i64)>, split: Option<Types>, require_static_mode: bool,
    ) -> Result<(), &'static str> {
        if self.exact.is_some() {
            return Err("outline_mixed_results");
        }
        let combined = self.types.union(types);
        self.decimal |= split.is_some();
        let ordinary = split.unwrap_or(types);
        if ordinary.contains(Types::BYTES) {
            // The wire carries the original pointer with its runtime tag.
            // Keep the exact union until an operation observes the encoding.
            let merged = self.modes.union(modes);
            if require_static_mode && !merged.only_text() && merged.singleton().is_none() {
                return Err("outline_instance_binding_encoding");
            }
            self.modes = merged;
        }
        if let Some((low, high)) = bounds {
            self.bounds = Some(self.bounds.map_or((low, high),
                |(before_low, before_high)| (before_low.min(low), before_high.max(high))));
        }
        self.types = combined;
        self.ordinary = self.ordinary.union(ordinary);
        Ok(())
    }

    fn compatible_binding(&self) -> bool {
        let represented = if self.decimal { self.types.0 & !Types::INT.0 } else { self.types.0 };
        (represented & !Types::NIL.0).count_ones() <= 1
    }

    fn uses_two_slots(&self) -> bool {
        self.decimal && !self.types.subset(Types::INT.union(Types::NIL))
    }

    fn read(&self, arena: &mut Expressions, event: u32, field: Option<usize>) -> Value {
        if let Some(value) = &self.exact {
            return value.clone();
        }
        if self.uses_two_slots() {
            let field = field.expect("decimal ivar uses two packed slots");
            let ordinary = arena.fresh(Expr::RegionValue {
                event, field: Some(field), modes: self.modes,
                alphabet: None, integer_bounds: None,
            }, Types(self.ordinary.0 & !Types::INT.0).union(Types::NIL));
            let decimal = arena.fresh(Expr::RegionValue {
                event, field: Some(field + 1), modes: Modes::default(),
                alphabet: None, integer_bounds: None,
            }, Types::OPTIONAL_BYTES);
            return crate::ivar_decimal::cell(ordinary, decimal);
        }
        if self.decimal {
            let wire = if self.types.contains(Types::NIL) { Types::OPTIONAL_BYTES } else { Types::BYTES };
            let source = arena.fresh(Expr::RegionValue {
                event, field, modes: Modes::default(), alphabet: None, integer_bounds: None,
            }, wire);
            return crate::ivar_decimal::restore(arena, source, self.types);
        }
        let value = arena.fresh(Expr::RegionValue {
            event, field, modes: self.modes,
            alphabet: self.alphabet.clone(), integer_bounds: self.bounds,
        }, self.types);
        if let Some(regions) = &self.collection {
            arena.set_heap_regions(&value, regions.clone());
        }
        value
    }
}

// A final conditional update can have several concrete exits even when
// mrbc emits just one RETURN. For example, a method can build a String,
// append a suffix conditionally and return the local. The producer may
// itself contain a block. This is only a reason to attempt the proof:
// every exit must still preserve the caller and return a private result.
fn guarded_string_tail(m: &Machine, call: &Call, record: &Rc<crate::flow::Record>) -> bool {
    let rows = &record.instructions;
    if !m.at_entry() || call.block != Value::Nil || call.args.is_empty()
        || !record.catch_handlers.is_empty() || rows.len() > 128
        || !call.args.iter().all(|v| matches!(m.resolve(v), Value::Dynamic { types: Types::BYTES, .. }))
    { return false; }
    let [prefix @ .., update, copy, ret] = rows.as_slice() else { return false };
    if ret.op != Opcode::Return || copy.op != Opcode::Move
        || copy.args.first() != ret.args.first()
        || !matches!(update.op, Opcode::Send | Opcode::SendZero | Opcode::SendSelf | Opcode::SendSelfZero)
    { return false; }
    let flow = m.flow_for(record);
    flow.valid && flow.context_known && prefix.iter().enumerate().any(|(pc, row)|
        crate::flow::conditional(&row.op) && flow.targets[pc] == Some(rows.len() - 2))
}

pub(crate) fn candidate<'a>(m: &Machine, call: &'a Call) -> Option<Target<'a>> {
    let in_reader = native_body(m);
    if (m.array_callback_depth != 0 && !in_reader)
        || call.closure != Value::Nil
        || !call.keywords.is_empty()
        || crate::activation_cycles::reenters(
            call.rid, &call.receiver,
            m.stack.iter().map(|frame| (frame.record.id, &frame.receiver)),
        )
    {
        return None;
    }
    let entry = call.entry.as_deref()?;
    let record = m.records.get(&call.rid)?;
    if m.world.snapshot["core_methods"][entry].as_u64() == Some(call.rid)
        || crate::native_blocks::formal(&call.block).is_none()
    {
        return None;
    }
    if guarded_string_tail(m, call, record) {
        return Some(Target::JoinReturns(call));
    }
    if record.instructions.len() > 64 || !record.children.is_empty() { return None; }
    if call.block != Value::Nil || record.symbols.iter().any(|name| {
        matches!(name.as_str(), "block_given?" | "throw" | "$!")
    }) {
        return (!in_reader).then_some(Target::Call(call));
    }
    // Explicit Ruby returns need no shared bytecode successor. Try the
    // isolated continuation after ordinary dispatch and source checks.
    let returning = |op: &Opcode| matches!(op, Opcode::Return | Opcode::ReturnNil
        | Opcode::ReturnTrue | Opcode::ReturnFalse | Opcode::ReturnSelf);
    let mut has_dynamic = false;
    let mut borrows_collection = false;
    // Predicates can consult the request while validating an argument
    // drawn from a heterogeneous collection. Only join if the caller
    // state and runtime write checks below prove it is safe.
    let reads_environment = call.args.contains(&Value::Environment);
    let supported_arguments = call.args.iter().all(|arg| {
        let value = m.resolve(arg);
        if value == Value::Environment { return true; }
        if reads_environment && matches!(value, Value::Dynamic { .. }) {
            has_dynamic = true;
            return true;
        }
        if borrowed_collection(m, &value) {
            borrows_collection = true;
            has_dynamic = true;
            return true;
        }
        has_dynamic |= matches!(value, Value::Dynamic { .. });
        expr::types(&value).is_some_and(|types| {
            types.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL))
        })
    });
    // Borrowed collections can escape through an exact return alias. Restrict
    // speculative joins to short readers; the exit proof still rejects
    // mutations and path-dependent reference identities.
    let short_reader = record.instructions.len() <= 32 && record.symbols.iter().all(|name|
        matches!(name.as_str(), "[]" | "key?" | "has_key?" | "include?" | "empty?" | "nil?" | "length" | "size"));
    ((m.native_frame.is_none() || in_reader) && supported_arguments && has_dynamic
        && (!borrows_collection || short_reader)
        && record.instructions.iter().any(|ins| crate::flow::conditional(&ins.op))
        && record.instructions.iter().filter(|ins| returning(&ins.op)).take(2).count() == 2)
        .then_some(Target::JoinReturns(call))
}

fn borrowed_collection(m: &Machine, value: &Value) -> bool {
    if let Value::Local(id) = value {
        return m.state.heap.get(id).is_some_and(|object| matches!(object.kind.as_str(), "Array" | "Hash"));
    }
    expr::types(value).is_some_and(|types| types.0 != 0 && types.subset(crate::heap_regions::COLLECTIONS))
}

pub(crate) fn native_body(m: &Machine) -> bool {
    m.array_callback_depth == 1 && m.native_frame.as_ref().is_some_and(|frame| frame.environment)
}

const NATIVE_EVENT_NODE_BITS: u32 = 22;
pub(crate) const NATIVE_EVENT_FUNCTIONS: usize = 1 << (31 - NATIVE_EVENT_NODE_BITS);

pub(crate) fn native_event(function: usize, slot: NodeId) -> Result<u32, &'static str> {
    if function >= NATIVE_EVENT_FUNCTIONS || slot.0 >= 1 << NATIVE_EVENT_NODE_BITS {
        return Err("native region event index exceeds its representation");
    }
    Ok((1 << 31) | ((function as u32) << NATIVE_EVENT_NODE_BITS) | slot.0)
}

// A region result names a graph node local to its native function. Entry
// graph results have no function owner and cannot be imported by a solve.
pub(crate) fn native_event_parts(event: u32) -> Option<(usize, NodeId)> {
    if event & (1 << 31) == 0 { return None; }
    let owner = (event & !(1 << 31)) >> NATIVE_EVENT_NODE_BITS;
    Some((owner as usize, NodeId(event & ((1 << NATIVE_EVENT_NODE_BITS) - 1))))
}

pub(crate) enum Target<'a> {
    Call(&'a Call),
    JoinReturns(&'a Call),
    Binding(&'a Call, Bindings),
}

pub(crate) struct Continuations {
    pub(crate) normal: Option<(NodeId, ReturnValue)>,
    pub(crate) inherited_arrays: crate::array_facts::Facts,
    pub(crate) inherited_hashes: crate::hash_read_facts::Facts,
    pub(crate) partitions: Vec<(NodeId, ReturnValue)>,
    pub(crate) abrupt: Vec<(NodeId, Machine, Completion)>,
    pub(crate) binding: Option<(Bindings, Vec<(String, Value)>)>,
}

pub(crate) enum ReturnValue {
    Scalar(Value),
    Collection(collection::Shape, Vec<Value>),
}

/// A declined optional outline falls back to interpreting the same source
/// instructions inline. Remember rejected proofs for this call site and its
/// representation modes. No values are replayed.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) struct DeclinedOutline {
    caller: u64,
    pc: usize,
    callee: u64,
    owner: String,
    kind: &'static str,
    with_block: bool,
    modes: (bool, bool, bool, bool, bool, bool, bool),
}

pub(crate) fn outline(
    plan: &mut Plan,
    slot: NodeId,
    caller: &Machine,
    target: Target<'_>,
    profile: &mut Option<Profile>,
    forks: &mut Branches,
) -> Result<Option<Continuations>, Failure> {
    let frame = caller.stack.last().ok_or("outline caller activation")?;
    let joining_returns = matches!(&target, Target::JoinReturns(_));
    let (call, binding, kind) = match target {
        Target::Call(call) | Target::JoinReturns(call) => (call, None, "source call"),
        Target::Binding(call, binding) => (call, Some(binding), "Instance binding"),
    };
    let site = (call.rid, 0);
    let source_entry = call.entry.as_deref();
    // An absent input can prove a single return where the same guard
    // has several possible exits for a present, dynamically typed input.
    let cache = caller.restart_reuse.as_ref().filter(|_| crate::recursive_methods::native_reuse_enabled()
        && !(joining_returns && call.args.contains(&Value::Environment)));
    let key = cache.and_then(|_| {
        let arena = caller.expressions.borrow();
        Some(DeclinedOutline {
            caller: frame.record.id, pc: frame.pc, callee: call.rid,
            owner: caller.world.owner(&call.receiver, &caller.state).ok()?,
            kind: if joining_returns { "return join" } else { kind },
            with_block: call.block != Value::Nil,
            modes: (caller.nested_array_domain(), arena.shared_string_writes, arena.shared_string_retags, arena.pin_string_copies,
                arena.shared_collection_freeze, caller.environment_projections, caller.value_producers),
        })
    });
    if let Some((cache, key)) = cache.zip(key.as_ref()) {
        if cache.borrow().declined_outlines.contains(key) {
            // This decision was cached under the current value-producer setting.
            caller.recursive_methods.borrow_mut().value_producer_observations += 1;
            if let Some(profile) = profile { profile.join(site, "inlined_after_costly_decline", 0); }
            return Ok(None);
        }
    }
    let (native_visits, restored_visits_at_entry) = {
        let registry = caller.recursive_methods.borrow();
        (registry.visits, registry.reuse.restored_group_visits)
    };
    let mut region = Region {
        boundary: caller.stack.len(),
        caller,
        first_expression: caller.expressions.borrow().nodes.len(),
        inherited_arrays: caller.array_facts.clone(),
        inherited_hashes: caller.iterator_hash_reads.clone(),
        outputs: Vec::new(),
        normal_exits: Vec::new(),
        arguments: call.args.iter().map(|value| caller.resolve(value)).collect(),
        binding,
        fields: Vec::new(),
        exits: Vec::new(),
        opaque_block: false,
        joining_returns,
        return_shape: None,
        other_shapes: vec![],
        rejected: None,
        references: Default::default(),
    };
    let mut callee = caller.clone();
    let native_checkpoint = caller.recursive_methods.borrow().functions.len();
    let capture = if region.binding.is_some() && caller.native_frame.is_none()
        && caller.projection_capture.is_none()
    {
        crate::projection_reads::Capture::new(&caller.state, &call.receiver)
            .map(|capture| Rc::new(std::cell::RefCell::new(capture)))
    } else { None };
    if capture.is_some() {
        callee.projection_capture = capture.clone();
    }
    callee.region_materializations = Some(Default::default());
    let mut formal = call.clone();
    formal.block = crate::native_blocks::formal(&call.block)
        .ok_or("native block proof requires a local source block")?;
    region.opaque_block = formal.block != Value::Nil;
    callee.enter_for(formal, "outline proof")?;
    let activation = callee.stack.last_mut().ok_or("outlined activation missing")?;
    crate::native_ambient::bind(activation, &caller.stack);
    let entry = plan.push(Node::Response);
    let before = plan.instruction_visits;
    let result =
        crate::symbolic::analyze_work(plan, entry, callee, profile, forks, Some(&mut region));
    if let Err(error @ (Failure::Budget(_) | Failure::SharedArrayDomain | Failure::NeedSharedStringWrites | Failure::NeedSharedStringRetags | Failure::NeedSharedCollectionFreeze | Failure::NeedSharedSavedArray(_) | Failure::NeedSharedSavedHash(..) | Failure::NeedSharedSavedCollections(_) | Failure::NeedHashCopyDomain(_) | Failure::NeedHashPromotion(..) | Failure::NeedHashBatch(_) | Failure::NeedTreePromotion(..) | Failure::NeedArrayPromotion(..) | Failure::NeedLoopInputs(_) | Failure::NeedNativeBoundary(_) | Failure::NeedProjection(_) | Failure::NeedEnvironment(_) | Failure::NeedEnvironmentBatch(_))) = result {
        return Err(error);
    }
    {
        let arena = caller.expressions.borrow();
        let escapes = |node: &Node| match node {
            Node::IteratorHash { action, .. } => match action.as_ref() {
                crate::runtime_hashes::Action::FreezeString { value, event: Some(_) } =>
                    !private_string(&arena, value, region.first_expression, &[], 0),
                _ => crate::string_mutability::node_freezes(node),
            },
            _ => crate::string_mutability::node_freezes(node),
        };
        if plan.nodes[entry.0 as usize..].iter().any(escapes) {
            region.rejected = Some("outline_string_freeze");
        }
    }
    let nodes = &plan.nodes[entry.0 as usize..];
    if (caller.expressions.borrow().shared_string_writes && crate::string_replace::outlined_nodes_may_write(
        nodes, &caller.recursive_methods.borrow().functions,
    ))
        || crate::string_replace::nodes_retag(nodes) {
        region.rejected = Some("outline_shared_string_write");
    }
    let cost = plan.instruction_visits - before;
    let (columns, aliases) = region.columns();
    let constant = if region.return_shape.is_none() && result.is_ok()
        && plan.nodes.len() == entry.0 as usize + 1 && columns.is_empty()
    {
        region.normal_exits.first().map(|(_, row)| {
            row.iter().map(|value| value.value.clone()).collect::<Vec<_>>()
        })
    } else {
        None
    };
    let partitions = region.partition_fields(plan, entry);
    let edges = partitions.is_none().then(|| region.edge_partitions()).flatten();
    let partitioned = partitions.is_some() || edges.is_some();
    // A literal handler result may be shared by multiple RegionExit
    // edges. It cannot be rewired as a separate collection-return edge.
    let literal_rescue = region.exits.iter().any(|(_, _, c)| matches!(c, Completion::Return(_)));
    let rejected = region.rejected
        .or_else(|| (literal_rescue && (region.return_shape.is_some() || partitioned))
            .then_some("outline_mixed_results"))
        .or_else(|| (!region.other_shapes.is_empty() && !partitioned).then_some("outline_mixed_results"))
        // Keep a fresh literal's bytes and identity available to subsequent
        // compile-time definitions. Direct interpretation reproduces both.
        .or_else(|| (caller.world.request_dispatch_changed && columns.len() == 1
            && region.normal_exits.len() == 1 && plan.nodes.len() == entry.0 as usize + 1
            && caller.expressions.borrow().literal_content(&region.normal_exits[0].1[columns[0]].value).is_some())
            .then_some("outline_static_literal"))
        .or_else(|| (region.joining_returns && !partitioned && region.normal_exits.len() < 2)
            .then_some("outline_single_return"))
        .or_else(|| {
            if region.joining_returns {
                crate::effect_properties::HeapWrites::region_writes(
                    nodes, &caller.recursive_methods.borrow().functions,
                ).then_some("outline_return_mutates_shared_collection")
            } else {
                None
            }
        })
        .or_else(|| ((region.binding.is_some() || region.joining_returns)
            && !region.outputs.iter().all(Output::compatible_binding))
            .then_some("outline_instance_binding_type"))
        .or_else(|| matches!(&result, Err(Failure::Refusal(_))).then_some("outline_source_refusal"))
        .or_else(|| {
            (result.is_ok() && region.normal_exits.is_empty() && region.exits.is_empty())
                .then_some("outline_no_return")
        })
        .or_else(|| {
            (!region.independent_references(&columns)).then_some("outline_instance_string_aliases")
        });
    // A collection read can introduce analysis facts on the inline path.
    // Learn the field layout before discarding that path; the native body
    // still has to prove its own receiver and borrowed-field contracts.
    if rejected == Some("outline_caller_state") {
        if let Some(capture) = &capture {
            crate::instance_projection::Projection::observe(caller, call, &capture.borrow(), true);
        }
    }
    if constant.is_some() || rejected.is_some() {
        // Dropping a speculative caller does not invalidate an independently
        // published callee. Keep only an entirely closed suffix from this
        // same arena. Never preserve bodies that depend on a pending parent.
        let registry = caller.recursive_methods.borrow();
        let discarded_work = registry.visits.saturating_sub(native_visits);
        let suffix = native_checkpoint..registry.functions.len();
        // A group restored here costs few new visits but is still expensive to
        // rebuild after rollback. Use that cost for retention and inline decisions, never for the visit budget.
        let restored_work = registry.reuse.restored_group_visits.saturating_sub(restored_visits_at_entry);
        const COSTLY_VISITS: u64 = 4096;
        let costly = !suffix.is_empty() && discarded_work.saturating_add(restored_work) >= COSTLY_VISITS;
        let closed = cache.is_some() && costly && suffix.clone().all(|id|
            crate::native_admission::proven(id, &caller.records, &registry.functions, false));
        // Preserve the budget for the optional proof across repeated failures
        // at the same site and representation. Inlining does the source work.
        const OUTLINE_RETRY_VISITS: u64 = 8;
        let inline = matches!(rejected,
            Some("outline_abrupt_block" | "outline_return_identity" | "outline_source_refusal" | "outline_single_return"))
            && (cost >= OUTLINE_RETRY_VISITS || cost != 0 && constant.is_none()
                && cache.zip(key.as_ref()).zip(rejected).is_some_and(|((cache, key), reason)| {
                    let mut cache = cache.borrow_mut();
                    let attempt = (key.clone(), reason);
                    let total = cache.outline_work.entry(attempt.clone()).or_default();
                    *total += cost;
                    let decline = *total >= OUTLINE_RETRY_VISITS;
                    if decline { cache.outline_work.remove(&attempt); }
                    decline
                }));
        // A failed return join may interpret a large body even when it
        // creates no native functions. Inline subsequent calls at this
        // site once that optional proof consumes the same work budget.
        let costly_return = joining_returns && rejected == Some("outline_caller_state") && cost >= COSTLY_VISITS;
        if constant.is_none() && (inline || costly_return
            || costly && suffix.clone().any(|id| registry.functions[id].body.is_some()))
        {
            if let (Some(cache), Some(key), Some(reason)) = (cache, key, rejected) {
                if let Some(trace) = &caller.trace_log {
                    trace.outline_declined(key.caller, key.pc, key.callee, reason, discarded_work, closed);
                }
                cache.borrow_mut().declined_outlines.insert(key);
            }
        }
        drop(registry);
        if closed {
            caller.expressions.borrow_mut().detach_after(region.first_expression);
        } else {
            caller.recursive_methods.borrow_mut().functions.truncate(native_checkpoint);
            caller.expressions.borrow_mut().truncate(region.first_expression);
        }
        forks.discard(entry);
        plan.nodes.truncate(entry.0 as usize);
        plan.native_exit_array_shapes.split_off(&entry);
        plan.native_exit_hash_keys.split_off(&entry);
        plan.rack_responses.split_off(&(entry.0 as usize));
        plan.iterator_materializations.split_off(&(entry.0 as usize));
        if let Some(mut row) = constant {
            if let Some(profile) = profile {
                profile.join(site, "outline_constant", 0);
            }
            let value = row.remove(0);
            return Ok(Some(Continuations {
                inherited_hashes: region.inherited_hashes, inherited_arrays: region.inherited_arrays,
                normal: Some((slot, ReturnValue::Scalar(value))), partitions: vec![], abrupt: vec![],
                binding: region.binding.map(|binding| {
                    let values = binding.outputs(region.fields, row);
                    (binding, values)
                }),
            }));
        }
        let reason = rejected.expect("rejected outline");
        if let Some(profile) = profile {
            profile.join(site, reason, 0);
        }
        plan.continuation_boundary_diagnostics.record(site, Status::KeepSeparate, reason, &[]);
        if let Some(details) = &mut plan.analysis_diagnostics {
            details.rejection(source_entry, site.0, reason, cost, kind);
        }
        return Ok(None);
    }
    result?;
    if partitioned {
        let mut paths = partitions.unwrap_or_default().into_iter();
        let mut edges = edges.unwrap_or_default().into_iter();
        let has_edges = edges.len() != 0;
        let first = region.return_shape.take().expect("private return shape");
        let shapes = std::iter::once(first).chain(region.other_shapes.into_iter().map(|group| group.shape));
        let mut partitions = Vec::new();
        for shape in shapes {
            let next = plan.push(Node::Response);
            let row = if let Some((slots, row)) = paths.next() {
                for node in slots { plan.nodes[node.0 as usize] = Node::Jump(next); }
                row
            } else {
                partition::wire_edges(plan, &mut caller.expressions.borrow_mut(), edges.next().unwrap(), next)
            };
            partitions.push((next, ReturnValue::Collection(shape, row)));
        }
        plan.nodes[slot.0 as usize] = Node::Jump(entry);
        let abrupt = region.exits.into_iter().map(|(edge, mut machine, completion)| {
            let next = plan.push(Node::Response);
            plan.nodes[edge.0 as usize] = Node::Jump(next);
            machine.projection_capture = caller.projection_capture.clone();
            (next, machine, completion)
        }).collect();
        let reason = if has_edges { "joined_method_return_edges" } else { "joined_method_return_partitions" };
        plan.joined_source_returns += 1;
        if let Some(joins) = &caller.native_admission.borrow().extended_continuation_joins {
            joins.set(joins.get() + 1);
        }
        plan.continuation_boundary_diagnostics.record(site, Status::Joined, reason, &[]);
        if let Some(profile) = profile { profile.join(site, reason, 0); }
        return Ok(Some(Continuations { inherited_hashes: region.inherited_hashes, inherited_arrays: region.inherited_arrays, normal: None, partitions, abrupt, binding: None }));
    }
    if let Some(capture) = capture {
        crate::instance_projection::Projection::observe(caller, call, &capture.borrow(), false);
    }
    let exact = region.outputs.first().is_some_and(|output| output.exact.is_some());
    let collection_reason = region.return_shape.as_ref().map(collection::Shape::reason);
    let direct_fields = region.select_fields(plan, entry);
    let direct = direct_fields.is_some();
    if direct {
        forks.discard(entry);
        plan.nodes.truncate(entry.0 as usize);
        plan.native_exit_array_shapes.split_off(&entry);
        plan.native_exit_hash_keys.split_off(&entry);
    }
    let (normal, binding) = if region.normal_exits.is_empty() {
        (None, None)
    } else {
        let event = caller.native_frame.as_ref().filter(|_| native_body(caller))
            .map_or(Ok(slot.0), |frame| native_event(frame.function, slot))?;
        let mut row = direct_fields.unwrap_or_else(||
            region.emit(plan, &mut caller.expressions.borrow_mut(), event, &columns, &aliases));
        let (value, binding) = if let Some(shape) = region.return_shape.take() {
            if let Some(joins) = &caller.native_admission.borrow().extended_continuation_joins {
                joins.set(joins.get() + 1);
            }
            (ReturnValue::Collection(shape, row), None)
        } else {
            let value = ReturnValue::Scalar(row.remove(0));
            let binding = region.binding.take().map(|binding| {
                let values = binding.outputs(std::mem::take(&mut region.fields), row);
                (binding, values)
            });
            (value, binding)
        };
        (Some((plan.push(Node::Response), value)), binding)
    };
    let abrupt: Vec<_> = region
        .exits
        .into_iter()
        .map(|(_, mut machine, completion)| {
            machine.projection_capture = caller.projection_capture.clone();
            (plan.push(Node::Response), machine, completion)
        })
        .collect();
    plan.nodes[slot.0 as usize] = if direct {
        Node::Jump(normal.as_ref().expect("direct field selection has normal exits").0)
    } else {
        Node::Region {
            entry,
            next: normal.as_ref().map(|(target, _)| *target),
            failures: abrupt.iter().map(|(target, _, _)| *target).collect(),
        }
    };
    if region.outputs.iter().any(|output| output.modes.contains(crate::expr::Encoding::Binary)
        && output.modes.singleton().is_none())
    {
        if let Some(joins) = &caller.native_admission.borrow().extended_continuation_joins {
            joins.set(joins.get() + 1);
        }
    }
    let reason = if binding.is_some() || region.binding.is_some() {
        "outlined_instance_binding"
    } else if let Some(reason) = collection_reason {
        reason
    } else if region.joining_returns {
        "joined_method_returns"
    } else {
        "outlined_call"
    };
    if let Some(profile) = profile {
        profile.join(site, reason, 0);
        if exact {
            profile.join(site, "outlined_exact_result", 0);
        }
    }
    plan.continuation_boundary_diagnostics.record(site, Status::Joined, reason, &[]);
    if region.joining_returns {
        plan.joined_source_returns += 1;
    }
    if exact {
        plan.continuation_boundary_diagnostics.record(site, Status::Joined, "outlined_exact_result", &[]);
    }
    if let Some(details) = &mut plan.analysis_diagnostics {
        details.selection(source_entry, site.0, kind, cost);
    }
    Ok(Some(Continuations { inherited_hashes: region.inherited_hashes, inherited_arrays: region.inherited_arrays, normal, partitions: vec![], abrupt, binding }))
}

impl Region<'_> {
    pub(crate) fn finish(
        &mut self,
        plan: &mut Plan,
        slot: NodeId,
        mut machine: Machine,
        completion: Completion,
    ) -> Result<(), Failure> {
        let mut result_slot = slot;
        let node = match completion {
            Completion::Return(value) => {
                if self.normal_exits.is_empty() { self.inherited_arrays.fields = machine.array_facts.fields.clone(); }
                self.inherited_arrays.intersect(&machine.array_facts);
                self.inherited_hashes.intersect(&machine.iterator_hash_reads);
                let value = machine.resolve(&value);
                let collection = if self.joining_returns
                    && self.caller.native_admission.borrow().extended_continuation_joins.is_some()
                {
                    collection::Shape::capture(&machine, &value, self.caller.state.next_id, self.first_expression)
                } else { None };
                let (shape, mut row) = match collection {
                    Some((shape, leaves)) => (Some(shape), leaves),
                    None => (None, vec![value]),
                };
                if self.normal_exits.is_empty() {
                    self.return_shape = shape;
                } else if self.return_shape != shape {
                    if self.return_shape.is_none() || self.binding.is_some() || !self.joining_returns {
                        return self.reject("outline_mixed_results");
                    }
                    let Some(shape) = shape else { return self.reject("outline_mixed_results") };
                    if !self.unchanged(&mut machine) {
                        return self.reject("outline_caller_state");
                    }
                    if let Some(group) = self.other_shapes.iter_mut().find(|group| group.shape == shape) {
                        group.exits.push((slot, row));
                    } else {
                        self.other_shapes.push(partition::Group { shape, exits: vec![(slot, row)] });
                    }
                    plan.nodes[slot.0 as usize] = Node::RegionReturn(Value::Nil);
                    return Ok(());
                }
                if let Some(binding) = &self.binding {
                    let Some((restored, stored)) = binding.restore(&self.caller.state, &machine) else {
                        return self.reject("outline_instance_binding_changed");
                    };
                    if !self.normal_exits.is_empty()
                        && !self.fields.iter().eq(stored.iter().map(|(field, _, _)| field))
                    {
                        return self.reject("outline_instance_binding_order");
                    }
                    let start = row.len();
                    row.resize(start + stored.len(), Value::Nil);
                    self.fields.clear();
                    for (index, (field, value, present)) in stored.into_iter().enumerate() {
                        row[start + index] = value;
                        if field.optional() {
                            row.push(present);
                        }
                        self.fields.push(field);
                    }
                    machine.state = restored;
                }
                if self.binding.is_some() {
                    let allocations = self.promote_collection(&machine, &mut row)?;
                    if !allocations.is_empty() {
                        result_slot = plan.push(Node::Response);
                        plan.nodes[slot.0 as usize] = Node::IteratorHash {
                            action: (crate::runtime_hashes::Action::FreshCollection { allocations }).into(),
                            next: result_slot,
                        };
                    }
                }
                self.record_exit(&machine, result_slot, row)?;
                if !self.unchanged(&mut machine) {
                    return self.reject("outline_caller_state");
                }
                Node::RegionReturn(Value::Nil)
            }
            completion @ Completion::Raise(_) => self.abrupt(slot, machine, completion)?,
            Completion::Control(transfer) if crate::native_transfers::known_throw(&transfer) => {
                self.abrupt(slot, machine, Completion::Control(transfer))?
            }
            Completion::Control(_) => return self.reject("outline_nonlocal_control"),
        };
        plan.nodes[result_slot.0 as usize] = node;
        Ok(())
    }

    fn promote_collection(
        &mut self, machine: &Machine, values: &mut [Value],
    ) -> Result<Vec<crate::runtime_hashes::Allocation>, Failure> {
        let mut promoted: Option<(Value, Value)> = None;
        let mut allocations = Vec::new();
        for value in values {
            let Value::Local(_) = value else { continue };
            if let Some((original, pointer)) = &promoted {
                if original != value {
                    return self.reject("outline_instance_collection_aliases");
                }
                *value = pointer.clone();
                continue;
            }
            let first_local = self.caller.state.next_id;
            match crate::fresh_result::collection(machine, value, first_local, self.first_expression) {
                Ok(Some((pointer, pending))) => {
                    promoted = Some((value.clone(), pointer.clone()));
                    *value = pointer;
                    allocations = pending;
                }
                Ok(None) | Err(Failure::Refusal(_)) => return self.reject("outline_return_identity"),
                Err(error) => return Err(error),
            }
        }
        Ok(allocations)
    }

    fn record_exit(&mut self, machine: &Machine, slot: NodeId, row: Vec<Value>) -> Result<(), Failure> {
        self.outputs.resize_with(row.len(), Output::default);
        let mut values = Vec::with_capacity(row.len());
        for (index, value) in row.into_iter().enumerate() {
            match self.record_value(machine, index, value) {
                Ok(value) => values.push(value),
                Err(reason) => return self.reject(reason),
            }
        }
        self.normal_exits.push((slot, values));
        Ok(())
    }

    fn record_value(&mut self, machine: &Machine, index: usize, value: Value) -> Result<ExitValue, &'static str> {
        // A shared binding is a compiler descriptor for an existing runtime
        // cell. Writes flow through the cell on their original edges. Return
        // the descriptor as a fact when all exits preserve that binding.
        let keeps_cell = crate::request_environment::shared(&value).is_some()
            && index.checked_sub(1).and_then(|index| self.fields.get(index))
                .and_then(|field| self.binding.as_ref()?.entry_field(&self.caller.state, field.name()))
                .map(crate::instance_projection::slot_value) == Some(&value);
        if keeps_cell {
            self.record_exact(index, &value)?;
            return Ok(ExitValue { value, cell: None });
        }
        let binding = self.binding.is_some();
        let mut bounds = None;
        let mut cell = None;
        let mut value = value;
        let types = expr::types(&value);
        if (binding || self.joining_returns) && types.is_some_and(|types| types.contains(Types::INT)) {
            if let Some((represented, range)) = crate::instance_projection::integer_value(machine, &value) {
                value = represented;
                bounds = Some(range);
            }
        }
        if binding && index != 0 && bounds.is_none() && (types.is_none() || types.is_some_and(|ty| ty.contains(Types::INT))) {
            let mut arena = machine.expressions.borrow_mut();
            let (ordinary, decimal) = crate::ivar_decimal::split(&mut arena, &value)
                .ok_or("outline_instance_integer_representation")?;
            if decimal != Value::Nil {
                let ordinary_types = expr::types(&ordinary).ok_or("outline_instance_binding_type")?;
                if ordinary_types.contains(Types::INT) {
                    return Err("outline_instance_integer_representation");
                }
                drop(arena);
                if ordinary_types.contains(Types::BYTES) && self.return_type(machine, &ordinary).is_none() {
                    let entry_value = self.binding.as_ref().is_some_and(|binding| {
                        self.fields.get(index - 1)
                            .and_then(|field| binding.entry_field(&self.caller.state, field.name()))
                            .map(crate::instance_projection::slot_value) == Some(&value)
                    });
                    if !entry_value {
                        return Err("outline_return_identity");
                    }
                }
                cell = Some((ordinary, decimal));
            } else if types.is_some_and(|ty| ty.contains(Types::INT)) {
                return Err("outline_instance_integer_representation");
            }
        }
        if binding && index == 0 && bounds.is_none() && types.is_some_and(|ty| ty.contains(Types::INT)) {
            let digits = crate::ivar_decimal::snapshot(&mut machine.expressions.borrow_mut(), &value)
                .ok_or("outline_instance_integer_representation")?;
            cell = Some((Value::Nil, digits));
        }
        if bounds.is_none() && cell.is_none() && self.exact_candidate(&value) {
            self.record_exact(index, &value)?;
        } else {
            let (types, modes, split) = if let Some((ordinary, _)) = &cell {
                let types = expr::types(ordinary).ok_or("outline_instance_binding_type")?;
                let arena = machine.expressions.borrow();
                (expr::types(&value).unwrap_or(types.union(Types::INT)), heap_strings::expression_modes(&arena, ordinary, 32), Some(types))
            } else if bounds.is_some() {
                (Types::INT.union(types.unwrap_or(Types::INT)), Modes::default(), None)
            } else if binding && types.is_some_and(|types| types.contains(crate::heap_regions::COLLECTIONS)) {
                let types = types.ok_or("outline_instance_binding_type")?;
                let arena = machine.expressions.borrow();
                let regions = arena.heap_regions(&value).ok_or("outline_return_identity")?;
                let output = &mut self.outputs[index];
                output.collection = Some(output.collection.as_ref().map_or_else(
                    || regions.clone(), |previous| previous.join(regions),
                ));
                (types, Modes::default(), None)
            } else {
                let (types, modes) = self.return_type(machine, &value).ok_or("outline_return_identity")?;
                (types, modes, None)
            };
            let require_static_mode = (binding || self.joining_returns)
                && self.caller.native_admission.borrow().extended_continuation_joins.is_none();
            // A nil exit does not invalidate the alphabet on the non-nil arm.
            // An unknown or different String exit must invalidate the proof.
            let output = &mut self.outputs[index];
            if types.contains(Types::BYTES) {
                let arena = machine.expressions.borrow();
                let alphabet = if arena.mutable_string_content(&value) { None }
                    else { crate::constant_names::alphabet(&arena, &value, 0) };
                if !output.types.contains(Types::BYTES) {
                    output.alphabet = alphabet.map(Into::into);
                } else if output.alphabet.as_deref() != alphabet.as_ref() {
                    output.alphabet = None;
                }
            }
            output.record(types, modes, bounds, split, require_static_mode)?;
        }
        Ok(ExitValue { value, cell })
    }

    fn record_exact(&mut self, index: usize, value: &Value) -> Result<(), &'static str> {
        let output = &mut self.outputs[index];
        if output.types != Types(0) || output.exact.as_ref().is_some_and(|prior| prior != value) {
            return Err("outline_mixed_results");
        }
        output.exact = Some(value.clone());
        Ok(())
    }

    // A branch on a raw request field is stable even after the Rack environment
    // changes. Immediate Ruby values can therefore be selected at their use.
    fn select_fields(&self, plan: &Plan, entry: NodeId) -> Option<Vec<Value>> {
        if self.return_shape.is_none() || !self.exits.is_empty() || self.normal_exits.len() != 2
            || plan.nodes.len() != entry.0 as usize + 3 {
            return None;
        }
        let Node::Branch { test, yes, no } = plan.get(entry) else { return None };
        let mut arena = self.caller.expressions.borrow_mut();
        if !crate::expr::stable_request_test(&arena, test) { return None; }
        let row = |id| self.normal_exits.iter().find(|(slot, _)| *slot == id).map(|(_, r)| r);
        let (yes, no) = (row(*yes)?, row(*no)?);
        if !yes.iter().chain(no).all(|v| v.cell.is_none() && matches!(v.value,
            Value::Nil | Value::Bool(_) | Value::Integer(_))) {
            return None;
        }
        yes.iter().zip(no).map(|(y, n)| arena.select(test.clone(), y.value.clone(), n.value.clone()).ok()).collect()
    }

    // After coalescing identical columns, check the remaining identities on
    // each edge. A different allocation site on one path cannot disambiguate
    // aliases on another. A collection could contain any of the Strings.
    fn independent_references(&self, columns: &[usize]) -> bool {
        // The slot selected by a guard, or its encoding annotation, is not
        // an allocation. Follow it to the constructor that owns the identity.
        fn allocation<'a>(arena: &'a Expressions, mut value: &'a Value, first: usize) -> Option<crate::ids::ExprId> {
            for _ in 0..64 {
                let Value::Dynamic { id, .. } = value else { break };
                if (id.0 as usize) < first { break; }
                match &arena.nodes[id.0 as usize] {
                    Expr::Snapshot { value: inner, .. } | Expr::Encoded { value: inner, .. }
                    | Expr::KnownBytes { value: inner, .. } => value = inner,
                    Expr::Copy { .. } | Expr::StringRange { .. }
                    | Expr::Apply { op: PureOp::Slice, .. } => return Some(*id),
                    _ => break,
                }
            }
            None
        }
        let references = columns.iter().copied().filter(|&index| {
            let output = &self.outputs[index];
            output.types.contains(Types::BYTES) || output.collection.is_some()
        });
        if references.clone().nth(1).is_none() { return true; }
        if references.clone().any(|i| self.outputs[i].collection.is_some() || self.outputs[i].decimal) {
            return false;
        }
        let arena = self.caller.expressions.borrow();
        self.normal_exits.iter().all(|(_, row)| {
            let mut identities = std::collections::BTreeSet::new();
            references.clone().all(|i| {
                let value = &row[i].value;
                *value == Value::Nil || allocation(&arena, value, self.first_expression)
                    .is_some_and(|id| identities.insert(id))
            })
        })
    }

    fn columns(&mut self) -> (Vec<usize>, Vec<(usize, usize)>) {
        let Some((_, first)) = self.normal_exits.first() else { return (vec![], vec![]) };
        let mut columns: Vec<usize> = Vec::new();
        let mut aliases = Vec::new();
        for index in 0..self.outputs.len() {
            let output = &mut self.outputs[index];
            let value = &first[index].value;
            if matches!(value, Value::Nil | Value::Bool(_) | Value::Integer(_))
                && !output.decimal && self.normal_exits.iter().all(|(_, row)| row[index].value == *value)
            {
                output.exact = Some(value.clone());
            }
            if output.exact.is_some() {
                continue;
            }
            let two_slots = output.uses_two_slots();
            if let Some(&existing) = columns.iter().find(|&&existing| {
                two_slots == self.outputs[existing].uses_two_slots()
                    && self.normal_exits.iter().all(|(_, row)| row[index].value == row[existing].value)
            }) {
                aliases.push((index, existing));
            } else {
                columns.push(index);
            }
        }
        (columns, aliases)
    }

    fn emit(
        &mut self, plan: &mut Plan, arena: &mut Expressions, event: u32,
        columns: &[usize], aliases: &[(usize, usize)],
    ) -> Vec<Value> {
        let slots = columns.iter().map(|&index| if self.outputs[index].uses_two_slots() { 2 } else { 1 }).sum::<usize>();
        for (slot, row) in std::mem::take(&mut self.normal_exits) {
            let mut wire = Vec::with_capacity(slots);
            for &index in columns {
                let value = &row[index];
                let output = &self.outputs[index];
                if output.uses_two_slots() {
                    let (ordinary, decimal) = value.cell.clone().unwrap_or_else(|| {
                        if expr::types(&value.value).is_some_and(|ty| ty.contains(Types::INT)) {
                            (Value::Nil, crate::ivar_decimal::digits(arena, value.value.clone()))
                        } else {
                            (value.value.clone(), Value::Nil)
                        }
                    });
                    wire.extend([ordinary, decimal]);
                } else if output.decimal {
                    wire.push(value.cell.as_ref().map(|(_, decimal)| decimal.clone())
                        .unwrap_or_else(|| crate::ivar_decimal::digits(arena, value.value.clone())));
                } else {
                    wire.push(value.value.clone());
                }
            }
            let value = match wire.len() {
                0 => Value::Nil,
                1 => wire.pop().unwrap(),
                _ => arena.intern(Expr::RegionPack { items: wire }, Types::ARRAY),
            };
            plan.nodes[slot.0 as usize] = Node::RegionReturn(value);
        }
        let mut values = self.outputs.iter().map(|output| output.exact.clone().unwrap_or(Value::Nil)).collect::<Vec<_>>();
        let mut field = 0;
        for &index in columns {
            let output = &self.outputs[index];
            values[index] = output.read(arena, event, (slots > 1).then_some(field));
            field += if output.uses_two_slots() { 2 } else { 1 };
        }
        for &(index, existing) in aliases {
            values[index] = values[existing].clone();
        }
        values
    }

    // A rescue that only tests the exception class and returns a literal
    // does not expose the payload. Interpret the actual handler, including
    // its constant lookup, and require a single protected interval.
    fn rescue_literal(&mut self, machine: &Machine, completion: &Completion) -> Option<Value> {
        use crate::machine::Step;
        if !self.joining_returns || self.caller.native_frame.is_some()
            || !matches!(completion, Completion::Raise(_)) || machine.stack.len() != self.boundary
        { return None; }
        let frame = machine.stack.last()?;
        if frame.record.catch_handlers.len() != 1 || frame.record.catch_handlers[0].kind != 0
            || !frame.record.children.is_empty() || frame.closure != Value::Nil
            || frame.flow.handler(&frame.record, frame.pc, &frame.handled, false, None).is_none()
        { return None; }
        let mut probe = machine.clone();
        if !self.unchanged(&mut probe) { return None; }
        let mut probe = machine.clone();
        probe.unwind_to(completion.clone(), self.boundary - 1).ok()?;
        probe.handler_arrival.take()?;
        for _ in 0..16 {
            let current = probe.stack.last()?;
            let row = current.record.instructions.get(current.pc)?;
            if !matches!(row.op, Opcode::Exception | Opcode::GetConstant | Opcode::Rescue
                | Opcode::JumpIf | Opcode::JumpNot | Opcode::Jump | Opcode::LoadFalse
                | Opcode::LoadTrue | Opcode::LoadNil | Opcode::Return | Opcode::ReturnFalse
                | Opcode::ReturnTrue | Opcode::ReturnNil)
                || row.core_fixed.is_some() || row.core_operation.is_some() || row.aot_jump_target.is_some()
            { return None; }
            match probe.step().ok()? {
                Step::Continue => {}
                Step::Complete(Completion::Control(Value::Transfer { kind, value, .. }))
                    if kind.as_ref() == "return" && probe.effects.is_empty()
                        && matches!(&*value, Value::Nil | Value::Bool(_)) => return Some(*value),
                _ => return None,
            }
        }
        None
    }

    fn abrupt(&mut self, slot: NodeId, mut machine: Machine, completion: Completion) -> Result<Node, Failure> {
        if self.opaque_block {
            return self.reject("outline_abrupt_block");
        }
        if !machine.effects.is_empty() {
            return self.reject("outline_caller_effects");
        }
        if let Some(value) = self.rescue_literal(&machine, &completion) {
            if let Some(index) = self.exits.iter().position(|(_, _, c)| matches!(c, Completion::Return(v) if v == &value)) {
                return Ok(Node::RegionExit(index));
            }
            let index = self.exits.len();
            self.exits.push((slot, self.caller.clone(), Completion::Return(value)));
            return Ok(Node::RegionExit(index));
        }
        let materialized = machine.region_materializations.take().unwrap();
        if let Some(mut parent) = self.caller.region_materializations.clone() {
            parent.extend(materialized);
            machine.region_materializations = Some(parent);
        }
        let index = self.exits.len();
        self.exits.push((slot, machine, completion));
        Ok(Node::RegionExit(index))
    }

    fn reject<T>(&mut self, reason: &'static str) -> Result<T, Failure> {
        self.rejected = Some(reason);
        Err(reason.into())
    }

    fn exact_candidate(&self, value: &Value) -> bool {
        match value {
            Value::Integer(_) | Value::Symbol(_) | Value::Environment | Value::Saved(_) | Value::Class(_) => true,
            Value::Error { .. } => self.arguments.contains(value),
            Value::Local(id) => self.joining_returns && self.caller.state.heap.contains_key(id)
                && self.arguments.contains(value),
            Value::Dynamic { id, types } => {
                (id.0 as usize) < self.first_expression
                    && (types.contains(Types::BYTES) || self.joining_returns
                        && borrowed_collection(self.caller, value))
                    && self.arguments.contains(value)
            }
            _ => false,
        }
    }

    fn unchanged(&mut self, machine: &mut Machine) -> bool {
        if !machine.effects.is_empty() || machine.types != self.caller.types {
            return false;
        }
        let entry = &self.caller.state;
        let arena = machine.expressions.borrow();
        let state = &mut machine.state;
        let Some(public_strings) = discard_materializations(
            entry,
            state,
            machine.region_materializations.as_ref().unwrap(),
        ) else {
            return false;
        };
        let private = |value: &Value| {
            private_string(&arena, value, self.first_expression, &public_strings, 0)
        };
        state.aliases.retain(|value, _| !private(value));
        state.frozen_bytes.retain(|value| !private(value));
        if self.joining_returns && self.return_shape.is_none() && self.outputs.iter()
            .all(|o| o.exact.is_none() && o.types.subset(Types::BOOL.union(Types::NIL))) {
            // A boolean predicate does not export the borrowed strings it
            // reads. Preserve escape marks on every incoming identity.
            state.escaped_bytes.retain(|value| !matches!(value, Value::Dynamic { id, .. }
                if id.0 as usize >= self.first_expression && (private(value) || arena.shared_string(value, 64))));
        }
        project_caller(entry, state, &mut self.references) == *entry
    }

    fn return_type(&self, machine: &Machine, value: &Value) -> Option<(Types, Modes)> {
        let types = expr::types(value)?;
        let arena = machine.expressions.borrow();
        if types.contains(Types::BYTES) {
            let public = materialized_strings(machine);
            if !private_string(&arena, value, self.first_expression, &public, 0)
                || frozen_result(&arena, value, &machine.state)
            {
                return None;
            }
        }
        (types != Types(0) && types.subset(Types::OPTIONAL_BYTES.union(Types::BOOL)))
            .then(|| (types, heap_strings::expression_modes(&arena, value, 32)))
    }
}

pub(crate) fn discard_materializations(
    entry: &State,
    state: &mut State,
    materializations: &Materializations,
) -> Option<Vec<Value>> {
    let mut public_strings = Vec::new();
    for (id, materialized) in materializations {
        let key = Value::Saved(*id);
        if entry.aliases.contains_key(&key) || state.aliases.get(&key) != Some(&materialized.value)
        {
            return None;
        }
        match &materialized.object {
            Some(object) => {
                let Value::Local(local) = materialized.value else {
                    return None;
                };
                if state.heap.get(&local) != Some(object)
                    || state.frozen.contains(&local) != materialized.frozen
                    || state.runtime_arrays.contains_key(&local)
                    || state.runtime_hashes.contains_key(&local)
                    || state.escaped_arrays.contains(&local)
                {
                    return None;
                }
            }
            None => {
                let value = &materialized.value;
                if state.aliases.contains_key(value)
                    || state.frozen_bytes.contains(value) != materialized.frozen
                    || state.escaped_bytes.contains(value)
                {
                    return None;
                }
                state.frozen_bytes.remove(value);
                public_strings.push(value.clone());
            }
        }
        state.aliases.remove(&key);
    }
    Some(public_strings)
}

/// A discarded materialization must still have exactly its initialized state.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Materialization {
    value: Value,
    object: Option<Rc<Instance>>,
    frozen: bool,
}
pub(crate) type Materializations = im_rc::HashMap<u64, Materialization>;

pub(crate) fn materialized_strings(machine: &Machine) -> Vec<Value> {
    machine
        .region_materializations
        .iter()
        .flat_map(|items| items.values())
        .filter(|item| item.object.is_none())
        .map(|item| item.value.clone())
        .collect()
}

pub(crate) fn record_materialization(m: &mut Machine, saved: u64, value: &Value, frozen: bool) {
    if let Some(materializations) = &mut m.region_materializations {
        let object = value.local().ok().map(|id| m.state.heap[&id].clone());
        materializations.insert(
            saved,
            Materialization {
                value: value.clone(),
                object,
                frozen,
            },
        );
    }
}

pub(crate) fn private_string(
    arena: &Expressions,
    value: &Value,
    first: usize,
    public: &[Value],
    depth: usize,
) -> bool {
    if *value == Value::Nil {
        return true;
    }
    let Value::Dynamic { id, .. } = value else {
        return false;
    };
    if depth >= 64
        || arena.saved_strings.contains(id)
        || (id.0 as usize) < first
        || public
            .iter()
            .any(|other| matches!(other, Value::Dynamic { id: other, .. } if other == id))
    {
        return false;
    }
    let private = |value| private_string(arena, value, first, public, depth + 1);
    match &arena.nodes[id.0 as usize] {
        // Scanner slices and other owned results are independent of
        // the source. A loop can carry edits through their original slot.
        Expr::HashReadSlot { owned_string: true, .. }
        | Expr::Copy { .. }
        | Expr::MatchCapture { .. }
        | Expr::Apply {
            op: PureOp::Slice | PureOp::Concat | PureOp::StringDeleteEdge { .. } | PureOp::StringRepeat | PureOp::JoinEncodingError | PureOp::Downcase | PureOp::Upcase
                | PureOp::CapitalizeAscii | PureOp::SwapcaseAscii | PureOp::UnicodeCase { .. }
                | PureOp::Strip | PureOp::LStrip | PureOp::RStrip,
            ..
        }
        | Expr::StringRange { .. }
        | Expr::DiagnosticText { .. }
        | Expr::TranslateAscii { .. }
        | Expr::RegionValue { .. }
        | Expr::NativeValue { field: 0, fresh_string: true, .. }
        | Expr::EachValue { shared: false, .. }
        | Expr::HostSlot { .. }
        | Expr::Encoded { value: Value::Bytes(_), .. } => true,
        // The Integer arm of the scalar formatter allocates a fresh String.
        // Other arms can return the input or a shared frozen constant.
        Expr::Apply { op: PureOp::ToString, args } =>
            matches!(args.as_slice(), [value] if expr::types(value) == Some(Types::INT)),
        Expr::Apply { op: PureOp::ArrayAt, args } if args[1] == Value::int(0) =>
            substitution_subject(arena, &args[0]).is_some_and(private),
        Expr::WireField { value, index, .. } => {
            if *index == 0 {
                if let Some(subject) = substitution_subject(arena, value) {
                    return private(subject);
                }
            }
            let Value::Dynamic { id, .. } = value else {
                return false;
            };
            matches!(
                arena.nodes[id.0 as usize],
                Expr::HostSlot { .. } | Expr::WireField { .. }
            ) && private(value)
        }
        Expr::Encoded { value, .. } | Expr::KnownBytes { value, .. }
        | Expr::Snapshot { value, .. } => private(value),
        Expr::Select { yes, no, .. } => private(yes) && private(no),
        _ => false,
    }
}

// Both the aggregate read and the lowered wire field may retain
// the subject's identity when the substitution has no match.
fn substitution_subject<'a>(arena: &'a Expressions, value: &Value) -> Option<&'a Value> {
    let Value::Dynamic { id, .. } = value else { return None };
    match &arena.nodes[id.0 as usize] {
        Expr::TableSubstitute { value, .. }
        | Expr::FirstSubstitute { value, .. }
        | Expr::HexSubstitute { value } => Some(value),
        _ => None,
    }
}

pub(crate) fn frozen_result(arena: &Expressions, value: &Value, state: &State) -> bool {
    if state.frozen_bytes.contains(value) {
        return true;
    }
    let Value::Dynamic { id, .. } = value else {
        return false;
    };
    match &arena.nodes[id.0 as usize] {
        Expr::Snapshot { frozen: true, .. } | Expr::FiniteStringLookup { .. } => true,
        Expr::Encoded { value, .. } | Expr::KnownBytes { value, .. }
        | Expr::Snapshot { value, .. } => frozen_result(arena, value, state),
        Expr::Apply { op: PureOp::ArrayAt, args } if args[1] == Value::int(0) =>
            substitution_subject(arena, &args[0]).is_some_and(|v| frozen_result(arena, v, state)),
        Expr::WireField { value, index: 0, .. } =>
            substitution_subject(arena, value).is_some_and(|v| frozen_result(arena, v, state)),
        Expr::Select { yes, no, .. } => {
            frozen_result(arena, yes, state) || frozen_result(arena, no, state)
        }
        _ => false,
    }
}

#[cfg(test)]
mod encoding_tests {
    use super::*;
    use crate::expr::Encoding;

    #[test]
    fn substitution_aggregate_preserves_borrowed_and_frozen_subjects_on_a_miss() {
        let mut arena = Expressions::default();
        let subject = arena.fresh_copy(Value::text("x"));
        let pair = arena.intern(Expr::TableSubstitute {
            value: subject.clone(), table: Value::text(""), line_start: false,
        }, Types::ARRAY);
        let result = arena.intern(Expr::Apply {
            op: PureOp::ArrayAt, args: vec![pair.clone(), Value::int(0)],
        }, Types::BYTES);
        let other = arena.intern(Expr::Apply {
            op: PureOp::ArrayAt, args: vec![pair, Value::int(1)],
        }, Types::INT);
        assert!(private_string(&arena, &result, 0, &[], 0));
        assert!(!private_string(&arena, &result, 0, std::slice::from_ref(&subject), 0));
        assert!(!private_string(&arena, &other, 0, &[], 0));
        let mut state = State::default();
        state.frozen_bytes.insert(subject);
        assert!(frozen_result(&arena, &result, &state));
        assert!(!frozen_result(&arena, &other, &state));
    }

    #[test]
    fn returned_string_keeps_only_the_possible_encodings() {
        for pair in [[Encoding::Utf8, Encoding::Binary], [Encoding::Binary, Encoding::Utf8]] {
            let mut output = Output::default();
            for mode in pair {
                output.record(Types::BYTES, Modes::one(mode), None, None, false).unwrap();
            }
            let mut arena = Expressions::default();
            let value = output.read(&mut arena, 0, None);
            let copy = arena.fresh_copy(value);
            assert_eq!(arena.encoding(&copy), None);
            assert_eq!(heap_strings::expression_modes(&arena, &copy, 32),
                Modes::one(Encoding::Utf8).union(Modes::one(Encoding::Binary)));
        }
    }

    #[test]
    fn mixed_text_binding_retains_its_tag_across_a_region_and_copy() {
        let mut output = Output::default();
        for mode in [Encoding::Utf8, Encoding::Ascii] {
            output.record(Types::BYTES, Modes::one(mode), None, None, true).unwrap();
        }
        let mut arena = Expressions::default();
        let value = output.read(&mut arena, 0, None);
        let copy = arena.fresh_copy(value);
        assert_eq!(arena.encoding(&copy), None);
        assert!(heap_strings::expression_modes(&arena, &copy, 32).only_text());
        assert!(output.record(Types::BYTES, Modes::one(Encoding::Binary), None, None, true).is_err());
    }
}
