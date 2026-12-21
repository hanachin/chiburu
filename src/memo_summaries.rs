//! Partial evaluation of calls on the initialized heap. Evaluate in isolation,
//! then replay fresh allocations, residual expressions and writes together.
//! The proof never observes values from a particular request.
use crate::{
    environment_instances::Borrow,
    expr::{Encoding, Expr, PureOp, Types},
    projection_reads::dependencies::{Dependencies, stable_dispatch},
    machine::{Call, Completion, Machine, ReturnTo, Step},
    opcode::Opcode::*,
    value::Value,
};
use std::{collections::{BTreeMap, HashMap, HashSet}, rc::Rc};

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

#[derive(Debug, PartialEq, Eq, Hash)]
enum Input {
    Static(Value),
    Integer(i64, i64),
    Boolean,
    String(Types, Encoding),
}

impl Input {
    // Bind only facts carried in the key. Shared String content needs an
    // ordered snapshot, so leave those reads in the caller's control graph.
    fn capture(m: &Machine, value: &Value) -> Option<(Self, Value)> {
        match value {
            Value::Dynamic { types: Types::INT, .. } => {
                let (actual, (low, high)) = crate::instance_projection::integer_value(m, value)?;
                Some((Self::Integer(low, high), actual))
            }
            Value::Dynamic { types: Types::BOOL, .. } => Some((Self::Boolean, value.clone())),
            Value::Dynamic { types: types @ (Types::BYTES | Types::OPTIONAL_BYTES), .. }
                if !crate::string_mutability::shared(m, value)
                    && !m.expressions.borrow().mutable_string_content(value) => {
                let encoding = m.expressions.borrow().encoding(value)?;
                Some((Self::String(*types, encoding), value.clone()))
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
            Self::String(types, _) => *types,
        };
        let mut value = arena.fresh(Expr::Parameter {
            encoding: match self { Self::String(_, enc) => Some(*enc), _ => None },
            valid: false, pair: None, private_pair: false,
        }, types);
        if let Self::Integer(low, high) = *self {
            value = arena.apply(PureOp::BoundedInteger { low, high }, vec![value], types);
        }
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
    control: Control,
    resumes: usize,
}

impl Cache {
    pub(crate) fn report(&self) -> serde_json::Value {
        serde_json::json!({
            "attempts": self.results.len(),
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

pub(crate) fn result(m: &mut Machine, call: &Call, visits: &mut u64) -> Option<Outcome> {
    let mixed = call.args.iter().any(|v| matches!(v, Value::Dynamic {
        types: Types::BOOL | Types::INT | Types::BYTES | Types::OPTIONAL_BYTES, ..
    }));
    match &call.receiver {
        Value::Saved(id) if m.world.objects.get(id)?["kind"] == "Instance" => {}
        Value::Class(_) if mixed => {}
        Value::Local(_) if mixed && m.native_frame.is_none() && m.projection_capture.is_none() => {}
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
        candidate |= (mixed && crate::flow::conditional(&ins.op))
            || matches!(ins.op, SetIvar | SendSelf | SendSelfZero | Send | SendZero | Array | Array2 | Hash | GetIvar);
    }
    if !candidate { return None; }
    let (arguments, actuals): (Vec<_>, Vec<_>) = call.args.iter().map(|arg| Input::capture(m, arg))
        .collect::<Option<Vec<_>>>()?.into_iter().unzip();
    let receiver = match &call.receiver {
        Value::Saved(id) => Receiver::Saved(*id),
        Value::Class(name) => Receiver::Class(name.clone()),
        _ => {
            let inputs = actuals.iter().collect::<Vec<_>>();
            Receiver::Borrowed(Borrow::capture(&m.state, &call.receiver, &inputs)?)
        }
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

#[derive(Debug)]
struct Summary {
    reads: Dependencies,
    residual: bool,
    control: Control,
    exit: Exit<Slot>,
    graph: Graph,
}

impl Summary {
    fn prove(m: &mut Machine, call: &Call, key: &Signature) -> Option<Self> {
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
            if matches!(value, Value::Dynamic { .. }) { graph.input(value.clone(), index); }
        }
        let residual = graph.has_runtime_inputs();
        let changes = std::mem::take(&mut m.state.world_ivars);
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
                graph.store(m, &receiver, field, &value)?;
            }
        }
        let graph = graph.finish(m)?;
        // Empty restored closure frames and fresh frozen keys are local to
        // the proof. Captured slots/cells, code and other effects must be absent.
        m.state.captures.clear();
        m.state.frozen_bytes = initial.frozen_bytes.clone();
        m.state = m.state.project(&[], initial, false);
        m.state.next_id = initial.next_id;
        if &m.state != initial { return None; }
        let reads = Dependencies::finish(m, reads)?;
        graph.verify_writes(&reads)?;
        Some(Self { reads, residual, control, exit, graph })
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
