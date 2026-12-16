//! Per-program proofs of effect-free Ruby method results.
use crate::{
    environment_instances::Borrow,
    expr::{self, Expr, Types},
    machine::{Call, Completion, Machine, ReturnTo, Step},
    opcode::Opcode::*,
    value::Value,
};
use std::{cell::RefCell, collections::{BTreeMap, BTreeSet, HashMap}, rc::Rc};

const LIMIT: usize = 24;
const PROBE_LIMIT: u64 = 2048;
const PROBE_ATTEMPTS: usize = 128;
const PROBE_KEYS: usize = 2048;
const COLLECTION_LIMIT: usize = 2048;

#[derive(Debug, PartialEq, Eq, Hash)]
enum Argument {
    ReceiverIndependent,
    Scalar(Value),
    LocalOwner(String),
    Saved(u64),
}

#[derive(Debug, Default)]
pub(crate) struct Summaries {
    pub(crate) memos: Option<Rc<RefCell<crate::memo_summaries::Cache>>>,
    independent: HashMap<Signature, Candidate>,
    published: Rc<RefCell<HashMap<Signature, Proof>>>,
    independent_attempts: usize,
    independent_enabled: Option<bool>,
    independent_stats: Stats,
    independent_rejections: BTreeMap<&'static str, usize>,
    results: HashMap<(u64, Argument, Vec<Argument>), Option<Value>>,
    saved: HashMap<u64, Option<Vec<u64>>>,
    logger: HashMap<(u64, Borrow), bool>,
    saved_reads: Option<im_rc::HashSet<Value>>,
    response_status: HashMap<u64, Option<crate::sinatra_response_status::Classifier>>,
    response_length: HashMap<u64, Option<crate::sinatra_content_length::Predicate>>,
    pub(crate) response_length_hits: usize,
    pub(crate) saved_hashes: HashMap<u64, Option<crate::saved::HashIndex>>,
    pub(crate) rack_header_tables: HashMap<u64, Option<Value>>,
    pub(crate) hash_key_normalizers: HashMap<u64, Option<std::rc::Rc<crate::hash_delegate_prefix::Normalizer>>>,
    pub(crate) terminal_async: HashMap<u64, bool>,
    pub(crate) hits: u64,
}

fn scalar(value: &Value) -> bool {
    matches!(
        value,
        Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Symbol(_)
    )
}

impl Argument {
    fn from(m: &Machine, value: &Value) -> Option<Self> {
        if scalar(value) {
            return Some(Self::Scalar(value.clone()));
        }
        if let Value::Saved(id) = value {
            if stable(m, *id) { return Some(Self::Saved(*id)); }
            return Some(Self::LocalOwner(m.world.owner(value, &m.state).ok()?));
        }
        let object = m.state.object(value).ok()?;
        Some(Self::LocalOwner(object.class.clone()))
    }
}

fn stable(m: &Machine, id: u64) -> bool {
    let mut cache = m.pure_summaries.borrow_mut();
    let nodes = cache.saved.entry(id).or_insert_with(|| crate::saved_argument::qualify(&m.world.objects, id));
    nodes.as_ref().is_some_and(|nodes| nodes.iter().all(|id| {
        let value = Value::Saved(*id);
        !m.state.aliases.contains_key(&value) && !m.state.world_ivars.contains_key(&value)
            && !m.state.forbidden_saved_reads.contains(&value)
    }))
}

pub(crate) fn result(m: &mut Machine, call: &Call, visits: &mut u64) -> Result<Value, &'static str> {
    if let Some(value) = narrow_result(m, call, visits) { return Ok(value); }
    independent_result(m, call, visits)
}

