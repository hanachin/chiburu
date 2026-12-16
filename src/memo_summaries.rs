//! Reuse the result *and* the saved-instance writes of a lazy initializer.
//! Only the initial (false or nil) path is summarized. Subsequent accesses in the
//! same request see the real slot, including changes made through aliases.
use crate::{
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
    receiver: u64,
    arguments: Vec<Value>,
}

#[derive(Debug, Default)]
pub(crate) struct Cache {
    // Shared by the admission passes of one initialized program only.
    results: HashMap<Signature, Option<Rc<Summary>>>,
    uses: BTreeMap<String, usize>,
    hits: usize,
    misses: usize,
    work: u64,
}

impl Cache {
    pub(crate) fn report(&self) -> serde_json::Value {
        serde_json::json!({
            "attempts": self.results.len(),
            "proved": self.results.values().flatten().count(),
            "uses": self.uses.values().sum::<usize>(), "hits": self.hits,
            "context_misses": self.misses, "probe_visits": self.work, "methods": self.uses,
        })
    }
}

fn unchanged(m: &Machine) -> bool {
    m.world.dispatch_unchanged() && !m.world.request_dispatch_changed && !m.world.request_constants_changed
        && m.world.request_classes.is_empty() && m.world.request_lexical.is_empty()
        && m.world.request_closures.is_empty() && m.world.request_singletons.is_empty()
}

fn stable(value: &Value) -> bool {
    matches!(value, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_)
        | Value::Symbol(_) | Value::Class(_) | Value::Saved(_))
}

// Recognize the initial get, truthy branch, assignment and return. Inspect
// the actual computation only on demand; the bytecode shape is not a proof.
fn field<'a>(m: &'a Machine, call: &Call) -> Option<&'a str> {
    let record = m.records.get(&call.rid)?;
    let [enter, get, branch, .., set, ret] = record.instructions.as_slice() else { return None };
    if get.op != GetIvar || branch.op != JumpIf || set.op != SetIvar { return None; }
    let [slot, index] = *get.args else { return None };
    if enter.op != Enter || enter.args.as_ref() != [(call.args.len() as i64) << 18]
        || branch.args.first() != Some(&slot) || set.args != get.args
        || ret.op != Return || ret.args.as_ref() != [slot] || !record.catch_handlers.is_empty()
    { return None; }
    Some(record.symbols.get(index as usize)?)
}

pub(crate) fn result(m: &mut Machine, call: &Call, visits: &mut u64) -> Option<Value> {
    let Value::Saved(id) = call.receiver else { return None };
    let field = field(m, call)?;
    let shared = m.pure_summaries.borrow().memos.clone()?;
    if !m.fresh_strings || m.contracts.is_none() || call.closure != Value::Nil || call.block != Value::Nil
        || !call.keywords.is_empty() || !call.args.iter().all(stable) || !unchanged(m)
        || m.state.world_ivars.contains_key(&call.receiver)
        || m.world.objects.get(&id)?["ivars"].get(field).is_some_and(|v| !v.is_null() && v != false)
    { return None; }
    let entry = call.entry.as_ref()?;
    let key = Signature { rid: call.rid, entry: entry.clone(), receiver: id, arguments: call.args.clone() };
    let mut cache = shared.borrow_mut();
    let (summary, hit) = match cache.results.get(&key) {
        Some(summary) => (summary.clone()?, true),
        None => {
            if cache.results.len() >= MAX_SIGNATURES { return None; }
            let record = &m.records[&call.rid];
            if crate::flow::Flow::decode(record).targets[2] != Some(record.instructions.len() - 1) {
                return None;
            }
            let mut probe = m.summary_probe(PROBE_LIMIT);
            let summary = Summary::prove(&mut probe, call, field).map(Rc::new);
            *visits += probe.counts.instructions;
            cache.work += probe.counts.instructions;
            cache.results.insert(key, summary.clone());
            (summary?, false)
        }
    };
    if !summary.applies(m) {
        cache.misses += 1;
        return None;
    }
    cache.hits += usize::from(hit);
    *cache.uses.entry(entry.clone()).or_default() += 1;
    m.pure_summaries.borrow_mut().hits += 1;
    Some(summary.apply(m))
}

#[derive(Debug)]
struct Summary {
    reads: HashSet<Value>,
    writes: Vec<(Value, String, Slot)>,
    result: Slot,
    graph: Graph,
}

impl Summary {
    fn prove(m: &mut Machine, call: &Call, field: &str) -> Option<Self> {
        let initial = m.state.clone();
        let mut reads = HashSet::new();
        let result = evaluate(m, call, &mut reads)?;
        if !unchanged(m) || !m.effects.is_empty() || !m.types.is_empty() { return None; }
        let changes = std::mem::take(&mut m.state.world_ivars);
        if changes.get(&call.receiver)?.get(field)? != &result { return None; }

        // A materialized input is still the original saved object, even
        // when it is reachable from the result or another written slot.
        let mut graph = Builder::default();
        graph.record_inputs(m)?;
        let saved = m.region_materializations.take()?;
        crate::return_region::discard_materializations(&initial, &mut m.state, &saved)?;
        reads.extend(saved.keys().copied().map(Value::Saved));
        let result = graph.slot(&result)?;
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
                writes.push((receiver.clone(), field, graph.slot(&value)?));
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
        Some(Self { reads, writes, result, graph })
    }

    fn applies(&self, m: &Machine) -> bool {
        self.reads.iter().all(|value| {
            !m.state.world_ivars.contains_key(value) && !m.state.forbidden_saved_reads.contains(value)
                && !matches!(value, Value::Saved(id) if m.shared_saved_arrays.contains_key(id))
                && (!m.state.aliases.contains_key(value) || matches!(value, Value::Saved(id)
                    if !m.state.escaped_bytes.contains(&m.resolve(value)) && m.saved_unchanged(*id)))
        }) && self.writes.iter().all(|(receiver, field, _)| m.check_projected_field(receiver, field, true).is_ok())
    }

    fn apply(&self, m: &mut Machine) -> Value {
        let values = self.graph.instantiate(m);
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
    m.enter_for(call.clone(), "memoized write proof").ok()?;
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
