//! Partial evaluation of calls on the initialized heap. Evaluate in isolation,
//! then replay fresh allocations, residual expressions and writes together.
//! The proof never observes values from a particular request.
use crate::{
    environment_instances::Borrow,
    expr::{Expr, PureOp, Types},
    projection_reads::dependencies::{Dependencies, stable_dispatch},
    machine::{Call, Completion, Machine, ReturnTo, Step},
    opcode::Opcode::*,
    value::Value,
};
use std::{collections::{BTreeMap, HashMap, HashSet}, rc::Rc};

mod graph;
use graph::{Builder, Graph, Slot};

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
    Borrowed(Borrow),
}

#[derive(Debug, PartialEq, Eq, Hash)]
enum Input {
    Static(Value),
    Integer(i64, i64),
    Boolean,
}

impl Input {
    // The interval is the only fact about a runtime integer visible inside
    // the probe. Never cache a caller's expression ID or path assumptions.
    fn capture(m: &Machine, value: &Value) -> Option<(Self, Value)> {
        match value {
            Value::Dynamic { types: Types::INT, .. } => {
                let (actual, (low, high)) = crate::instance_projection::integer_value(m, value)?;
                Some((Self::Integer(low, high), actual))
            }
            Value::Dynamic { types: Types::BOOL, .. } => Some((Self::Boolean, value.clone())),
            _ if stable(value) => Some((Self::Static(value.clone()), value.clone())),
            _ => None,
        }
    }

    fn bind(&self, m: &Machine, index: usize, graph: &mut Builder) -> Value {
        let mut arena = m.expressions.borrow_mut();
        let types = match self {
            Self::Static(value) => return value.clone(),
            Self::Integer(..) => Types::INT,
            Self::Boolean => Types::BOOL,
        };
        let mut value = arena.fresh(Expr::Parameter {
            encoding: None, valid: false, pair: None, private_pair: false,
        }, types);
        if let Self::Integer(low, high) = *self {
            value = arena.apply(PureOp::BoundedInteger { low, high }, vec![value], types);
        }
        graph.input(value.clone(), index);
        value
    }
}

#[derive(Debug, Default)]
pub(crate) struct Cache {
    // Shared by the admission passes of one initialized program only.
    results: HashMap<Signature, Option<Rc<Summary>>>,
    uses: BTreeMap<String, usize>,
    hits: usize,
    misses: usize,
    work: u64,
    residual_uses: usize,
    disjoint_uses: usize,
}

impl Cache {
    pub(crate) fn report(&self) -> serde_json::Value {
        serde_json::json!({
            "attempts": self.results.len(),
            "proved": self.results.values().flatten().count(),
            "uses": self.uses.values().sum::<usize>(), "hits": self.hits,
            "residual_uses": self.residual_uses, "disjoint_uses": self.disjoint_uses,
            "context_misses": self.misses, "probe_visits": self.work, "methods": self.uses,
        })
    }
}

fn stable(value: &Value) -> bool {
    matches!(value, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_)
        | Value::Symbol(_) | Value::Class(_) | Value::Saved(_))
}