fn narrow_result(m: &mut Machine, call: &Call, visits: &mut u64) -> Option<Value> {
    if call.entry.as_deref() == Some("Sinatra::Base#filter!") {
        let value = crate::sinatra_filters::empty(m, call)?;
        m.pure_summaries.borrow_mut().hits += 1;
        return Some(value);
    }
    if call.closure != Value::Nil || call.block != Value::Nil || !call.keywords.is_empty() { return None; }
    if call.entry.as_deref() == Some("Logger#warn") {
        return logger_result(m, call, visits);
    }
    if call.entry.as_deref() == Some("Sinatra::Response#calculate_content_length?")
        && std::env::var("CHIBURU_INLINE_CONTENT_LENGTH").as_deref() != Ok("0")
        && call.args.is_empty() && m.rack_resources && m.contracts.is_some()
        && !m.world.request_dispatch_changed && !m.world.request_constants_changed
        && !m.world.request_lexical.contains_key(&call.rid) && m.world.dispatch_unchanged()
        && m.state.object(&call.receiver).is_ok_and(|object| {
            object.kind == "Instance" && object.class == "Sinatra::Response" && object.site.is_empty()
        })
    {
        let cached = m.pure_summaries.borrow().response_length.get(&call.rid).cloned();
        let proof = match cached {
            Some(proof) => proof,
            None => {
                let proof = crate::sinatra_content_length::Predicate::prove(m, call);
                m.pure_summaries.borrow_mut().response_length.insert(call.rid, proof.clone());
                proof
            }
        }?;
        if let Some(value) = proof.evaluate(m, &call.receiver) {
            let mut cache = m.pure_summaries.borrow_mut();
            cache.hits += 1;
            cache.response_length_hits += 1;
            return Some(value);
        }
    }
    if matches!(call.entry.as_deref(), Some("Sinatra::Response#drop_body?"
        | "Sinatra::Response#drop_content_info?" | "Rack::Response::Helpers#informational?"))
        && call.args.is_empty() && m.rack_resources && m.contracts.is_some()
        && m.state.object(&call.receiver).is_ok_and(|object| {
            object.kind == "Instance" && object.class == "Sinatra::Response" && object.site.is_empty()
        })
    {
        let cached = m.pure_summaries.borrow().response_status.get(&call.rid).cloned();
        let classifier = match cached {
            Some(classifier) => classifier,
            None => {
                let classifier = crate::sinatra_response_status::Classifier::prove(m, call);
                m.pure_summaries.borrow_mut().response_status.insert(call.rid, classifier.clone());
                classifier
            }
        }?;
        let value = classifier.evaluate(m, &call.receiver)?;
        m.pure_summaries.borrow_mut().hits += 1;
        return Some(value);
    }
    let record = m.records.get(&call.rid)?;
    if record.instructions.len() > LIMIT
        || record.instructions.first()?.op != Enter
        || record.instructions.first()?.args.as_ref() != [(call.args.len() as i64) << 18]
        || !record.catch_handlers.is_empty() || !record.children.is_empty()
        || record.instructions.iter().any(|ins| {
            !crate::register_spans::pure(&ins.op)
                && !matches!(ins.op, Enter | GetIvar | Jump | JumpIf | JumpNot | JumpNil | Return | ReturnNil | ReturnTrue | ReturnFalse | Send)
                || ins.op == Send && !ins.args.get(1).and_then(|i| record.symbols.get(*i as usize)).is_some_and(|name| matches!(name.as_str(), "==" | "respond_to?"))
        })
    {
        return None;
    }
    let key = (
        call.rid,
        match &call.receiver {
            Value::Saved(id) if stable(m, *id) => Argument::Saved(*id),
            _ => Argument::ReceiverIndependent,
        },
        call.args
            .iter()
            .map(|arg| Argument::from(m, arg))
            .collect::<Option<Vec<_>>>()?,
    );
    {
        let mut cache = m.pure_summaries.borrow_mut();
        if let Some(result) = cache.results.get(&key).cloned() {
            cache.hits += u64::from(result.is_some());
            return result;
        }
        if cache.results.len() >= 512 {
            return None;
        }
    }
    let result = prove(m, call, visits);
    m.pure_summaries
        .borrow_mut()
        .results
        .insert(key, result.clone());
    result
}

fn logger_result(m: &Machine, call: &Call, visits: &mut u64) -> Option<Value> {
    let [message] = call.args.as_slice() else { return None };
    if !m.rack_resources || expr::types(message) != Some(Types::BYTES)
        || crate::control_context::active(&m.stack) != Value::Nil
        || m.state.object(&call.receiver).ok()?.class != "Logger"
    {
        return None;
    }
    let borrow = Borrow::capture(&m.state, &call.receiver, &[message])?;
    let key = (call.rid, borrow);
    let forbidden = {
        let mut cache = m.pure_summaries.borrow_mut();
        if let Some(proved) = cache.logger.get(&key).copied() {
            cache.hits += u64::from(proved);
            return proved.then_some(Value::Bool(true));
        }
        if cache.logger.len() >= 32 {
            return None;
        }
        cache.saved_reads.get_or_insert_with(|| {
            m.world.objects.keys().copied().map(Value::Saved)
                .chain(m.world.classes.keys().map(|name| Value::Class(name.as_str().into())))
                .collect()
        }).clone()
    };
    let mut child = m.clone();
    child.stack.clear();
    child.effects.clear();
    child.types.clear();
    child.outer_homes.clear();
    child.state = Default::default();
    child.state.forbidden_saved_reads = forbidden;
    child.expressions = Default::default();
    child.heap_strings = Default::default();
    child.native_frame = None;
    child.region_materializations = None;
    child.iterator_return = None;
    child.iterator_hash_source = None;
    child.iterator_append_target = None;
    child.iterator_local_start = None;
    child.iterator_expression_start = None;
    child.array_callback_depth = 0;
    child.pure_array_callback = false;
    child.hash_callback = false;
    child.counts = Default::default();
    child.node_budget = 256;
    let body = crate::request_resources::body(&mut child.expressions.borrow_mut(), child.rack_binary);
    let (receiver, formal) = key.1.bind(&mut child.state, false, Some(&body)).ok()?;
    let message = child.expressions.borrow_mut().fresh(Expr::Parameter {
        encoding: None, valid: false, pair: None, private_pair: false,
    }, Types::BYTES);
    let argument = message.clone();
    child.enter_for(Call { receiver, args: vec![message], ..call.clone() }, "logger proof").ok()?;
    let completion = child.run();
    *visits += child.counts.instructions;
    let result = Value::Bool(true);
    let proved = matches!(completion, Ok(Completion::Return(ref value)) if *value == result)
        && child.effects.is_empty() && child.state.world_ivars.is_empty()
        && child.state.aliases.is_empty()
        && !crate::return_region::frozen_result(&child.expressions.borrow(), &argument, &child.state)
        && formal.verify(&child.state, &result).is_ok();
    m.pure_summaries.borrow_mut().logger.insert(key, proved);
    proved.then_some(result)
}

