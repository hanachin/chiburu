//! Partial evaluation after an ordered operation. Discover the inputs of a
//! continuation by interpreting it with opaque operands. Only observations
//! refine the projection. Copying a register needs no knowledge of its value.
use super::{Call, Control, Input, Machine, Outcome, Probe, Summary, Value, stable_dispatch};
use crate::{expr::{Expr, Types}, machine::Activation, opcode::Opcode::*};

mod demand;
mod lexical;
use demand::{reader, source};
use std::{collections::{BTreeMap, BTreeSet, HashMap, HashSet}, rc::Rc};

const MAX_SITES: usize = 64;
// Bound the memory for candidate signatures separately from proven entries.
const MAX_OBSERVATIONS: usize = MAX_SITES * 4;
const MAX_INPUTS: usize = 128;
const WORK_LIMIT: u64 = 1024;
const MAX_REFINEMENTS: usize = 16;

#[derive(Debug, Default)]
pub(super) struct Cache {
    entries: HashMap<Location, Vec<Entry>>,
    // A first sighting is a scheduling hint, never a positive or negative proof.
    // An ordinary pass followed by specialization is not evidence that
    // either context will revisit the interval. Only proven entries cross it.
    seen: HashSet<(bool, Location, Signature)>,
    deferred: usize,
    repeated: usize,
    // Separate discovery budgets for ordinary/specialized frames and
    // effects, forks, straight lines and entries. A cached proof needs no budget.
    budgets: [[usize; 4]; 2],
    native: NativeStats,
    attempts: usize,
    uses: usize,
    hits: usize,
    carried: usize,
    work: u64,
    control: Control,
    flow_attempts: usize,
    flow_uses: usize,
    linear: usize,
    blocks: usize,
    captures: usize,
    handlers: usize,
    loops: usize,
}

#[derive(Debug, Default, serde::Serialize)]
struct NativeStats {
    attempts: usize,
    probe_visits: u64,
    uses: usize,
    hits: usize,
    joins: usize,
    flow_uses: usize,
    entries: usize,
    projected: usize,
    projection_misses: usize,
}

