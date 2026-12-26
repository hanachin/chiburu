//! Partial evaluation of calls on the initialized heap. Evaluate in isolation,
//! then replay fresh allocations, residual expressions and writes together.
//! The proof never observes values from a particular request.
use crate::{
    environment_instances::Borrow,
    expr::{Encoding, Expr, Types},
    projection_reads::dependencies::{Dependencies, stable_dispatch},
    machine::{Call, Completion, Machine, ReturnTo, Step},
    value::Value,
};
use std::{collections::{BTreeMap, HashMap, HashSet}, rc::Rc};

pub(crate) mod admission;
mod continuation;
mod static_calls;
pub(crate) use continuation::{after_effect, at_fork, at_linear};
mod graph;
mod residual;
use residual::{Control, Probe};
use graph::{Builder, Graph};
use crate::residual::Operand as Slot;

const PROBE_LIMIT: u64 = 16_384;
const MAX_SIGNATURES: usize = 64;

#[derive(Debug, PartialEq, Eq, Hash)]
struct Signature {
    rid: u64,
    entry: String,
    receiver: Receiver,
    arguments: Vec<Input>,
}

#[derive(Debug, PartialEq, Eq, Hash)]
enum Receiver {
    Saved(u64),
    Class(Rc<str>),
    Borrowed(Borrow),
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
enum Input {
    Static(Value),
    Integer(crate::integer_limits::IntegerDomain),
    Boolean,
    String { types: Types, encoding: Option<Encoding>, valid: bool, literal: Option<Rc<Vec<u8>>> },
}

impl Input {
    // Bind only facts carried in the key. Shared String content needs an
    // ordered snapshot, so leave those reads in the caller's control graph.
    fn capture(m: &Machine, value: &Value) -> Option<(Self, Value)> {
        match value {
            Value::Dynamic { types: Types::INT, .. } => {
                let (actual, _) = crate::instance_projection::integer_value(m, value)?;
                let domain = m.expressions.borrow().binding_integer_domain(&actual)?;
                Some((Self::Integer(domain), actual))
            }
            Value::Dynamic { types: Types::BOOL, .. } => Some((Self::Boolean, value.clone())),
            Value::Dynamic { types: types @ (Types::BYTES | Types::OPTIONAL_BYTES), id } => {
                let arena = m.expressions.borrow();
                // A String parameter is borrowed. It can be read directly
                // only while neither its bytes nor its tag can change.
                let stable_parameter = matches!(arena.nodes[id.0 as usize], Expr::Parameter { .. })
                    && !m.state.escaped_bytes.contains(value);
                if arena.mutable_string_content(value)
                    || arena.shared_string_retags && arena.may_alias_retagged_string(value)
                    || !stable_parameter && crate::string_mutability::shared(m, value)
                { return None; }
                let encoding = arena.encoding(value);
                if encoding.is_none() && !stable_parameter { return None; }
                let literal = match &arena.nodes[id.0 as usize] {
                    Expr::KnownBytes { bytes, .. } if *types == Types::BYTES => Some(bytes.clone()),
                    _ => None,
                };
                let valid = arena.known_valid(value);
                Some((Self::String { types: *types, encoding, valid, literal }, value.clone()))
            }
            _ if stable(value) => Some((Self::Static(value.clone()), value.clone())),
            _ => None,
        }
    }