fn prove(entry: &Machine, call: &Call, visits: &mut u64) -> Option<Value> {
    let mut m = entry.clone();
    m.enter_for(call.clone(), "narrow result proof").ok()?;
    for _ in 0..LIMIT {
        let a = m.stack.last()?;
        let pc = a.pc;
        let ins = a.record.instructions.get(pc)?;
        let permitted = match ins.op {
            // The result must not depend on the method receiver.
            LoadSelf => matches!(a.receiver, Value::Saved(id) if stable(&m, id)),
            GetIvar => matches!(a.receiver, Value::Saved(id) if stable(&m, id)),
            Move => ins.args.get(1).is_some_and(|&index| index != 0),
            Enter | Jump | JumpIf | JumpNot | JumpNil | Return | ReturnNil | ReturnTrue
            | ReturnFalse => ins.args.first().is_none_or(|&slot| {
                !matches!(ins.op, JumpIf | JumpNot | JumpNil | Return) || slot != 0
            }),
            Send => {
                let [dest, selector, 1] = ins.args.as_ref() else {
                    return None;
                };
                let dest = usize::try_from(*dest).ok().filter(|&dest| dest > 0)?;
                let recv = a.registers.get(dest)?;
                let arg = a.registers.get(dest + 1)?;
                match a.record.symbols.get(*selector as usize)?.as_str() {
                    "==" => scalar(recv) && scalar(arg),
                    "respond_to?" => {
                        Argument::from(&m, recv).is_some() && matches!(arg, Value::Symbol(_))
                    }
                    _ => false,
                }
            }
            _ => crate::register_spans::pure(&ins.op),
        };
        if !permitted {
            return None;
        }
        *visits += 1;
        match m.step().ok()? {
            Step::Continue if m.stack.last()?.pc > pc => {}
            Step::Complete(Completion::Control(Value::Transfer {
                kind,
                value,
                target,
            })) if kind.as_ref() == "return" && *target == Value::Nil && scalar(&value) => {
                let frame = m.stack.last()?.frame.local().ok()?;
                m.state.heap.remove(&frame);
                m.state.next_id = entry.state.next_id;
                return (m.state == entry.state
                    && m.effects == entry.effects
                    && m.types == entry.types)
                    .then_some(*value);
            }
            _ => return None,
        }
    }
    None
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
enum Receiver {
    RequestClass(String),
    Saved(u64),
    Class(std::rc::Rc<str>),
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct Signature {
    rid: u64,
    entry: String,
    receiver: Receiver,
    arguments: Vec<Option<Value>>,
}

#[derive(Clone, Debug, Default, serde::Serialize)]
struct Stats {
    proved: usize,
    rejected: usize,
    cache_hits: usize,
    uses: usize,
    context_misses: usize,
    probe_instruction_visits: u64,
    reused_probes: usize,
    reused_probe_visits: u64,
}

#[derive(Clone, Debug)]
struct Proof {
    value: Value,
    reads: im_rc::HashSet<Value>,
    source_ireps: BTreeSet<u64>,
    facts: im_rc::Vector<std::rc::Rc<serde_json::Value>>,
    visits: u64,
}

impl Summaries {
    pub(crate) fn next_pass(&self) -> Self {
        Self { published: self.published.clone(), memos: self.memos.clone(), ..Self::default() }
    }

    pub(crate) fn report(&self) -> serde_json::Value {
        let mut proofs: Vec<_> = self.independent.iter().filter_map(|(signature, candidate)| {
            let Candidate::Proved(proof) = candidate else { return None };
            let mut reads = proof.reads.iter().map(|value| match value {
                Value::Saved(id) => serde_json::json!({"saved_ref": id}),
                Value::Class(name) => serde_json::json!({"class": name}),
                _ => unreachable!("independent proof reads an initialized reference"),
            }).collect::<Vec<_>>();
            reads.sort_by_cached_key(serde_json::Value::to_string);
            let receiver = match &signature.receiver {
                Receiver::RequestClass(class) => serde_json::json!({"request_class": class}),
                Receiver::Saved(id) => serde_json::json!({"saved_ref": id}),
                Receiver::Class(name) => serde_json::json!({"class": name}),
            };
            let arguments = signature.arguments.iter().map(|value| value.as_ref().map_or_else(
                || serde_json::json!({"opaque": true}), |value| serde_json::json!(value),
            )).collect::<Vec<_>>();
            let facts = proof.facts.iter().map(|fact| fact.as_ref()).collect::<Vec<_>>();
            Some(serde_json::json!({
                "irep": signature.rid, "entry": signature.entry, "receiver": receiver,
                "arguments": arguments, "result": proof.value, "source_ireps": proof.source_ireps,
                "saved_reads": reads, "immutable_facts": facts, "probe_instruction_visits": proof.visits,
            }))
        }).collect();
        proofs.sort_by_cached_key(serde_json::Value::to_string);
        let mut report = serde_json::json!({
            "enabled": self.independent_enabled.unwrap_or_else(independent_enabled),
            "attempts": self.independent_attempts, "stats": self.independent_stats,
            "proofs": proofs, "rejection_reasons": self.independent_rejections,
        });
        if let Some(cache) = &self.memos { report["memoized_writes"] = cache.borrow().report(); }
        report
    }
}

fn independent_enabled() -> bool {
    std::env::var("CHIBURU_STATIC_PURE_SUMMARIES").ok()
        .is_none_or(|value| !matches!(value.to_ascii_lowercase().as_str(), "0" | "false" | "no"))
}

#[derive(Debug)]
enum Candidate {
    Seen,
    Failed(&'static str),
    Proved(Proof),
}

fn independent_result(m: &mut Machine, call: &Call, visits: &mut u64) -> Result<Value, &'static str> {
    let entry = call.entry.as_ref().ok_or("source summary: unnamed body")?;
    if !m.rack_resources || m.contracts.is_none() || !m.world.dispatch_unchanged() {
        return Err("source summary: dispatch contract unavailable");
    }
    if call.closure != Value::Nil || call.block != Value::Nil { return Err("source summary: closure or block"); }
    if !call.keywords.is_empty() { return Err("source summary: keywords"); }
    if m.world.snapshot["core_methods"][entry].as_u64() == Some(call.rid) {
        return Err("source summary: core method");
    }
    if !probe_signature(m.records.get(&call.rid).ok_or("missing method body")?, call.args.len()) {
        return Err("source summary: arity or entry instruction");
    }
    let receiver = match &call.receiver {
        Value::Local(_) => {
            let object = m.state.object(&call.receiver).map_err(|_| "source summary: missing receiver")?;
            if object.kind != "Instance" { return Err("source summary: receiver kind"); }
            Receiver::RequestClass(object.class.clone())
        }
        Value::Saved(id) => Receiver::Saved(*id),
        Value::Class(name) => Receiver::Class(name.clone()),
        _ => return Err("source summary: receiver kind"),
    };
    let key = Signature {
        rid: call.rid,
        entry: entry.clone(),
        receiver,
        arguments: call.args.iter().map(|value| {
            (scalar(value) || matches!(value, Value::Class(_))).then(|| value.clone())
        }).collect(),
    };
    let cached = {
        let mut cache = m.pure_summaries.borrow_mut();
        let enabled = cache.independent_enabled.get_or_insert_with(independent_enabled);
        if !*enabled {
            return Err("source summary: disabled");
        }
        match cache.independent.get(&key) {
            Some(Candidate::Proved(proof)) => {
                let proof = proof.clone();
                cache.independent_stats.cache_hits += 1;
                Some(proof)
            }
            Some(Candidate::Failed(reason)) => return Err(*reason),
            Some(Candidate::Seen) if cache.independent_attempts < PROBE_ATTEMPTS => {
                cache.independent_attempts += 1;
                None
            }
            Some(Candidate::Seen) => return Err("source summary: proof budget"),
            None => {
                if cache.independent.len() < PROBE_KEYS {
                    let mut reason = "source summary: first signature encounter";
                    if m.profile_run.methods.is_some() {
                        let prior = || cache.independent.keys().filter(|s| s.rid == key.rid);
                        if prior().any(|s| s.entry == key.entry && s.receiver == key.receiver) {
                            reason = "source summary: new argument signature";
                        } else if prior().any(|s| s.entry == key.entry && s.arguments == key.arguments) {
                            reason = "source summary: new receiver signature";
                        } else if prior().next().is_some() {
                            reason = "source summary: new call signature";
                        }
                    }
                    cache.independent.insert(key, Candidate::Seen);
                    return Err(reason);
                }
                return Err("source summary: signature capacity");
            }
        }
    };
    let proof = match cached {
        Some(proof) => proof,
        None => {
            let before = *visits;
            // A fresh probe has no request heap or representation flags. Share
            // successful proofs for the initialized source, then recheck reads
            // against the caller below. The per-pass attempt order is unchanged.
            let reusable = m.world.dispatch_unchanged() && !m.world.request_dispatch_changed
                && !m.world.request_constants_changed && m.world.request_classes.is_empty()
                && m.world.request_lexical.is_empty() && m.world.request_closures.is_empty();
            let published = reusable.then(|| m.pure_summaries.borrow().published.clone());
            let prior = published.as_ref().and_then(|proofs| proofs.borrow().get(&key).cloned());
            let reused = prior.is_some();
            let result = prior.map_or_else(|| probe(m, call, &key, visits), Ok);
            let mut cache = m.pure_summaries.borrow_mut();
            cache.independent_stats.probe_instruction_visits += *visits - before;
            match result {
                Ok(proof) => {
                    cache.independent_stats.proved += 1;
                    if reused {
                        cache.independent_stats.reused_probes += 1;
                        cache.independent_stats.reused_probe_visits += proof.visits;
                    } else {
                        if let Some(published) = published {
                            let mut proofs = published.borrow_mut();
                            if proofs.len() < PROBE_KEYS { proofs.insert(key.clone(), proof.clone()); }
                        }
                    }
                    cache.independent.insert(key, Candidate::Proved(proof.clone()));
                    proof
                }
                Err(reason) => {
                    cache.independent_stats.rejected += 1;
                    *cache.independent_rejections.entry(reason).or_default() += 1;
                    cache.independent.insert(key, Candidate::Failed(reason));
                    return Err(reason);
                }
            }
        }
    };
    if proof.reads.iter().any(|value| {
        m.state.world_ivars.contains_key(value) || m.state.forbidden_saved_reads.contains(value)
            || m.state.aliases.contains_key(value) && !matches!(value, Value::Saved(id)
                if m.world.objects[id]["kind"] == "String"
                    && !m.state.escaped_bytes.contains(&m.resolve(value)) && m.saved_unchanged(*id))
    }) {
        m.pure_summaries.borrow_mut().independent_stats.context_misses += 1;
        return Err("source summary: saved dependency changed");
    }
    let mut cache = m.pure_summaries.borrow_mut();
    cache.hits += 1;
    cache.independent_stats.uses += 1;
    Ok(proof.value)
}

fn probe_signature(record: &crate::flow::Record, nargs: usize) -> bool {
    record.instructions.first().is_some_and(|ins| {
        let [spec] = ins.args.as_ref() else { return false };
        if ins.op != Enter || spec & !0x00ff_ffff != 0 {
            return false;
        }
        let required = ((spec >> 18) & 31) as usize;
        let optional = ((spec >> 13) & 31) as usize;
        let rest = spec & (1 << 12) != 0;
        let post = ((spec >> 7) & 31) as usize;
        nargs >= required + post && (rest || nargs <= required + optional + post)
    })
}

const OPAQUE: &str = "pure_summary_argument";

#[cfg(test)]
#[test]
fn a_new_pass_reuses_only_proofs_for_the_initialized_world() {
    use crate::{admission::Contracts, world::World};
    let mut world = World::new(serde_json::json!({
        "classes": {}, "methods": {}, "objects": [], "ireps": [{
            "id": 1, "nregs": 2, "ilen": 5,
            "instructions": [{"pc":0, "op":"ENTER", "args":[0]}, {"pc":4, "op":"RETTRUE"}]
        }]
    })).unwrap();
    world.cache_analysis();
    let source = Machine::new(world.clone()).unwrap();
    let call = Call {
        rid: 1, entry: Some("Example#answer".into()), receiver: Value::Class("Example".into()),
        args: vec![], closure: Value::Nil, block: Value::Nil, keywords: vec![], destination: 0,
    };
    let probe_visits = |constants_changed| {
        let mut pass = source.fresh_analysis_pass();
        pass.rack_resources = true;
        pass.contracts = Some(Contracts::new(world.clone()));
        pass.world.request_constants_changed = constants_changed;
        pass.pure_summaries.borrow_mut().independent_enabled = Some(true);
        let mut visits = 0;
        assert_eq!(independent_result(&mut pass, &call, &mut visits), Err("source summary: first signature encounter"));
        assert_eq!(independent_result(&mut pass, &call, &mut visits), Ok(Value::Bool(true)));
        visits
    };
    let initial_visits = probe_visits(false);
    assert!(initial_visits > 0);
    assert_eq!(probe_visits(false), 0);
    assert_eq!(probe_visits(true), initial_visits);
}

fn opaque(value: &Value) -> bool {
    matches!(value, Value::Record(kind, _) if kind.as_ref() == OPAQUE)
}

fn probe(entry: &Machine, call: &Call, signature: &Signature, visits: &mut u64) -> Result<Proof, &'static str> {
    let mut m = entry.summary_probe(PROBE_LIMIT);
    let receiver = match &signature.receiver {
        Receiver::Saved(id) => Value::Saved(*id),
        Receiver::Class(name) => Value::Class(name.clone()),
        Receiver::RequestClass(class) => {
            let (receiver, state) = m.state.allocate(class, "Instance", Default::default(), vec![]);
            m.state = state;
            receiver
        }
    };
    let args = signature.arguments.iter().map(|argument| {
        argument.clone().unwrap_or_else(|| Value::Record(OPAQUE.into(), Default::default()))
    }).collect();
    let initial = m.state.clone();
    let external = matches!(signature.receiver, Receiver::RequestClass(_)).then(|| receiver.clone());
    m.enter_for(Call { receiver, args, ..call.clone() }, "independent result proof").map_err(|_| "invalid activation")?;
    let result = run_probe(&mut m, call.rid, external.as_ref());
    *visits += m.counts.instructions;
    let (value, mut reads, source_ireps, hash_keys) = result?;
    let materialized = m.region_materializations.take().ok_or("missing probe materializations")?;
    crate::return_region::discard_materializations(&initial, &mut m.state, &materialized)
        .ok_or("saved object changed during proof")?;
    reads.extend(materialized.keys().copied().map(Value::Saved));
    for key in hash_keys {
        m.state.frozen_bytes.remove(&key);
    }
    m.state = m.state.project(&[], &initial, false);
    m.state.next_id = initial.next_id;
    if m.state != initial || !m.effects.is_empty() || !m.types.is_empty() {
        return Err("observable state or effects");
    }
    Ok(Proof { value, reads, source_ireps, facts: m.world.facts, visits: m.counts.instructions })
}

type ProbeReads = im_rc::HashSet<Value>;
type ProbeResult = (Value, ProbeReads, BTreeSet<u64>, im_rc::HashSet<Value>);

fn run_probe(m: &mut Machine, rid: u64, external: Option<&Value>) -> Result<ProbeResult, &'static str> {
    let mut reads = ProbeReads::new();
    let mut source_ireps = BTreeSet::from([rid]);
    let mut hash_keys = im_rc::HashSet::new();
    loop {
        let expected_call = probe_instruction(m, &mut reads, external)?;
        let frame = m.stack.last().ok_or("missing activation")?;
        let old_frozen_keys = (frame.record.instructions[frame.pc].op == Hash)
            .then(|| m.state.frozen_bytes.clone());
        match m.step().map_err(|error| match error {
            crate::builtins::Failure::Ruby(_) | crate::builtins::Failure::Control(_) => "exception or nonlocal transfer",
            _ if m.counts.instructions > PROBE_LIMIT => "probe instruction budget",
            _ => "instruction refused",
        })? {
            Step::Continue if expected_call.is_none() => {
                if let Some(old) = old_frozen_keys {
                    hash_keys.extend(m.state.frozen_bytes.iter().filter(|key| !old.contains(*key)).cloned());
                }
            }
            Step::Call(call) if Some(call.rid) == expected_call
                || expected_call.is_none() && call.entry.as_deref().is_some_and(|entry| {
                    m.world.snapshot["core_methods"][entry].as_u64() == Some(call.rid)
                }) => {
                enter_probe(m, call, ReturnTo::Caller, &mut source_ireps)?;
            }
            Step::RespondTo(call) if expected_call.is_none() => {
                enter_probe(m, call, ReturnTo::RespondTo, &mut source_ireps)?;
            }
            Step::Construct(call) if expected_call.is_none() && external != Some(&call.receiver) => {
                let instance = call.receiver.clone();
                enter_probe(m, call, ReturnTo::Constructor(instance), &mut source_ireps)?;
            }
            Step::Complete(completion)
                if matches!(&completion, Completion::Control(Value::Transfer { kind, .. })
                    if matches!(kind.as_ref(), "return" | "jump")) => {
                let frame = m.stack.last().ok_or("missing activation")?.frame.local()
                    .map_err(|_| "invalid activation")?;
                let depth = m.stack.len();
                let completion = m.unwind(completion).map_err(|_| "return refused")?;
                if m.stack.len() < depth {
                    m.state.heap.remove(&frame);
                }
                if let Some(Completion::Return(value)) = completion {
                    if !matches!(value, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Saved(_) | Value::Class(_)) {
                        return Err("unrepresentable result");
                    }
                    return Ok((value, reads, source_ireps, hash_keys));
                }
            }
            _ => return Err("runtime branch, effect or transfer"),
        }
    }
}

