//! Native control-flow graph. A continuation has one identity and can be shared.
use crate::{
    ids::{ExprId, FunctionId, LoopId, NodeId},
    machine::Completion,
    state::State,
    value::Value,
};
use std::collections::BTreeMap;
use std::rc::Rc;
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Effect {
    Barrier,
    HeapSet {
        target: Value,
        key: Value,
        value: Value,
    },
    Call {
        function: FunctionId,
        receiver: Value,
        args: Vec<Value>,
    },
}
#[derive(Clone, Debug)]
pub struct Exit {
    pub completion: Completion,
    pub state: State,
    pub effects: Vec<Effect>,
}
#[derive(Clone, Debug)]
pub enum Node {
    Exit(Rc<Exit>),
    Response,
    TextResult(Option<Value>),
    Jump(NodeId),
    RackHeaders { hash: Value, success: NodeId, failure: NodeId },
    RackEncode { success: NodeId, failure: NodeId, invalid_name: NodeId },
    RackResult(NodeId),
    RegionReturn(Value),
    RegionExit(usize),
    Region {
        entry: NodeId,
        next: Option<NodeId>,
        failures: Vec<NodeId>,
    },
    Host {
        call: Rc<crate::host::Invocation>,
        success: NodeId,
        error: NodeId,
        range: NodeId,
    },
    Branch {
        test: Value,
        yes: NodeId,
        no: NodeId,
    },
    ArrayEach {
        iteration: Rc<ArrayEach>,
        next: NodeId,
        failures: Vec<NodeId>,
    },
    IteratorHash {
        action: Rc<crate::runtime_hashes::Action>,
        next: NodeId,
    },
    Loop {
        id: LoopId,
        array: Value,
        reverse: bool,
        body: NodeId,
        next: NodeId,
    },
    LoopNext {
        id: LoopId,
        state: Rc<State>,
        effects: Vec<Effect>,
    },
}
/// Where a successful yield stores its result. A filter can lag behind
/// the read cursor, leaving the as-yet unvisited suffix intact.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InPlace { Map, Filter }

#[derive(Clone, Debug)]
pub struct ArrayEach {
    pub array: Value,
    pub hash_input: bool,
    pub shared_array_input: bool,
    pub reverse: bool,
    pub in_place: Option<InPlace>,
    pub indexed: bool,
    pub input_start: Option<Value>,
    pub hash: Option<HashInitializer>,
    pub collect: bool,
    pub shared_output: bool,
    pub parameter: ExprId,
    pub root: NodeId,
    pub nodes: Vec<EachNode>,
}

impl ArrayEach {
    pub(crate) fn source_loop_initial(&self) -> Option<&[Value]> {
        match &self.array {
            Value::Record(tag, values) if tag.as_ref() == "while initial registers" => Some(values),
            _ => None,
        }
    }

    pub(crate) fn walk_nodes(&self, visit: &mut impl FnMut(&EachNode)) {
        for node in &self.nodes {
            visit(node);
            if let EachNode::Loop { iteration, .. } = node {
                iteration.walk_nodes(visit);
            }
        }
    }
}
#[derive(Clone, Debug)]
pub enum HashInitializer {
    New(Vec<Value>),
    NewParams(Vec<Value>),
    NewIndifferent(Vec<Value>),
    Existing(Value),
}