impl Cache {
    pub(super) fn report(&self) -> serde_json::Value {
        serde_json::json!({
            "native": self.native,
            "deferred": self.deferred, "repeated": self.repeated,
            "attempts": self.attempts, "uses": self.uses, "hits": self.hits,
            "carried": self.carried, "probe_visits": self.work,
            "branches": self.control.branches, "joins": self.control.joins,
            "flow_attempts": self.flow_attempts, "flow_uses": self.flow_uses, "linear": self.linear,
            "blocks": self.blocks, "capture_writes": self.captures,
            "handlers": self.handlers, "loops": self.loops,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct Location {
    rid: u64,
    entry: Option<String>,
    scoped: bool,
    linear: bool,
    slots: Vec<lexical::Slot>,
    pc: usize,
    limit: usize,
}

#[derive(Debug)]
struct Entry {
    demand: Demand,
    signature: Signature,
    summary: Option<Rc<Summary>>,
}

// A path is relative to the frame at the cut. Register zero denotes self.
// Paths never contain caller heap IDs. The first path to an instance is
// canonical; other paths bind the same slot, including back edges.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
struct Path(usize, Vec<String>);

#[derive(Debug, Default, Clone, PartialEq, Eq)]
struct Demand {
    registers: BTreeSet<usize>,
    fields: BTreeMap<Path, BTreeSet<String>>,
    whole: BTreeSet<Path>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct Signature {
    registers: Vec<Option<usize>>,
    overlay: Vec<(String, usize)>,
    inputs: Vec<Parameter>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
enum Parameter {
    // Independent slots even if the caller happens to pass equal values.
    // A proof may copy them, but cannot compare or inspect them.
    Carry,
    Scalar(Input),
    Instance { class: String, frozen: bool, fields: Vec<(String, usize)> },
}

#[derive(Default)]
struct Bindings {
    inputs: Vec<Parameter>,
    actuals: Vec<Value>,
    paths: Vec<Path>,
    complete: BTreeSet<usize>,
}

impl Bindings {
    fn push(&mut self, parameter: Parameter, value: Value, path: Path) -> Option<usize> {
        let index = self.inputs.len();
        if index >= MAX_INPUTS { return None; }
        self.inputs.push(parameter);
        self.actuals.push(value);
        self.paths.push(path);
        Some(index)
    }

    fn capture(&mut self, m: &Machine, original: &Value, path: Path, demand: &Demand,
        whole: bool) -> Option<usize> {
        let value = m.resolve(original);
        if let Some(i) = self.actuals.iter().enumerate().position(|(i, known)|
            !matches!(self.inputs[i], Parameter::Carry) && *known == value)
        {
            if whole && matches!(self.inputs[i], Parameter::Instance { .. }) && !self.complete.contains(&i) {
                return None;
            }
            return Some(i);
        }
        if let Value::Local(id) = value {
            let object = m.state.object(&value).ok()?;
            if object.kind == "Instance" && object.data.is_empty() && object.site.is_empty()
                && object.pairs.is_empty() && object.default == Value::Nil
                && !object.class.starts_with("Host::") && !m.state.world_ivars.contains_key(&value)
            {
                let index = self.push(Parameter::Instance {
                    class: object.class.clone(), frozen: m.state.frozen.contains(&id), fields: vec![],
                }, value, path.clone())?;
                let fields = self.fields(m, index, &object.ivars, &path, demand, whole)?;
                let Parameter::Instance { fields: slots, .. } = &mut self.inputs[index] else { unreachable!() };
                *slots = fields;
                return Some(index);
            }
        } else if let Some((input, actual)) = Input::capture(m, &value) {
            return self.push(Parameter::Scalar(input), actual, path);
        }
        if whole { return None; }
        self.push(Parameter::Carry, original.clone(), path)
    }

    fn fields(&mut self, m: &Machine, owner: usize, row: &indexmap::IndexMap<String, Value>,
        path: &Path, demand: &Demand, whole: bool) -> Option<Vec<(String, usize)>> {
        let whole = whole || demand.whole.contains(path);
        if whole {
            // A projected object can have additional, unrepresented ivars.
            if !super::complete_object(m, &self.actuals[owner]) { return None; }
            self.complete.insert(owner);
        }
        let mut fields = vec![];
        let mut bind = |key: &String, value: &Value| -> Option<()> {
            // Optional slots, decimal storage and shared cells require
            // their normal field access semantics, even for a plain move.
            if matches!(value, Value::Record(..)) || crate::request_environment::shared(value).is_some() {
                return None;
            }
            let mut child = path.clone();
            child.1.push(key.clone());
            let slot = self.capture(m, value, child, demand, whole)?;
            fields.push((key.clone(), slot));
            Some(())
        };
        if whole {
            for (k, v) in row { bind(k, v)?; }
        } else if let Some(keys) = demand.fields.get(path) {
            // Omitted and observed-absent are different. The demand records
            // the names checked, the signature records just those present.
            for key in keys {
                if let Some(value) = row.get(key) { bind(key, value)?; }
            }
        }
        Some(fields)
    }
}

impl Location {
    fn capture(frame: &Activation, m: &Machine, limit: usize, origin: Origin) -> Option<Self> {
        if frame.registers.len() != frame.record.nregs || !frame.flow.valid || !frame.flow.context_known
            || frame.entry.as_ref().is_some_and(|entry|
                m.world.snapshot["core_methods"][entry].as_u64() == Some(frame.record.id))
            || frame.entry.is_none() && !matches!(frame.closure, Value::Block { .. })
            || frame.fresh_split.is_some()
            || !matches!(frame.receiver, Value::Saved(_) | Value::Class(_) | Value::Local(_))
                && (m.native_frame.is_none() || Input::capture(m, &frame.receiver).is_none())
            || m.resolve(&frame.receiver) != frame.receiver
            || frame.registers.len() > 512 || frame.registers.first()? != &frame.receiver
        { return None; }
        // These contexts belong to the caller. Keep them in place and
        // permit only operations independent of the hidden frame state.
        let scoped = frame.closure != Value::Nil || frame.block != Value::Nil
            || !frame.record.children.is_empty() || !frame.keywords.is_empty()
            || !frame.exception_contexts.is_empty() || !frame.handled.is_empty()
            || crate::control_context::active(&m.stack) != Value::Nil
            || m.state.object(&frame.frame).ok()?.ivars.get("backref") != Some(&Value::Nil);
        let slots = lexical::Slot::collect(frame, limit);
        Some(Self { rid: frame.record.id, entry: frame.entry.clone(), pc: frame.pc, limit, scoped, slots,
            linear: origin.linear() })
    }
}

struct Bound {
    targets: Vec<lexical::Target>,
    signature: Signature,
    actuals: Vec<Value>,
    paths: Vec<Path>,
    complete: BTreeSet<usize>,
}

impl Demand {
    fn bind(&self, m: &Machine, frame: &Activation, site: &Location) -> Option<Bound> {
        let mut bindings = Bindings::default();
        let root = Path(0, vec![]);
        bindings.capture(m, &frame.receiver, root.clone(), self, false)?;
        if matches!(bindings.inputs[0], Parameter::Carry) { return None; }
        let live = m.register_liveness(frame)?;
        let live = live.before.get(frame.pc)?;
        let mut registers = vec![Some(0)];
        for (i, value) in frame.registers.iter().enumerate().skip(1) {
            let path = Path(i, vec![]);
            registers.push(if !live.bit(i as u64) { None }
                else if self.registers.contains(&i) {
                    Some(bindings.capture(m, value, path, self, false)?)
                } else {
                    Some(bindings.push(Parameter::Carry, value.clone(), path)?)
                });
        }
        let mut targets = Vec::new();
        for slot in &site.slots {
            let mut target = slot.bind(m, frame, &targets)?;
            let index = registers.len();
            let path = Path(index, vec![]);
            let value = &target.value;
            let binding = if self.registers.contains(&index) {
                bindings.capture(m, value, path, self, false)?
            } else {
                bindings.push(Parameter::Carry, value.clone(), path)?
            };
            // Resolution can replace an alias without a Ruby assignment.
            // Compare the output to the value actually passed to the proof.
            target.value = bindings.actuals[binding].clone();
            registers.push(Some(binding));
            targets.push(target);
        }
        let mut overlay = vec![];
        if let Some(row) = m.state.world_ivars.get(&frame.receiver) {
            let Value::Saved(_) = frame.receiver else { return None };
            overlay = bindings.fields(m, 0, row, &root, self, false)?;
        }
        if self.whole.contains(&root) { bindings.complete.insert(0); }
        let Bindings { inputs, actuals, paths, complete } = bindings;
        Some(Bound { targets, signature: Signature { registers, overlay, inputs }, actuals, paths, complete })
    }
}

// The same check guards both arms and every nested call. A missing input
// stops the probe before that instruction; a verified earlier cut survives.
pub(super) struct Guard<'a> {
    site: &'a Location,
    bound: &'a Bound,
    demand: &'a Demand,
    next: &'a mut Demand,
}

impl Guard<'_> {
    pub(super) fn linear(&self) -> bool { self.site.linear }
    pub(super) fn stay_in_frame(&self) -> bool { self.site.scoped || self.site.linear }
    pub(super) fn scoped(&self) -> bool { self.site.scoped }

    // A one-sided assignment needs the incoming value on the other arm.
    // This is an observation even when no instruction reads the slot.
    pub(super) fn observe_join(&mut self, inputs: &[Value], a: &Value, b: &Value) {
        if a == b { return; }
        for value in [a, b] {
            if !matches!(value, Value::Dynamic { types: Types(0), .. }) { continue; }
            if let Some(i) = inputs.iter().position(|v| v == value) {
                let path = &self.bound.paths[i];
                if path.1.is_empty() { self.next.registers.insert(path.0); }
            }
        }
    }

    pub(super) fn transfer_capture(&self, m: &mut Machine) -> Option<()> {
        lexical::Slot::transfer(m, &self.site.slots)
    }

    fn field(&mut self, owner: usize, name: &str) -> Option<()> {
        if self.bound.complete.contains(&owner) { return Some(()); }
        let path = &self.bound.paths[owner];
        if !self.demand.fields.get(path).is_some_and(|keys| keys.contains(name)) {
            self.next.fields.entry(path.clone()).or_default().insert(name.to_owned());
            return None;
        }
        Some(())
    }

    pub(super) fn check(&mut self, m: &Machine, inputs: &[Value], dispatch: &mut Option<(u64, Value)>) -> Option<()> {
        let frame = m.stack.last()?;
        let ins = frame.record.instructions.get(frame.pc)?;
        if crate::register_spans::pure(&ins.op) || matches!(ins.op, Jump | Enter) {
            return Some(());
        }
        if matches!(ins.op, GetIvar | SetIvar) {
            if let Some(owner) = inputs.iter().position(|v| *v == frame.receiver) {
                let name = frame.record.symbols.get(*ins.args.get(1)? as usize)?;
                self.field(owner, name)?;
            }
        }
        let (mut reads, _) = crate::frame_liveness::operands(ins, frame.registers.len());
        let explicit = matches!(ins.op, Send | SendZero | SendBlock);
        let implicit = matches!(ins.op, SendSelf | SendSelfZero | SendSelfBlock);
        let dst = ins.args.first().copied().unwrap_or_default() as usize;
        // Liveness also keeps self for explicit sends. It is not an operand.
        if explicit && dst != 0 { reads.set_bit(0, false); }
        for (r, value) in frame.registers.iter().enumerate() {
            if !reads.bit(r as u64) { continue; }
            let Some(index) = inputs.iter().position(|v| v == value) else { continue; };
            let path = &self.bound.paths[index];
            match &self.bound.signature.inputs[index] {
                Parameter::Carry => {
                    if path.1.is_empty() { self.next.registers.insert(path.0); }
                    return None;
                }
                Parameter::Scalar(_) if index != 0 || !matches!(value, Value::Saved(_)) => continue,
                _ if self.bound.complete.contains(&index) => continue,
                _ => {}
            }
            if (explicit && dst == r || implicit && r == 0)
                && !matches!(ins.op, SendBlock | SendSelfBlock)
                && ins.args.get(2).copied().unwrap_or_default() == 0
            {
                let selector = frame.record.symbols.get(*ins.args.get(1)? as usize)?;
                if let Some(rid) = source(m, value, selector, implicit) {
                    if let Some(name) = reader(m, rid) {
                        self.field(index, name)?;
                    } else {
                        *dispatch = Some((rid, value.clone()));
                    }
                    continue;
                }
            }
            self.next.whole.insert(path.clone());
            return None;
        }
        Some(())
    }
}

impl Bound {
    fn prove(&self, site: &Location, m: &mut Machine, demand: &Demand, next: &mut Demand) -> Option<Summary> {
        let mut inputs = Vec::with_capacity(self.signature.inputs.len());
        for parameter in &self.signature.inputs {
            let value = match parameter {
                // The empty type set belongs to this probe only. A carry
                // slot can survive a move or an identical join unchanged.
                Parameter::Carry => m.expressions.borrow_mut().fresh(Expr::Parameter {
                    encoding: None, valid: false, pair: None, private_pair: false,
                }, Types(0)),
                Parameter::Scalar(input) => input.bind(m),
                Parameter::Instance { class, frozen, .. } => {
                    let (value, state) = m.state.allocate(class, "Instance", Default::default(), vec![]);
                    m.state = state;
                    if *frozen { m.state.frozen.insert(value.local().ok()?); }
                    value
                }
            };
            inputs.push(value);
        }
        for (parameter, value) in self.signature.inputs.iter().zip(&inputs) {
            if let Parameter::Instance { fields, .. } = parameter {
                let bindings = fields.iter().map(|(k, i)| (k, inputs[*i].clone()));
                m.state = m.state.update_ivars(value, bindings).ok()?;
            }
        }
        m.projection_capture.as_ref()?.borrow_mut().bind_inputs(&inputs);
        let receiver = inputs[0].clone();
        if !self.signature.overlay.is_empty() {
            let fields = self.signature.overlay.iter().map(|(k, i)| (k.clone(), inputs[*i].clone())).collect();
            m.state.world_ivars.insert(receiver.clone(), fields);
        }
        let initial = m.state.clone();
        let call = Call { rid: site.rid, receiver, entry: site.entry.clone(), args: vec![],
            closure: Value::Nil, block: Value::Nil, keywords: vec![], destination: 0 };
        let registers = self.signature.registers.iter()
            .map(|i| i.map_or(Value::Nil, |i| inputs[i].clone())).collect();
        m.enter_residual(call, site.pc, registers).ok()?;
        let summary = Probe::new(&initial, true).interval(m, site.pc, site.limit, &inputs,
            Guard { site, bound: self, demand, next })?;
        // Check the actual access log as well, including reads made by an
        // intrinsic and aliases that did not use a direct GETIV instruction.
        if !summary.reads.covered(&inputs[0], |i, name| {
            self.complete.contains(&i) || demand.fields.get(&self.paths[i])
                .is_some_and(|keys| keys.contains(name))
        }) { return None; }
        Some(summary)
    }
}

impl Cache {
    fn get(&mut self, site: Location, m: &Machine, origin: Origin, visits: &mut u64) -> Option<(Rc<Summary>, Bound, bool)> {
        let frame = m.stack.last()?;
        if let Some(entries) = self.entries.get(&site) {
            for entry in entries {
                if let Some(bound) = entry.demand.bind(m, frame, &site) {
                    if bound.signature == entry.signature {
                        return Some((entry.summary.clone()?, bound, true));
                    }
                }
            }
        }
        // Failed transfers must not crowd out continuations after effects.
        let native = m.native_frame.is_some();
        let attempts = &mut self.budgets[native as usize][origin as usize];
        if *attempts >= MAX_SITES { return None; }
        let mut demand = Demand::seed(m, frame, site.limit);
        // A linear computation without a store has no immediate control
        // or state benefit. Wait for the same projected inputs to recur.
        // Keep the cold history bounded independently of the proof cache.
        let mut cold = origin.linear()
            && !super::admission::Sites::get(&frame.flow, &frame.record).updates(site.pc, site.limit);
        let mut remaining = WORK_LIMIT;
        let mut best: Option<(Demand, Bound, Option<Rc<Summary>>)> = None;
        for _ in 0..MAX_REFINEMENTS {
            let Some(bound) = demand.bind(m, frame, &site) else {
                // A hint can reach beyond the first unhandled operation.
                // Retry with empty demand only before any successful bind.
                if best.is_none() && demand != Demand::default() {
                    demand = Demand::default();
                    continue;
                }
                break;
            };
            if cold {
                let key = (native, site.clone(), bound.signature.clone());
                if !self.seen.remove(&key) {
                    if self.seen.len() < MAX_OBSERVATIONS { self.seen.insert(key); }
                    self.deferred += 1;
                    return None;
                }
                self.repeated += 1;
                cold = false;
            }
            let mut next = demand.clone();
            let mut probe = m.summary_probe(remaining);
            probe.ivar_readers = m.ivar_readers.clone();
            let summary = bound.prove(&site, &mut probe, &demand, &mut next);
            let used = probe.counts.instructions;
            *visits += used;
            self.work += used;
            if native { self.native.probe_visits += used; }
            remaining = remaining.saturating_sub(used);
            // Keep the last verified cut if a later demand is unsupported.
            if summary.is_some() || best.as_ref().is_none_or(|(_, _, s)| s.is_none()) {
                best = Some((demand.clone(), bound, summary.map(Rc::new)));
            }
            if demand == next || remaining == 0 { break; }
            demand = next;
        }
        let (demand, bound, summary) = best?;
        *attempts += 1;
        self.native.attempts += usize::from(native);
        self.attempts += 1;
        self.flow_attempts += usize::from(origin.transfer());
        self.entries.entry(site).or_default().push(Entry {
            demand, signature: bound.signature.clone(), summary: summary.clone(),
        });
        Some((summary?, bound, false))
    }
}

// Scoped probes may only see explicit operands. A send is a candidate
// for an intrinsic; the evaluator also requires it to finish in this frame.
pub(super) fn scope_independent(record: &crate::flow::Record, ins: &crate::flow::Instruction) -> bool {
    crate::register_spans::pure(&ins.op) || crate::flow::conditional(&ins.op) || matches!(ins.op,
        Jump | GetUpvar | SetUpvar | GetIvar | SetIvar | Add | Subtract | Multiply
        | AddImmediate | SubtractImmediate | AddImmediateLocal | SubtractImmediateLocal
        | Equal | Less | LessEqual | Greater | GreaterEqual)
        || matches!(ins.op, Send | SendZero) && ins.args.get(1)
            .and_then(|i| record.symbols.get(*i as usize))
            .is_some_and(|name| matches!(name.as_str(),
                "+" | "-" | "*" | "<" | "<=" | ">" | ">=" | "==" | "!=" | "to_i"
                | "bytesize" | "length" | "size" | "empty?" | "valid_encoding?"))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Origin { Effect, Fork, Edge, Entry }

impl Origin {
    fn linear(self) -> bool { matches!(self, Self::Edge | Self::Entry) }
    fn transfer(self) -> bool { matches!(self, Self::Fork | Self::Edge) }
}

// The first PC after argument binding can also follow a control
// transfer. Count that observation once, even when the probe is deferred.
pub(crate) fn at_linear(m: &mut Machine, stop: Option<usize>, entry: bool, visits: &mut u64) -> Option<()> {
    let origin = if entry && m.stack.len() == 1 && m.native_frame.is_some() {
        Origin::Entry
    } else {
        Origin::Edge
    };
    let frame = m.stack.last()?;
    if !frame.flow.valid || !frame.flow.context_known { return None; }
    let sites = super::admission::Sites::get(&frame.flow, &frame.record);
    let end = sites.end(frame.pc, origin == Origin::Entry)?;
    resume(m, Some(stop.map_or(end, |s| s.min(end))), origin, visits)
}

pub(crate) fn after_effect(m: &mut Machine, stop: Option<usize>, visits: &mut u64) -> Option<()> {
    resume(m, stop, Origin::Effect, visits)
}

// Re-enter at a forward fork, even when the operation that led here
// returned through several frames or transferred control to a handler.
// Loop backedges, handler entry and non-local transfers remain graph edges.
pub(crate) fn at_fork(m: &mut Machine, stop: Option<usize>, visits: &mut u64) -> Option<()> {
    let frame = m.stack.last()?;
    let ins = &frame.record.instructions[frame.pc];
    let condition = m.resolve(frame.registers.get(*ins.args.first()? as usize)?);
    Input::capture(m, &condition)?;
    let end = frame.record.instructions.len() - 1;
    let limit = stop.unwrap_or(end).min(end);
    let join = crate::block_flow::join(&frame.record, &frame.flow, frame.pc, limit, 64, |_| true)?;
    // A short-circuit predicate feeding another branch can use the
    // caller's path refinements on its RHS. Keep the two tests together
    // for local_join instead of rebuilding an isolated Boolean selection.
    if frame.flow.normal[frame.pc].contains(&join)
        && frame.record.instructions.get(join).is_some_and(|next|
            crate::flow::conditional(&next.op) && next.args.first() == ins.args.first())
    { return None; }
    resume(m, Some(join), Origin::Fork, visits)
}

fn resume(m: &mut Machine, stop: Option<usize>, origin: Origin, visits: &mut u64) -> Option<()> {
    let flow = origin.transfer();
    let frame = m.stack.last()?;
    let assignment = m.native_frame.as_ref().and_then(|f| f.assignment.as_ref())
        .filter(|_| m.stack.len() == 1).map(|(prefix, _)| prefix.end);
    let limit = stop.into_iter().chain(assignment)
        .chain(m.source_loop.as_ref().filter(|s| frame.frame == s.frame).map(|s| s.pc))
        .chain(m.iterator_return.and_then(|(id, pc, _)| (frame.frame == Value::Local(id)).then_some(pc)))
        .min().unwrap_or(frame.record.instructions.len()).min(frame.record.instructions.len());
    if frame.pc + 1 >= limit || !m.fresh_strings || m.contracts.is_none()
        || m.projection_capture.as_ref().is_some_and(|c| c.borrow().saved.is_some())
        || m.handler_arrival.is_some() || !stable_dispatch(m)
    { return None; }
    let shared = m.pure_summaries.borrow().memos.clone()?;
    let site = Location::capture(frame, m, limit, origin)?;
    let mut shared = shared.borrow_mut();
    let cache = &mut shared.continuations;
    let (summary, bound, hit) = cache.get(site, m, origin, visits)?;
    let actuals = bound.actuals;
    if !summary.reads.permits_bound(m, Some(&frame.receiver))
        || !summary.reads.permits_inputs(m, &actuals)
    {
        // Leave the PC and state untouched. Ordinary execution discovers the
        // first missing projection in Ruby order and restarts specialization.
        cache.native.projection_misses += usize::from(m.native_frame.is_some());
        return None;
    }
    if let Some(native) = &m.native_frame {
        cache.native.entries += usize::from(origin == Origin::Entry);
        cache.native.uses += 1;
        cache.native.hits += usize::from(hit);
        cache.native.joins += summary.control.joins;
        cache.native.flow_uses += usize::from(flow);
        cache.native.projected += usize::from(native.projection.as_ref().is_some_and(|(formal, _)|
            actuals.iter().any(|v| formal.contains(v))));
    }
    summary.reads.replay_inputs(m, &actuals);
    let base = frame.registers.len();
    cache.blocks += usize::from(frame.closure != Value::Nil);
    cache.handlers += usize::from(!frame.handled.is_empty() || !frame.exception_contexts.is_empty()
        || crate::control_context::active(&m.stack) != Value::Nil);
    cache.loops += usize::from(m.source_loop.is_some() || m.iterator_return.is_some());
    cache.flow_uses += usize::from(flow);
    cache.linear += usize::from(origin == Origin::Edge);
    let Outcome::Resume { pc, mut registers } = summary.apply(m, &actuals) else { unreachable!() };
    debug_assert_eq!(registers.len(), base + bound.targets.len());
    for (target, value) in bound.targets.into_iter().zip(registers.drain(base..)) {
        cache.captures += usize::from(target.publish(m, value));
    }
    let frame = m.stack.last_mut().unwrap();
    frame.pc = pc;
    frame.registers = registers;
    // The next graph instruction may reload the caller before a send.
    m.flush().expect("verified continuation frame");
    cache.carried += bound.signature.inputs.iter().filter(|p| matches!(p, Parameter::Carry)).count();
    cache.uses += 1;
    cache.hits += usize::from(hit);
    cache.control.branches += summary.control.branches;
    cache.control.joins += summary.control.joins;
    Some(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::World;

    #[test]
    fn specialization_facts_survive_rebinding_and_separate_proofs() {
        use crate::integer_limits::IntegerDomain;
        use crate::expr::Encoding;
        let world = World::new(serde_json::json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let m = Machine::new(world).unwrap();
        let finite = IntegerDomain::Finite([1, 4, 9, 9, 9, 9]);
        let other = IntegerDomain::Finite([1, 5, 9, 9, 9, 9]);
        let capture = |input: Input| {
            let original = input.bind(&m);
            let (proof, _) = Input::capture(&m, &original).unwrap();
            assert_eq!(input, proof);
            let rebound = proof.bind(&m);
            assert_ne!(original, rebound);
            (proof, rebound)
        };
        let (key, rebound) = capture(Input::Integer(finite));
        assert_eq!(m.expressions.borrow().binding_integer_domain(&rebound), Some(finite));
        assert_ne!(key, capture(Input::Integer(other)).0);
        let text = |valid, literal| Input::String { types: Types::BYTES, encoding: Some(Encoding::Utf8), valid, literal };
        let (valid, _) = capture(text(true, None));
        assert_ne!(valid, capture(text(false, None)).0);
        let bytes = Rc::new(b"hello".to_vec());
        let (known, rebound) = capture(text(true, Some(bytes.clone())));
        assert_ne!(known, valid);
        assert_eq!(m.expressions.borrow().literal_bytes(&rebound).as_ref(), Some(bytes.as_ref()));
    }

    #[test]
    fn projection_keeps_presence_and_aliases_but_ignores_unobserved_graphs() {
        let world = World::new(serde_json::json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let mut m = Machine::new(world).unwrap();
        let (root, state) = m.state.allocate("Box", "Instance", Default::default(), vec![]);
        let (other, state) = state.allocate("Box", "Instance", Default::default(), vec![]);
        m.state = state.write(&root, "@link", root.clone()).unwrap();
        let path = Path(0, vec![]);
        let mut demand = Demand::default();
        demand.fields.insert(path.clone(), BTreeSet::from(["@n".into(), "@link".into()]));
        let project = |m: &Machine| {
            let mut bindings = Bindings::default();
            bindings.capture(m, &root, path.clone(), &demand, false).unwrap();
            bindings.inputs
        };
        let missing = project(&m);
        for i in 0..MAX_INPUTS + 1 {
            m.state = m.state.write(&root, &format!("@hidden{i}"), Value::Environment).unwrap();
        }
        assert_eq!(project(&m), missing);
        m.state = m.state.write(&root, "@n", Value::Nil).unwrap();
        let present = project(&m);
        assert_ne!(present, missing);
        m.state = m.state.write(&root, "@link", other).unwrap();
        assert_ne!(project(&m), present);
        m.state = m.state.write(&root, "@link", root.clone()).unwrap();
        m.state = m.state.write(&root, "@n", Value::int(2)).unwrap();
        assert_ne!(project(&m), present);
    }
}