fn enter_probe(
    m: &mut Machine, call: Call, continuation: ReturnTo, source_ireps: &mut BTreeSet<u64>,
) -> Result<(), &'static str> {
    let record = m.records.get(&call.rid).ok_or("missing source callee")?;
    let local_block = |value: &Value| match value {
        Value::Block { frame, .. } => m.state.heap.contains_key(frame),
        Value::Nil => true,
        _ => false,
    };
    if m.stack.len() >= 64
        || call.closure == Value::Nil && !probe_signature(record, call.args.len())
        || !local_block(&call.closure) || !local_block(&call.block)
    {
        return Err("unsupported source callee");
    }
    source_ireps.insert(call.rid);
    m.enter_with(call, continuation).map_err(|_| "invalid activation")
}

fn probe_instruction(
    m: &mut Machine, reads: &mut ProbeReads, external: Option<&Value>,
) -> Result<Option<u64>, &'static str> {
    m.resolve_registers().map_err(|_| "invalid activation")?;
    let frame = m.stack.last().ok_or("missing activation")?;
    let ins = frame.record.instructions.get(frame.pc).ok_or("missing instruction")?;
    let dest = ins.args.first().copied().unwrap_or(0) as usize;
    let operand = |n| ins.args.get(n).copied().map(|v: i64| v as usize).ok_or("missing operand");
    let reg = |n| frame.registers.get(n).ok_or("register outside activation");
    let zero = Value::int(0);
    let (receiver, selector, args, implicit) = match ins.op {
        GetIvar | SetIvar => {
            if external == Some(&frame.receiver) {
                return Err("request receiver ivar");
            }
            if matches!(frame.receiver, Value::Saved(_) | Value::Class(_)) {
                if ins.op == SetIvar {
                    return Err("observable state or effects");
                }
                reads.insert(frame.receiver.clone());
            }
            return Ok(None);
        }
        JumpIf | JumpNot | JumpNil if opaque(reg(dest)?) => return Err("opaque truth"),
        RangeInclusive | RangeExclusive if opaque(reg(dest)?) || opaque(reg(dest + 1)?) =>
            return Err("opaque range endpoint"),
        ArrayRef => {
            let source = reg(operand(1)?)?;
            if opaque(source) {
                return Err("opaque destructuring");
            }
            if matches!(source, Value::Saved(_)) {
                reads.insert(source.clone());
            }
            return Ok(None);
        }
        ArrayPush | ArrayConcat | HashConcat => {
            let kind = if ins.op == HashConcat { "Hash" } else { "Array" };
            let target = reg(dest)?;
            let old_len = if kind == "Array" && *target == Value::Nil {
                0
            } else {
                collection_len(m, target, kind).ok_or("collection write needs a private target")?
            };
            let added = if ins.op == ArrayPush {
                operand(1)?
            } else {
                let source = reg(dest + 1)?;
                if kind == "Array" && *source == Value::Nil {
                    0
                } else {
                    collection_len(m, source, kind).ok_or("collection copy needs a private source")?
                }
            };
            if old_len.saturating_add(added) > COLLECTION_LIMIT {
                return Err("private collection size budget");
            }
            return Ok(None);
        }
        Hash => {
            let count = operand(1)?;
            if count > COLLECTION_LIMIT {
                return Err("private collection size budget");
            }
            for i in 0..count {
                let key = reg(dest + 2 * i)?;
                if !scalar(key) && m.expressions.borrow().literal_content(key).is_none() {
                    return Err("Hash literal needs known keys");
                }
            }
            return Ok(None);
        }
        BlockCall => {
            let receiver = reg(dest)?;
            let args = frame.registers.get(dest + 1..dest + 1 + operand(1)?)
                .ok_or("call arguments outside activation")?;
            (receiver, "call", args, false)
        }
        Send | SendZero | SendSelf | SendSelfZero | SendBlock | SendSelfBlock => {
            let implicit = matches!(ins.op, SendSelf | SendSelfZero | SendSelfBlock);
            let argc = if matches!(ins.op, SendZero | SendSelfZero) { 0 } else { operand(2)? };
            if argc >= 15 {
                return Err("packed or keyword call");
            }
            if matches!(ins.op, SendBlock | SendSelfBlock)
                && !matches!(reg(dest + 1 + argc)?, Value::Nil | Value::Block { .. })
            {
                return Err("nonlexical block");
            }
            let receiver = if implicit { &frame.receiver } else { reg(dest)? };
            let args = frame.registers.get(dest + 1..dest + 1 + argc).ok_or("call arguments outside activation")?;
            let selector = frame.record.symbols.get(operand(1)?).ok_or("missing selector")?;
            (receiver, selector.as_str(), args, implicit)
        }
        GetIndex => (reg(dest)?, "[]", std::slice::from_ref(reg(dest + 1)?), false),
        GetIndexZero => (reg(operand(1)?)?, "[]", std::slice::from_ref(&zero), false),
        SetIndex => (reg(dest)?, "[]=", frame.registers.get(dest + 1..dest + 3)
            .ok_or("call arguments outside activation")?, false),
        Add | Subtract | Multiply | Equal | Less | LessEqual | Greater | GreaterEqual => {
            let selector = match ins.op {
                Add => "+",
                Subtract => "-",
                Multiply => "*",
                Equal => "==",
                Less => "<",
                LessEqual => "<=",
                Greater => ">",
                GreaterEqual => ">=",
                _ => unreachable!(),
            };
            (reg(dest)?, selector, std::slice::from_ref(reg(dest + 1)?), false)
        }
        AddImmediate | SubtractImmediate | AddImmediateLocal | SubtractImmediateLocal => {
            // Integer immediates still dispatch through the verified intrinsic.
            if !matches!(reg(dest)?, Value::Integer(_)) {
                return Err("arithmetic needs known Integer operands");
            }
            let owner = m.world.owner(reg(dest)?, &m.state).map_err(|_| "unknown method owner")?;
            let selector = if matches!(ins.op, AddImmediate | AddImmediateLocal) { "+" } else { "-" };
            if let Some((rid, closure, key)) = m.world.lookup(&owner, selector, false, true, false, None)
                .map_err(|_| "source method lookup refused")?
            {
                if !closure.is_null() || m.world.snapshot["core_methods"][key].as_u64() != Some(rid) {
                    return Err("overridden immediate arithmetic");
                }
            }
            return Ok(None);
        }
        JumpIf | JumpNot | JumpNil | Jump | JumpUnwind
        | Enter | KeywordPresent | KeywordArg | KeywordEnd | ArgumentArray
        | Array | Array2 | ObjectClass | GetConstant | GetQualifiedConstant
        | RangeInclusive | RangeExclusive | Intern | Block | Lambda
        | GetUpvar | SetUpvar | BlockPush
        | Return | ReturnNil | ReturnTrue | ReturnFalse | ReturnSelf => return Ok(None),
        _ if crate::register_spans::pure(&ins.op) => return Ok(None),
        _ => return Err("unsupported probe instruction"),
    };
    if opaque(receiver) || args.iter().any(opaque) {
        return Err("opaque call argument");
    }
    if let Value::Block { rid, .. } = receiver {
        if selector == "call" {
            return Ok(Some(*rid));
        }
    }
    if let Some(link) = &ins.core_fixed {
        return Ok(Some(link.id));
    }
    if let Some(operation) = &ins.core_operation {
        if external == Some(receiver) && !matches!(operation.as_ref(), "__core_block_given" | "__core_type") {
            return Err("unsupported intrinsic or receiver state");
        }
        reads.extend(std::iter::once(receiver).chain(args.iter())
            .filter(|value| matches!(value, Value::Saved(_) | Value::Class(_))).cloned());
        return Ok(None);
    }
    let owner = m.world.owner(receiver, &m.state).map_err(|_| "unknown method owner")?;
    let source = m.world.lookup(&owner, selector, implicit, true, false, None)
        .map_err(|_| "source method lookup refused")?;
    if let Some((rid, closure, key)) = source {
        if !closure.is_null() {
            return Err("captured source method");
        }
        if m.world.snapshot["core_methods"][key].as_u64() != Some(rid) {
            return Ok(Some(rid));
        }
    }
    if external == Some(receiver) && selector != "class"
        || !probe_intrinsic(m, receiver, selector, args)
    {
        return Err("unsupported intrinsic or receiver state");
    }
    reads.extend(std::iter::once(receiver).chain(args.iter())
        .filter(|value| matches!(value, Value::Saved(_) | Value::Class(_))).cloned());
    Ok(None)
}