#[derive(Clone, Debug)]
pub enum EachNode {
    Jump(NodeId),
    Advance {
        append: Option<Value>,
        cursor: Option<Value>,
    },
    Stop {
        index: usize,
        value: Option<Value>,
        append: Option<Value>,
        cursor: Option<Value>,
    },
    Invalid,
    Hash {
        action: Rc<crate::runtime_hashes::Action>,
        next: NodeId,
    },
    Loop {
        iteration: Rc<ArrayEach>,
        next: NodeId,
        failures: Vec<NodeId>,
    },
    Host {
        call: Rc<crate::host::Invocation>,
        success: NodeId,
        error: NodeId,
        range: NodeId,
    },
    Branch {
        test: Value,
        yes: NodeId,
        no: NodeId,
    },
}
#[derive(Clone, Debug, Default)]
pub struct Plan {
    pub string_export: Option<String>,
    pub(crate) runtime_classes: crate::runtime_classes::RuntimeClasses,
    pub(crate) native_exit_array_shapes: BTreeMap<NodeId, crate::array_facts::Shape>,
    pub(crate) native_exit_hash_keys: BTreeMap<NodeId, crate::hash_read_facts::Keys>,
    pub(crate) native_functions: Vec<crate::recursive_methods::Function>,
    pub native_body_reuse: Option<serde_json::Value>,
    pub(crate) ordered_hash_iterations: Vec<crate::hash_iteration_effects::Proof>,
    pub hash_promotion_guards: std::collections::BTreeSet<ExprId>,
    pub nodes: Vec<Node>,
    pub root: Option<NodeId>,
    pub(crate) rack_responses: BTreeMap<usize, Option<crate::application::Response>>,
    pub(crate) iterator_materializations: BTreeMap<usize, crate::return_region::Materializations>,
    pub expressions: crate::expr::SharedExpressions,
    pub instruction_visits: u64,
    pub(crate) outlined_visits: u64,
    pub source_transfer_instructions: u64,
    pub source_transfer_batches: u64,
    pub merged_branches: u64,
    pub merged_forward_regions: u64,
    pub handler_arrivals: u64,
    pub merged_handler_arrivals: u64,
    pub implied_branches: u64,
    pub merged_returns: u64,
    pub joined_source_returns: u64,
    pub join_probe_visits: u64,
    pub inlined_getters: u64,
    pub analysis_limits: Option<crate::analysis_limits::Limits>,
    pub native_admission: Option<serde_json::Value>,
    pub analysis_function_branches: BTreeMap<String, usize>,
    pub continuation_boundary_diagnostics: crate::join_diagnostics::Report,
    pub pure_summaries: Option<serde_json::Value>,
    pub analysis_diagnostics: Option<crate::analysis_details::Details>,
}
impl Node {
    pub(crate) fn hash_operation(&self) -> Option<&crate::runtime_hashes::Action> {
        match self {
            Self::IteratorHash { action, .. } => Some(action),
            _ => None,
        }
    }
}

impl Plan {
    pub(crate) fn rack_failure(&mut self) -> NodeId {
        let node = self.push(Node::Response);
        self.rack_responses.insert(node.0 as usize, None);
        node
    }

    pub fn ordered_hash_iteration_report(&self) -> serde_json::Value {
        serde_json::json!(&self.ordered_hash_iterations)
    }

    pub fn native_byte_argument_report(&self) -> crate::native_byte_facts::Report {
        crate::native_byte_facts::report(self.native_functions.iter().flat_map(|f| f.byte_arguments()).collect())
    }