    fn bind(&self, m: &Machine) -> Value {
        let mut arena = m.expressions.borrow_mut();
        let types = match self {
            Self::Static(value) => return value.clone(),
            Self::Integer(..) => Types::INT,
            Self::Boolean => Types::BOOL,
            Self::String { types, .. } => *types,
        };
        let mut value = arena.fresh(Expr::Parameter {
            encoding: match self { Self::String { encoding, .. } => *encoding, _ => None },
            valid: matches!(self, Self::String { valid: true, .. }), pair: None, private_pair: false,
        }, types);
        if let Self::Integer(domain) = *self {
            value = domain.annotate(&mut arena, value, types);
        } else if let Self::String { literal: Some(bytes), encoding: Some(encoding), .. } = self {
            // Content is a fact about the argument. Keep its Ruby identity.
            value = arena.fresh(Expr::KnownBytes { value, bytes: bytes.clone(), encoding: *encoding }, types);
        }
        value
    }
}

#[derive(Debug, Default)]
pub(crate) struct Cache {
    // Shared by the admission passes of one initialized program only.
    continuations: continuation::Cache,
    calls: static_calls::Calls,
    shared_entries: HashSet<u64>,
    results: HashMap<Signature, Option<Rc<Summary>>>,
    uses: BTreeMap<String, usize>,
    hits: usize,
    misses: usize,
    work: u64,
    residual_uses: usize,
    disjoint_uses: usize,
    control: Control,
    resumes: usize,
}

impl Cache {
    pub(crate) fn report(&self) -> serde_json::Value {
        serde_json::json!({
            "static_blocks": self.calls.blocks.report(), "static_methods": self.calls.methods.report(),
            "attempts": self.results.len(), "after_effect": self.continuations.report(),
            "proved": self.results.values().flatten().count(),
            "uses": self.uses.values().sum::<usize>(), "hits": self.hits,
            "residual_uses": self.residual_uses, "disjoint_uses": self.disjoint_uses,
            "residual_branches": self.control.branches, "residual_joins": self.control.joins,
            "residual_resumes": self.resumes,
            "context_misses": self.misses, "probe_visits": self.work, "methods": self.uses,
        })
    }
}

fn stable(value: &Value) -> bool {
    matches!(value, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_)
        | Value::Symbol(_) | Value::Class(_) | Value::Saved(_))
}

#[derive(Debug)]
pub(crate) enum Exit<T> {
    Return(T),
    Resume { pc: usize, registers: Vec<T> },
}

pub(crate) type Outcome = Exit<Value>;

// A native projection describes selected paths, never a complete object.
// Check every node, including a formal reached via a newly allocated wrapper.
fn complete_object(m: &Machine, value: &Value) -> bool {
    !m.state.forbidden_saved_reads.contains(value)
        && m.native_frame.as_ref().and_then(|f| f.projection.as_ref())
            .is_none_or(|(formal, _)| !formal.contains(value))
}

pub(crate) fn result(m: &mut Machine, call: &Call, visits: &mut u64) -> Option<Outcome> {
    let mixed = call.args.iter().any(|v| matches!(v, Value::Dynamic {
        types: Types::BOOL | Types::INT | Types::BYTES | Types::OPTIONAL_BYTES, ..
    }));
    match &call.receiver {
        Value::Saved(id) if m.world.objects.get(id)?["kind"] == "Instance" => {}
        Value::Class(_) if mixed => {}
        Value::Local(_) if mixed && m.projection_capture.is_none() => {}
        _ => return None,
    }
    let shared = m.pure_summaries.borrow().memos.clone()?;
    if !m.fresh_strings || m.contracts.is_none() || call.closure != Value::Nil || call.block != Value::Nil
        || !call.keywords.is_empty() || !stable_dispatch(m)
        || crate::control_context::active(&m.stack) != Value::Nil
    { return None; }
    let entry = call.entry.as_ref()?;
    if m.world.snapshot["core_methods"][entry].as_u64() == Some(call.rid) { return None; }
    let record = m.records.get(&call.rid)?;
    if !crate::pure_summaries::probe_signature(record, call.args.len()) { return None; }
    let flow = m.flow_for(record);
    if !flow.valid || !flow.context_known || !admission::Sites::get(&flow, record).call(record, |name|
        m.state.world_ivars.get(&call.receiver).is_some_and(|row| row.contains_key(name)))
    { return None; }
    // A write in an untaken branch or an unproved suffix is irrelevant.
    // The actual read and write set is checked on every use below.
    // A borrowed String can be stable for the current interval while
    // still requiring a callee binding. Let specialization discover that
    // binding before resuming inside the callee, including on a cache hit.
    let (arguments, actuals): (Vec<_>, Vec<_>) = call.args.iter().map(|arg| {
        if matches!(arg, Value::Dynamic { types: Types::BYTES | Types::OPTIONAL_BYTES, .. })
            && crate::string_mutability::shared(m, arg) { return None; }
        Input::capture(m, arg)
    }).collect::<Option<Vec<_>>>()?.into_iter().unzip();
    let receiver = match &call.receiver {
        Value::Saved(id) => Receiver::Saved(*id),
        Value::Class(name) => Receiver::Class(name.clone()),
        _ => {
            let inputs = actuals.iter().collect::<Vec<_>>();
            Receiver::Borrowed(Borrow::capture(&m.state, &call.receiver, &inputs, |v| complete_object(m, v))?)
        }
    };
    let key = Signature { rid: call.rid, entry: entry.clone(), receiver, arguments };
    let mut cache = shared.borrow_mut();
    let (summary, hit) = match cache.results.get(&key) {
        Some(summary) => (summary.clone()?, true),
        None => {
            // Reserve a bounded second set for methods which have already
            // shared part of a successful proof across initialized inputs.
            if cache.results.len() >= MAX_SIGNATURES && (cache.results.len() >= 2 * MAX_SIGNATURES
                || !matches!(key.receiver, Receiver::Saved(_)) || !cache.shared_entries.contains(&key.rid))
            { return None; }
            let hits = cache.calls.hits();
            let mut probe = m.summary_probe(PROBE_LIMIT);
            let (summary, source) = record_inputs(&mut probe, call.rid, |probe| {
                Summary::prove(probe, call, &key, &mut cache.calls)
            });
            let summary = summary.map(|summary| Rc::new(Summary { source, ..summary }));
            *visits += probe.counts.instructions;
            cache.work += probe.counts.instructions;
            if summary.is_some() && cache.calls.hits() > hits { cache.shared_entries.insert(key.rid); }
            cache.results.insert(key, summary.clone());
            (summary?, false)
        }
    };
    if !summary.reads.permits(m) {
        cache.misses += 1;
        return None;
    }
    if hit { crate::load_hints::inputs::inherit(summary.source.as_deref()); }
    cache.control.branches += summary.control.branches;
    cache.control.joins += summary.control.joins;
    cache.resumes += usize::from(matches!(summary.exit, Exit::Resume { .. }));
    cache.hits += usize::from(hit);
    cache.residual_uses += usize::from(summary.residual);
    cache.disjoint_uses += usize::from(summary.reads.owners().any(|owner| m.state.world_ivars.contains_key(owner)));
    *cache.uses.entry(entry.clone()).or_default() += 1;
    m.pure_summaries.borrow_mut().hits += 1;
    Some(summary.apply(m, &actuals))
}