fn collection_len(m: &Machine, value: &Value, kind: &str) -> Option<usize> {
    let object = m.state.object(value).ok()?;
    (object.kind == kind && object.class == kind).then(|| {
        if kind == "Array" { object.data.len() } else { object.pairs.len() }
    })
}

fn probe_intrinsic(m: &Machine, receiver: &Value, selector: &str, args: &[Value]) -> bool {
    if matches!((selector, args),
        ("class" | "nil?" | "!", []) | ("respond_to?", [Value::Symbol(_)] | [Value::Symbol(_), Value::Bool(_)])
    ) {
        return true;
    }
    if let Some(len) = collection_len(m, receiver, "Array") {
        return match (selector, args) {
            ("length" | "size" | "empty?" | "first" | "last" | "pop" | "clear", []) => true,
            ("[]" | "at", [Value::Integer(_)]) => true,
            ("[]=", [index @ Value::Integer(_), _]) => index.small()
                .is_ok_and(|i| i >= -(len as i64) && i < COLLECTION_LIMIT as i64),
            ("<<" | "push", [_]) => len < COLLECTION_LIMIT,
            _ => false,
        };
    }
    if let Some(len) = collection_len(m, receiver, "Hash") {
        return match (selector, args) {
            ("length" | "size" | "empty?" | "clear", []) => true,
            ("[]" | "key?" | "has_key?" | "delete", [key]) => scalar(key),
            ("[]=" | "store", [key, _]) => scalar(key) && len < COLLECTION_LIMIT,
            _ => false,
        };
    }
    let text = |value: &Value| {
        expr::types(value) == Some(Types::BYTES) || matches!(value, Value::Saved(id)
            if m.world.objects.get(id).is_some_and(|row| row["kind"] == "String"
                && row["singleton_class"].is_null()
                && row.get("class").is_none_or(|class| class == "String")))
    };
    if text(receiver) {
        return match (selector, args) {
            ("empty?" | "frozen?" | "bytesize" | "length" | "size" | "to_i" | "to_s" | "to_str"
                | "ascii_only?" | "valid_encoding?" | "encoding" | "dup" | "b" | "ord", []) => true,
            ("getbyte" | "byteslice", [Value::Integer(_)]) => true,
            ("byteslice", [Value::Integer(_), Value::Integer(_)]) => true,
            ("+" | "==" | "eql?" | "start_with?" | "end_with?" | "include?", [other]) => text(other),
            _ => false,
        };
    }
    match (selector, args) {
        ("new" | "allocate", _) => matches!(receiver, Value::Class(_)),
        ("frozen?", []) => true,
        ("is_a?" | "kind_of?" | "instance_of?", [Value::Class(_)]) => true,
        _ if matches!(receiver, Value::Local(_)) => false,
        ("[]", [Value::Symbol(_)]) => matches!(receiver, Value::Saved(id)
            if m.world.objects.get(id).is_some_and(|row| row["kind"] == "Hash")),
        ("==" | "!=" | "===" | "equal?", [right]) => scalar(receiver) && scalar(right),
        ("to_i" | "to_int" | "__to_int" | "to_s", []) => scalar(receiver),
        ("abs" | "-@", []) => matches!(receiver, Value::Integer(_)),
        ("+" | "-" | "*" | "/" | "%" | "&" | "|" | "<" | "<=" | ">" | ">=", [Value::Integer(_)]) =>
            matches!(receiver, Value::Integer(_)),
        _ => false,
    }
}