    pub fn native_function_report(&self) -> serde_json::Value {
        serde_json::Value::Array(self.native_functions.iter().map(|function| function.report(&self.runtime_classes)).collect())
    }
    pub fn push(&mut self, node: Node) -> NodeId {
        let id = NodeId(self.nodes.len().try_into().expect("plan too large"));
        self.nodes.push(node);
        id
    }
    pub fn get(&self, id: NodeId) -> &Node {
        &self.nodes[id.0 as usize]
    }
    pub fn host_call_sites(&self) -> usize {
        self.nodes
            .iter()
            .map(|node| match node {
                Node::Host { .. } => 1,
                Node::ArrayEach { iteration, .. } => {
                    let mut sites = 0;
                    iteration.walk_nodes(&mut |node| sites += usize::from(matches!(node, EachNode::Host { .. })));
                    sites
                }
                _ => 0,
            })
            .sum()
    }
    pub fn branch(test: Value, yes: Exit, no: Exit, entry: &State) -> Self {
        let mut p = Self::default();
        let mut scan = crate::reference_scan::Scan::default();
        let mut project = |mut leaf: Exit| {
            let v = match &leaf.completion {
                Completion::Return(v) | Completion::Raise(v) | Completion::Control(v) => v,
            };
            leaf.state = leaf.state.project_with(std::slice::from_ref(v), entry, false, &mut scan);
            Node::Exit(Rc::new(leaf))
        };
        let yes = p.push(project(yes));
        let no = p.push(project(no));
        let root = p.push(Node::Branch { test, yes, no });
        p.root = Some(root);
        p
    }
    pub fn callees(&self) -> Vec<FunctionId> {
        let mut calls = std::collections::BTreeSet::new();
        for n in &self.nodes {
            let effects = match n {
                Node::Exit(e) => &e.effects,
                Node::LoopNext { effects, .. } => effects,
                _ => continue,
            };
            for e in effects {
                if let Effect::Call { function, .. } = e {
                    calls.insert(*function);
                }
            }
        }
        calls.into_iter().collect()
    }
    pub fn loop_ids(&self) -> Vec<LoopId> {
        self.nodes
            .iter()
            .filter_map(|n| {
                if let Node::Loop { id, .. } = n {
                    Some(*id)
                } else {
                    None
                }
            })
            .collect()
    }
    pub fn renamed(&self, labels: &BTreeMap<LoopId, LoopId>) -> Self {
        let mut p = self.clone();
        if labels.iter().all(|(old, new)| old == new) {
            return p;
        }
        for node in &mut p.nodes {
            match node {
                Node::Host { call, .. } => {
                    rename_host(Rc::make_mut(call), labels);
                }
                Node::Loop { id, array, .. } => {
                    *id = labels.get(id).copied().unwrap_or(*id);
                    rename_value(array, labels)
                }
                Node::LoopNext { id, state, effects } => {
                    *id = labels.get(id).copied().unwrap_or(*id);
                    rename_effects(effects, labels);
                    rename_state(Rc::make_mut(state), labels);
                }
                Node::Branch { test, .. } => rename_value(test, labels),
                Node::RackHeaders { hash, .. } => rename_value(hash, labels),
                Node::Response | Node::Jump(_) | Node::RackEncode { .. } | Node::RackResult(_) => {}
                Node::TextResult(None) => {},
                Node::TextResult(Some(value)) | Node::RegionReturn(value) => rename_value(value, labels),
                Node::RegionExit(_) | Node::Region { .. } => {}
                Node::IteratorHash { action, .. } => rename_hash_action(Rc::make_mut(action), labels),
                Node::ArrayEach { iteration, .. } => rename_each(Rc::make_mut(iteration), labels),
                Node::Exit(e) => {
                    if e.state.heap.is_empty() && !state_uses_loop(&e.state, labels)
                        && !effects_use_loop(&e.effects, labels)
                        && !value_uses_loop(completion_value(&e.completion), labels)
                    {
                        continue;
                    }
                    let e = Rc::make_mut(e);
                    match &mut e.completion {
                        Completion::Return(v) | Completion::Raise(v) | Completion::Control(v) => {
                            rename_value(v, labels)
                        }
                    }
                    rename_effects(&mut e.effects, labels);
                    rename_state(&mut e.state, labels)
                }
            }
        }
        p
    }
}

fn completion_value(completion: &Completion) -> &Value {
    match completion {
        Completion::Return(value) | Completion::Raise(value) | Completion::Control(value) => value,
    }
}

fn rename_host(call: &mut crate::host::Invocation, labels: &BTreeMap<LoopId, LoopId>) {
    for value in call.args.iter_mut().map(|arg| &mut arg.value)
        .chain(call.outputs.iter_mut().map(|slot| &mut slot.value))
        .chain([&mut call.result, &mut call.error])
        .chain(call.expected_span.iter_mut())
    {
        rename_value(value, labels);
    }
}

fn rename_each(iteration: &mut ArrayEach, labels: &BTreeMap<LoopId, LoopId>) {
    rename_value(&mut iteration.array, labels);
    if let Some(start) = &mut iteration.input_start {
        rename_value(start, labels);
    }
    match &mut iteration.hash {
        Some(HashInitializer::New(pairs) | HashInitializer::NewParams(pairs) | HashInitializer::NewIndifferent(pairs)) => {
            for pair in pairs {
                rename_value(pair, labels);
            }
        }
        Some(HashInitializer::Existing(hash)) => rename_value(hash, labels),
        None => {}
    }
    for node in &mut iteration.nodes {
        match node {
            EachNode::Advance { append, cursor } => {
                for value in append.iter_mut().chain(cursor) {
                    rename_value(value, labels);
                }
            }
            EachNode::Stop { value, append, cursor, .. } => {
                for value in value.iter_mut().chain(append).chain(cursor) {
                    rename_value(value, labels);
                }
            }
            EachNode::Branch { test, .. } => rename_value(test, labels),
            EachNode::Hash { action, .. } => rename_hash_action(Rc::make_mut(action), labels),
            EachNode::Host { call, .. } => rename_host(Rc::make_mut(call), labels),
            EachNode::Loop { iteration, .. } => rename_each(Rc::make_mut(iteration), labels),
            _ => {}
        }
    }
}