// A memo may have been filled before its first use in a native group.
// A hit must carry the same source reads as running the probe in place.
fn record_inputs<T>(probe: &mut Machine, rid: u64, run: impl FnOnce(&mut Machine) -> T)
    -> (T, Option<Box<crate::load_hints::inputs::Inputs>>)
{
    use crate::load_hints::inputs;
    if !crate::load_hints::tracking(&probe.world) { return (run(probe), None); }
    inputs::start(rid, usize::MAX);
    let result = run(probe);
    (result, Some(Box::new(inputs::finish())))
}

#[derive(Debug)]
struct Summary {
    source: Option<Box<crate::load_hints::inputs::Inputs>>,
    reads: Dependencies,
    residual: bool,
    control: Control,
    exit: Exit<Slot>,
    graph: Graph,
}

impl Summary {
    fn prove(m: &mut Machine, call: &Call, key: &Signature, calls: &mut static_calls::Calls) -> Option<Self> {
        let inputs = &key.arguments;
        let (receiver, borrowed) = match &key.receiver {
            Receiver::Saved(id) => (Value::Saved(*id), None),
            Receiver::Class(name) => (Value::Class(name.clone()), None),
            Receiver::Borrowed(graph) => {
                let (receiver, formal) = graph.bind(&mut m.state, false, None).ok()?;
                (receiver, Some(formal))
            }
        };
        let args = inputs.iter().map(|arg| arg.bind(m)).collect();
        let call = Call { args, receiver, ..call.clone() };
        let initial = m.state.clone();
        let mixed = call.args.iter().any(|v| matches!(v, Value::Dynamic { .. }));
        let mut probe = Probe::new(&initial, mixed && borrowed.is_none());
        probe.blocks = Some(&mut calls.blocks);
        probe.methods = Some(&mut calls.methods);
        if let Some(result) = probe.run(m, &call) {
            // A borrowed object may never be copied as a fresh result, escape
            // through a write, or be changed by replaying a summary.
            if let Some(formal) = borrowed { formal.verify(&m.state, &result).ok()?; }
            if let Some(summary) = Self::finish(m, &initial, &call.args, probe.control,
                std::mem::take(&mut probe.reads), Outcome::Return(result))
            {
                return Some(summary);
            }
        }
        // The suffix may have run to completion but produced an object or
        // expression that cannot be rebound. Reuse the same verified cut.
        let outcome = probe.resume(m)?;
        Self::finish(m, &initial, &call.args, probe.control, probe.reads, outcome)
    }