pub(crate) fn result(m: &mut Machine, call: &Call, visits: &mut u64) -> Option<Value> {
    let borrowed = match &call.receiver {
        Value::Saved(id) if m.world.objects.get(id)?["kind"] == "Instance" => false,
        Value::Local(_) if m.native_frame.is_none() && m.projection_capture.is_none()
            && call.args.iter().any(|v| matches!(v, Value::Dynamic { types: Types::BOOL | Types::INT, .. })) => true,
        _ => return None,
    };
    let shared = m.pure_summaries.borrow().memos.clone()?;
    if !m.fresh_strings || m.contracts.is_none() || call.closure != Value::Nil || call.block != Value::Nil
        || !call.keywords.is_empty() || !stable_dispatch(m)
        || crate::control_context::active(&m.stack) != Value::Nil
    { return None; }
    let entry = call.entry.as_ref()?;
    if m.world.snapshot["core_methods"][entry].as_u64() == Some(call.rid) { return None; }
    let record = m.records.get(&call.rid)?;
    if !crate::pure_summaries::probe_signature(record, call.args.len()) { return None; }
    // A work filter, never evidence for reuse. In particular no assumption
    // about the shape of a branch, the initial truth value or the return slot.
    let mut candidate = false;
    for ins in &record.instructions {
        if ins.op == SetIvar {
            let field = record.symbols.get(*ins.args.get(1)? as usize)?;
            if m.state.world_ivars.get(&call.receiver).is_some_and(|row| row.contains_key(field)) {
                return None;
            }
        }
        candidate |= matches!(ins.op, SetIvar | SendSelf | SendSelfZero | Send | SendZero
            | Array | Array2 | Hash | GetIvar);
    }
    if !candidate { return None; }
    let (arguments, actuals): (Vec<_>, Vec<_>) = call.args.iter().map(|arg| Input::capture(m, arg))
        .collect::<Option<Vec<_>>>()?.into_iter().unzip();
    let receiver = if borrowed {
        let inputs = actuals.iter().collect::<Vec<_>>();
        Receiver::Borrowed(Borrow::capture(&m.state, &call.receiver, &inputs)?)
    } else {
        let Value::Saved(id) = call.receiver else { return None };
        Receiver::Saved(id)
    };
    let key = Signature { rid: call.rid, entry: entry.clone(), receiver, arguments };
    let mut cache = shared.borrow_mut();
    let (summary, hit) = match cache.results.get(&key) {
        Some(summary) => (summary.clone()?, true),
        None => {
            if cache.results.len() >= MAX_SIGNATURES { return None; }
            let mut probe = m.summary_probe(PROBE_LIMIT);
            let summary = Summary::prove(&mut probe, call, &key).map(Rc::new);
            *visits += probe.counts.instructions;
            cache.work += probe.counts.instructions;
            cache.results.insert(key, summary.clone());
            (summary?, false)
        }
    };
    if !summary.reads.permits(m) {
        cache.misses += 1;
        return None;
    }
    cache.hits += usize::from(hit);
    cache.residual_uses += usize::from(summary.residual);
    cache.disjoint_uses += usize::from(summary.reads.owners().any(|owner| m.state.world_ivars.contains_key(owner)));
    *cache.uses.entry(entry.clone()).or_default() += 1;
    m.pure_summaries.borrow_mut().hits += 1;
    Some(summary.apply(m, &actuals))
}

#[derive(Debug)]
struct Summary {
    reads: Dependencies,
    residual: bool,
    writes: Vec<(Value, String, Slot)>,
    result: Slot,
    graph: Graph,
}