fn rename_hash_action(
    action: &mut crate::runtime_hashes::Action,
    labels: &BTreeMap<LoopId, LoopId>,
) {
    use crate::runtime_hashes::{Action, Allocation, MergeInput};
    let rename_allocations = |allocations: &mut [Allocation]| {
        for allocation in allocations {
            let values = match allocation {
                Allocation::Hash { pairs, .. } => pairs.as_mut_slice(),
                Allocation::Instance { items, .. } | Allocation::Array { items, .. } => items.as_mut_slice(),
                Allocation::Exception { fields, .. } | Allocation::Binding { fields, .. } => fields.as_mut_slice(),
                Allocation::SplitArray { source, .. } | Allocation::HashCopy { source, .. }
                | Allocation::ArrayCopy { source, .. } => std::slice::from_mut(source),
            };
            for value in values {
                rename_value(value, labels);
            }
        }
    };
    match action {
        Action::NativeCall { args, trace, allocations, .. } => {
            for value in args { rename_value(value, labels); }
            rename_value(trace, labels);
            rename_allocations(allocations);
        }
        Action::Materialize { allocations } | Action::FreshCollection { allocations } => {
            rename_allocations(allocations);
        }
        Action::ExceptionCause { target, value, allocations } => {
            rename_value(target, labels);
            rename_value(value, labels);
            rename_allocations(allocations);
        }
        Action::ReplaceString { target, source, .. } => {
            rename_value(target, labels);
            rename_value(source, labels);
        }
        Action::RetagString { target, .. } => rename_value(target, labels),
        Action::Scanner { args, .. } => { for value in args { rename_value(value, labels); } }
        Action::InspectCollection { value, .. } | Action::Snapshot { value, .. } | Action::FreezeString { value, .. }
        | Action::FreezeCollection { value } => rename_value(value, labels),
        Action::HandlerValues { values, .. } => {
            for value in values { rename_value(value, labels); }
        }
        Action::ReadBinding { binding, .. } | Action::ReadExceptionBinding { binding, .. }
        | Action::DeleteBinding { binding, .. } => rename_value(binding, labels),
        Action::WriteBinding { binding, value, tag, allocations } => {
            rename_value(binding, labels);
            rename_value(value, labels);
            if let Some(tag) = tag { rename_value(tag, labels); }
            rename_allocations(allocations);
        }
        Action::Count { hash, .. } | Action::Clear { hash } | Action::ShiftHash { hash, .. } | Action::Copy { hash, .. } => {
            rename_value(hash, labels)
        }
        Action::Read { hash, key, .. } | Action::Delete { hash, key, .. } => {
            rename_value(hash, labels);
            rename_value(key, labels);
        }
        Action::Merge { hash, inputs, allocations, .. } => {
            rename_value(hash, labels);
            for input in inputs {
                match input {
                    MergeInput::Hash(source) | MergeInput::StoredEntries(source) => rename_value(source, labels),
                    MergeInput::Pairs(pairs) => {
                        for pair in pairs {
                            rename_value(pair, labels);
                        }
                    }
                }
            }
            rename_allocations(allocations);
        }
        Action::Write {
            hash,
            pair: key,
            allocations,
            ..
        } => {
            rename_value(hash, labels);
            rename_value(key, labels);
            rename_allocations(allocations);
        }
        Action::ClearArray { array } => { rename_value(array, labels); }
        Action::ConcatArray { array, source } => { rename_value(array, labels); rename_value(source, labels); }
        Action::PushArray { array, items, allocations } => {
            rename_value(array, labels);
            for item in items {
                rename_value(item, labels);
            }
            rename_allocations(allocations);
        }
        Action::LastArray { array, .. } | Action::PopArray { array, .. } | Action::ShiftArray { array, .. }
        | Action::EditArray { array, .. } => rename_value(array, labels),
        Action::StoreField { row, value, allocations, .. } => {
            rename_value(row, labels);
            rename_value(value, labels);
            rename_allocations(allocations);
        }
        Action::ArrayAt { array: a, index: b, .. } => {
            rename_value(a, labels);
            rename_value(b, labels);
        }
        Action::JoinArray { array, separator, .. } => {
            rename_value(array, labels);
            rename_value(separator, labels);
        }
    }
}
fn rename_effects(effects: &mut [Effect], labels: &BTreeMap<LoopId, LoopId>) {
    for e in effects {
        match e {
            Effect::Barrier => {}
            Effect::HeapSet { target, key, value } => {
                for v in [target, key, value] {
                    rename_value(v, labels)
                }
            }
            Effect::Call { receiver, args, .. } => {
                rename_value(receiver, labels);
                for a in args {
                    rename_value(a, labels)
                }
            }
        }
    }
}
fn rename_value(v: &mut Value, labels: &BTreeMap<LoopId, LoopId>) {
    if !value_uses_loop(v, labels) {
        return;
    }
    match v {
        Value::Pointer { id, .. } => rename_value(id, labels),
        Value::Record(kind, values)
            if matches!(
                kind.as_ref(),
                "element" | "hash_key" | "hash_value" | "accumulator"
            ) =>
        {
            let values = std::rc::Rc::make_mut(values);
            if let Some(Value::Integer(n)) = values.first() {
                if let Ok(id) = n.to_string().parse::<u32>() {
                    if let Some(fresh) = labels.get(&LoopId(id)) {
                        values[0] = Value::int(fresh.0 as i64)
                    }
                }
            }
        }
        Value::Record(_, values) | Value::Sequence(values) => {
            for v in std::rc::Rc::make_mut(values) {
                rename_value(v, labels)
            }
        }
        Value::Block { receiver, incoming, .. } => {
            rename_value(receiver, labels);
            rename_value(incoming, labels);
        }
        Value::Transfer { value, target, .. } => {
            rename_value(value, labels);
            rename_value(target, labels)
        }
        Value::Error {
            message,
            identity,
            backtrace,
            cause,
            ..
        } => {
            for v in [message, identity, backtrace, cause] {
                rename_value(v, labels)
            }
        }
        _ => {}
    }
}