    fn finish(m: &mut Machine, initial: &crate::state::State, args: &[Value], control: Control,
        mut reads: HashSet<Value>, outcome: Outcome) -> Option<Self> {
        if !stable_dispatch(m) || !m.effects.is_empty() || !m.types.is_empty() { return None; }
        let mut graph = Builder::default();
        for (index, value) in args.iter().enumerate() {
            if matches!(value, Value::Dynamic { .. } | Value::Local(_)) { graph.input(value.clone(), index); }
        }
        let residual = graph.has_runtime_inputs();
        let changes = std::mem::take(&mut m.state.world_ivars);
        // Deltas can append or overwrite fields. Removing or reordering a
        // pre-existing field cannot be expressed as ordered stores.
        for (owner, before) in &initial.world_ivars {
            if !changes.get(owner)?.keys().take(before.len()).eq(before.keys()) { return None; }
        }
        // Leave read-only scalar proofs to the smaller independent cache.
        if changes.is_empty() && !residual && matches!(&outcome, Outcome::Return(v) if stable(v)) {
            return None;
        }

        // A materialized input is still the original saved object, even
        // when it is reachable from the result or another written slot.
        graph.record_inputs(m)?;
        let saved = m.region_materializations.take()?;
        crate::return_region::discard_materializations(initial, &mut m.state, &saved)?;
        reads.extend(saved.keys().copied().map(Value::Saved));
        let exit = match outcome {
            Outcome::Return(value) => Exit::Return(graph.slot(m, &value)?),
            Outcome::Resume { pc, registers } => Exit::Resume {
                pc, registers: registers.iter().map(|v| graph.slot(m, v)).collect::<Option<_>>()?,
            },
        };
        // Assign graph slots in deterministic order even for writes to
        // several initialized receivers. Keep field order within each one.
        let changes = changes.into_iter().map(|(receiver, fields)| match receiver {
            Value::Saved(id) => Some((id, fields)),
            _ => None,
        }).collect::<Option<BTreeMap<_, _>>>()?;
        for (id, fields) in changes {
            let receiver = Value::Saved(id);
            crate::saved_instance::writable(&m.world, initial, id).ok()?;
            reads.insert(receiver.clone());
            for (field, value) in fields {
                if initial.world_ivars.get(&receiver).and_then(|row| row.get(&field)) == Some(&value) {
                    continue;
                }
                graph.store(m, &receiver, field, &value)?;
            }
        }
        for value in args.iter().filter(|v| matches!(v, Value::Local(_))) {
            graph.local_changes(m, initial, value)?;
        }
        let graph = graph.finish(m)?;
        // Empty restored closure frames and fresh frozen keys are local to
        // the proof. Captured slots/cells, code and other effects must be absent.
        m.state.world_ivars.clone_from(&initial.world_ivars);
        m.state.captures.clear();
        if args.iter().any(|v| matches!(v, Value::Dynamic { types: Types::BYTES, .. })
            && m.state.frozen_bytes.contains(v) != initial.frozen_bytes.contains(v))
        { return None; }
        m.state.frozen_bytes = initial.frozen_bytes.clone();
        m.state = m.state.project(&[], initial, false);
        m.state.next_id = initial.next_id;
        if &m.state != initial { return None; }
        let reads = Dependencies::finish(m, reads)?;
        graph.verify_writes(&reads)?;
        Some(Self { source: None, reads, residual, control, exit, graph })
    }

    fn apply(&self, m: &mut Machine, actuals: &[Value]) -> Outcome {
        let values = self.graph.instantiate(m, actuals);
        match &self.exit {
            Exit::Return(slot) => Outcome::Return(slot.resolve(&values)),
            Exit::Resume { pc, registers } => Outcome::Resume {
                pc: *pc, registers: registers.iter().map(|slot| slot.resolve(&values)).collect(),
            },
        }
    }
}