impl Summary {
    fn prove(m: &mut Machine, call: &Call, key: &Signature) -> Option<Self> {
        let inputs = &key.arguments;
        let (receiver, borrowed) = match &key.receiver {
            Receiver::Saved(id) => (Value::Saved(*id), None),
            Receiver::Borrowed(graph) => {
                let (receiver, formal) = graph.bind(&mut m.state, false, None).ok()?;
                (receiver, Some(formal))
            }
        };
        let mut graph = Builder::default();
        let args = inputs.iter().enumerate().map(|(i, arg)| arg.bind(m, i, &mut graph)).collect();
        let call = Call { args, receiver, ..call.clone() };
        let initial = m.state.clone();
        let mut reads = HashSet::new();
        let result = evaluate(m, &call, &mut reads)?;
        if !stable_dispatch(m) || !m.effects.is_empty() || !m.types.is_empty() { return None; }
        // A borrowed object may never be copied as a fresh result, escape
        // through a write, or be changed by replaying a summary.
        if let Some(formal) = borrowed { formal.verify(&m.state, &result).ok()?; }
        let changes = std::mem::take(&mut m.state.world_ivars);
        let residual = graph.has_runtime_inputs();
        // Leave read-only scalar proofs to the smaller independent cache.
        if changes.is_empty() && !residual && stable(&result) { return None; }

        // A materialized input is still the original saved object, even
        // when it is reachable from the result or another written slot.
        graph.record_inputs(m)?;
        let saved = m.region_materializations.take()?;
        crate::return_region::discard_materializations(&initial, &mut m.state, &saved)?;
        reads.extend(saved.keys().copied().map(Value::Saved));
        let result = graph.slot(m, &result)?;
        let mut writes = Vec::new();
        // Assign graph slots in deterministic order even for writes to
        // several initialized receivers. Keep field order within each one.
        let changes = changes.into_iter().map(|(receiver, fields)| match receiver {
            Value::Saved(id) => Some((id, fields)),
            _ => None,
        }).collect::<Option<BTreeMap<_, _>>>()?;
        for (id, fields) in changes {
            let receiver = Value::Saved(id);
            crate::saved_instance::writable(&m.world, &initial, id).ok()?;
            reads.insert(receiver.clone());
            for (field, value) in fields {
                writes.push((receiver.clone(), field, graph.slot(m, &value)?));
            }
        }
        let graph = graph.finish(m)?;
        // Empty restored closure frames and fresh frozen keys are local to
        // the proof. Captured slots/cells, code and other effects must be absent.
        m.state.captures.clear();
        m.state.frozen_bytes = initial.frozen_bytes.clone();
        m.state = m.state.project(&[], &initial, false);
        m.state.next_id = initial.next_id;
        if m.state != initial { return None; }
        let reads = Dependencies::finish(m, reads)?;
        if writes.iter().any(|(owner, field, _)| !reads.wrote(owner, field)) { return None; }
        Some(Self { reads, residual, writes, result, graph })
    }

    fn apply(&self, m: &mut Machine, actuals: &[Value]) -> Value {
        let values = self.graph.instantiate(m, actuals);
        for (receiver, field, slot) in &self.writes {
            m.state.world_ivars.entry(receiver.clone()).or_default().insert(field.clone(), slot.get(&values));
            if let Some(capture) = &m.projection_capture {
                capture.borrow_mut().observe(receiver, field, &Value::Nil, true);
            }
        }
        self.result.get(&values)
    }
}

fn evaluate(m: &mut Machine, call: &Call, reads: &mut HashSet<Value>) -> Option<Value> {
    m.enter_for(call.clone(), "partial evaluation").ok()?;
    loop {
        let frame = m.stack.last()?;
        let op = &frame.record.instructions.get(frame.pc)?.op;
        if m.stack.len() > 96 || matches!(op, GetGlobal | SetGlobal | GetClassVariable | SetClassVariable
            | SetConstant | SetQualifiedConstant | TargetDef | SingletonDef | Alias | Undef | ClassExec
            | DeclareClass | DeclareModule | SingletonClass)
        { return None; }
        for v in std::iter::once(&frame.receiver).chain(&frame.registers) {
            if matches!(v, Value::Saved(_) | Value::Class(_)) { reads.insert(v.clone()); }
        }
        let (callee, continuation) = match m.step().ok()? {
            Step::Continue => continue,
            Step::Call(c) => (c, ReturnTo::Caller),
            Step::Construct(c) => {
                let target = c.receiver.clone();
                (c, ReturnTo::Constructor(target))
            }
            Step::RespondTo(c) => (c, ReturnTo::RespondTo),
            Step::DefinedMethod(c, name) => (c, ReturnTo::DefinedMethod(name)),
            Step::MethodResult(c, target) => (c, ReturnTo::Constructor(target)),
            Step::Complete(Completion::Raise(_)) => return None,
            Step::Complete(c) => match m.unwind(c).ok()? {
                None => continue,
                Some(Completion::Return(v)) => return Some(v),
                _ => return None,
            },
            _ => return None,
        };
        m.flush().ok()?;
        m.enter_with(callee, continuation).ok()?;
    }
}