fn value_uses_loop(value: &Value, labels: &BTreeMap<LoopId, LoopId>) -> bool {
    match value {
        Value::Pointer { id, .. } => value_uses_loop(id, labels),
        Value::Record(kind, values) if matches!(kind.as_ref(), "element" | "hash_key" | "hash_value" | "accumulator") => {
            matches!(values.first(), Some(Value::Integer(n)) if n.to_string().parse::<u32>()
                .ok().is_some_and(|id| labels.get(&LoopId(id)).is_some_and(|fresh| fresh.0 != id)))
        }
        Value::Record(_, values) | Value::Sequence(values) => {
            values.iter().any(|value| value_uses_loop(value, labels))
        }
        Value::Block { receiver, incoming, .. } => [receiver, incoming].into_iter().any(|v| value_uses_loop(v, labels)),
        Value::Transfer { value, target, .. } => [value, target].into_iter().any(|v| value_uses_loop(v, labels)),
        Value::Error { message, identity, backtrace, cause, .. } => {
            [message, identity, backtrace, cause].into_iter().any(|v| value_uses_loop(v, labels))
        }
        _ => false,
    }
}

fn effects_use_loop(effects: &[Effect], labels: &BTreeMap<LoopId, LoopId>) -> bool {
    effects.iter().any(|effect| match effect {
        Effect::Barrier => false,
        Effect::HeapSet { target, key, value } => {
            [target, key, value].into_iter().any(|v| value_uses_loop(v, labels))
        }
        Effect::Call { receiver, args, .. } => {
            std::iter::once(receiver).chain(args).any(|v| value_uses_loop(v, labels))
        }
    })
}

fn state_uses_loop(state: &State, labels: &BTreeMap<LoopId, LoopId>) -> bool {
    let contains = |value: &Value| value_uses_loop(value, labels);
    state.env.iter().chain(&state.env_presence).chain(state.aliases.iter()).chain(state.assumptions.iter())
        .any(|(key, value)| contains(key) || contains(value))
        || state.capture_cells.values().chain(state.runtime_arrays.values()).chain(state.runtime_hashes.values())
            .chain(&state.frozen_bytes).chain(&state.frozen_arrays).chain(&state.escaped_bytes)
            .chain(state.forbidden_saved_reads.iter()).any(contains)
        || state.world_ivars.iter().any(|(key, fields)| contains(key) || fields.values().any(contains))
        || state.code.iter().any(|instruction| contains(instruction.value()))
}

fn rename_state(state: &mut State, labels: &BTreeMap<LoopId, LoopId>) {
    state_mapper(|v| rename_value(v, labels))(state);
}

// A single renaming applies to all exits of a plan. Keep one pair of
// states so that branches sharing a persistent table also share its image.
// An equal but distinct input is still visited, including all nested values.
pub(crate) fn state_mapper(map: impl Fn(&mut Value)) -> impl FnMut(&mut State) {
    let mut last: Option<Box<(State, State)>> = None;
    move |state| {
        let before = state.clone();
        let rename = |mut value: Value| {
            map(&mut value);
            value
        };
        macro_rules! remap {
            ($field:ident, $item:expr) => {
                if !before.$field.is_empty() {
                    if let Some((_, prior)) = last.as_deref().filter(|(old, _)| old.$field.ptr_eq(&before.$field)) {
                        state.$field = prior.$field.clone();
                    } else {
                        let next = before.$field.iter().map($item).collect();
                        if before.$field != next { state.$field = next; }
                    }
                }
            };
        }
        let pair = |(k, v): (&Value, &Value)| (rename(k.clone()), rename(v.clone()));
        remap!(env, pair);
        remap!(env_presence, pair);
        if !before.aliases.is_empty() {
            let prior = last.as_deref().map(|(old, image)| (&old.aliases, &image.aliases));
            let next = before.aliases.remap(prior, rename);
            if next != before.aliases { state.aliases = next; }
        }
        if !before.assumptions.is_empty() {
            let prior = last.as_deref().map(|(old, image)| (&old.assumptions, &image.assumptions));
            let next = before.assumptions.remap(prior, rename);
            if next != before.assumptions { state.assumptions = next; }
        }
        remap!(exception_pointers, pair);
        remap!(exception_causes, pair);
        let local = |(id, v): (&u64, &Value)| (*id, rename(v.clone()));
        remap!(capture_cells, local);
        remap!(runtime_arrays, local);
        remap!(runtime_hashes, local);
        remap!(world_ivars, |(key, ivars)| (
            rename(key.clone()),
            ivars.iter().map(|(k, v)| (k.clone(), rename(v.clone()))).collect(),
        ));
        remap!(frozen_bytes, |v| rename(v.clone()));
        remap!(frozen_arrays, |v| rename(v.clone()));
        remap!(escaped_bytes, |v| rename(v.clone()));
        state.forbidden_saved_reads.rename(rename);
        if !state.code.is_empty() {
            state.code = state.code.iter().map(|step| {
                let value = rename(step.value().clone());
                if &value == step.value() { step.clone() } else { value.into() }
            }).collect();
        }

        if let Some((_, prior)) = last.as_deref().filter(|(old, _)| old.heap.ptr_eq(&before.heap)) {
            state.heap = prior.heap.clone();
        } else {
            for (&id, object) in &before.heap {
                let next = if let Some((_, prior)) = last.as_deref().filter(|(old, _)| {
                    old.heap.get(&id).is_some_and(|v| Rc::ptr_eq(v, object))
                }) {
                    prior.heap[&id].clone()
                } else {
                    let mut next = (**object).clone();
                    for v in next.ivars.values_mut().chain(&mut next.data).chain(next.site.values_mut()) {
                        map(v);
                    }
                    for (k, v) in &mut next.pairs {
                        map(k);
                        map(v);
                    }
                    map(&mut next.default);
                    if next == **object { continue; }
                    Rc::new(next)
                };
                if !Rc::ptr_eq(object, &next) { state.heap.insert(id, next); }
            }
        }
        last = Some(Box::new((before, state.clone())));
    }
}
