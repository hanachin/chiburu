//! Share a method or closed block invocation inside independent initialization proofs.
//! The surrounding method keeps the original frame and its other arguments.
use super::{Call, Machine, Outcome, Probe, Summary, Value, stable_dispatch};
use crate::opcode::Opcode::*;
use std::collections::HashMap;

mod inputs;

const LIMIT: usize = 64;
const BUDGET: u64 = 1024;

#[derive(Debug, Eq, PartialEq, Hash)]
struct Key {
    rid: u64,
    entry: String,
    block: Option<(usize, usize)>,
    graph: inputs::Graph,
}

#[derive(Debug, Default)]
pub(super) struct Calls {
    pub(super) blocks: Cache,
    pub(super) methods: Cache,
}

impl Calls {
    pub(super) fn hits(&self) -> usize { self.blocks.hits + self.methods.hits }
}

#[derive(Debug)]
struct Proof {
    summary: Summary,
    field_only: bool,
}

#[derive(Debug, Default)]
pub(super) struct Cache {
    entries: HashMap<Key, Option<Proof>>,
    hits: usize,
    uses: usize,
    graph_hits: usize,
    stores: usize,
    visits: u64,
}

// Direct field loads need only the named fields. Sending to self or
// letting it escape requires the complete graph, including back edges.
fn projection(body: &crate::flow::Record) -> Option<Vec<String>> {
    let mut fields = Vec::new();
    for ins in &body.instructions {
        match ins.op {
            Enter => continue,
            GetIvar => {
                let name = body.symbols.get(*ins.args.get(1)? as usize)?;
                if !fields.contains(name) { fields.push(name.clone()); }
            }
            LoadSelf | SetIvar | SendSelf | SendSelfZero | SendSelfBlock => return None,
            Send | SendZero if *ins.args.first()? > 0 => continue,
            _ if crate::frame_liveness::operands(ins, body.nregs).0.bit(0) => return None,
            _ => {}
        }
    }
    Some(fields)
}

impl Key {
    fn block(m: &Machine) -> Option<(Self, usize, Vec<Value>)> {
        let frame = m.stack.last()?;
        let pc = frame.pc;
        let ins = frame.record.instructions.get(pc)?;
        let send = frame.record.instructions.get(pc + 1)?;
        if send.op != SendBlock || frame.block != Value::Nil || frame.closure != Value::Nil
            || m.state.object(&frame.frame).ok()?.ivars.get("backref") != Some(&Value::Nil)
            || !frame.record.catch_handlers.is_empty() || frame.fresh_split.is_some()
            || crate::control_context::active(&m.stack) != Value::Nil
        { return None; }
        let dst = *send.args.first()? as usize;
        let count = *send.args.get(2)? as usize;
        let block = *ins.args.first()? as usize;
        if count >= 15 || dst == 0 || block != dst + 1 + count
            || m.register_liveness(frame)?.before.get(pc + 2)?.bit(block as u64)
        { return None; }
        let body = m.records.get(frame.record.children.get(*ins.args.get(1)? as usize)?)?;
        if !body.children.is_empty() || !body.catch_handlers.is_empty() || body.instructions.iter().any(|op|
            matches!(op.op, GetUpvar | SetUpvar | ArgumentArray | BlockPush | Super | Break | ReturnBlock))
        { return None; }
        let operands = frame.registers.get(dst..block)?;
        if !matches!(operands.first()?, Value::Local(_) | Value::Saved(_)) || !stable_dispatch(m) {
            return None;
        }
        let (graph, inputs) = inputs::Graph::capture(m, &frame.receiver, operands, projection(body).as_deref())?;
        Some((Self { rid: frame.record.id, entry: frame.entry.clone()?, block: Some((pc, dst)), graph }, dst, inputs))
    }

    fn method(m: &Machine, call: &Call) -> Option<(Self, Vec<Value>)> {
        let entry = call.entry.as_ref()?;
        if !matches!(call.receiver, Value::Local(_) | Value::Saved(_) | Value::Class(_))
            || !call.keywords.is_empty() || call.block != Value::Nil || call.closure != Value::Nil
            || m.world.snapshot["core_methods"][entry].as_u64() == Some(call.rid)
            || crate::control_context::active(&m.stack) != Value::Nil || !stable_dispatch(m)
        { return None; }
        let body = m.records.get(&call.rid)?;
        if !body.children.is_empty() || !body.catch_handlers.is_empty()
            || !crate::pure_summaries::probe_signature(body, call.args.len())
            || body.instructions.iter().any(|op| matches!(op.op, GetUpvar | SetUpvar | BlockPush | Super | Break | ReturnBlock))
        { return None; }
        let flow = m.flow_for(body);
        if !flow.valid || !flow.context_known || !super::admission::Sites::get(&flow, body).call(body, |_| false) {
            return None;
        }
        let (graph, inputs) = inputs::Graph::capture(m, &call.receiver, &call.args, projection(body).as_deref())?;
        Some((Self { rid: call.rid, entry: entry.clone(), block: None, graph }, inputs))
    }

    fn prove(&self, m: &mut Machine, blocks: Option<&mut Cache>) -> Option<Proof> {
        let (roots, inputs) = self.graph.bind(m)?;
        let receiver = roots[0].clone();
        m.projection_capture.as_ref()?.borrow_mut().bind_inputs(&inputs);
        let initial = m.state.clone();
        let call = Call { receiver: receiver.clone(), rid: self.rid, entry: Some(self.entry.clone()),
            args: vec![], closure: Value::Nil, block: Value::Nil, keywords: vec![], destination: 0 };
        let mut probe = Probe::new(&initial, false);
        // A helper can reach the same block through other methods. Keep
        // those proofs shared even inside a fresh method proof.
        probe.blocks = blocks;
        let (summary, field_only) = if let Some((pc, dst)) = self.block {
            let mut registers = vec![Value::Nil; m.records.get(&self.rid)?.nregs];
            registers[0] = receiver;
            registers.get_mut(dst..dst + roots.len() - 1)?.clone_from_slice(&roots[1..]);
            m.enter_residual(call, pc, registers).ok()?;
            (probe.block_result(m, &inputs, dst)?, false)
        } else {
            probe.field_only = true;
            let result = probe.run(m, &Call { args: roots[1..].to_vec(), ..call })?;
            (Summary::finish(m, &initial, &inputs, probe.control, probe.reads, Outcome::Return(result))?, probe.field_only)
        };
        summary.graph.static_call_safe().then_some(Proof { summary, field_only })
    }
}

impl Cache {
    pub(super) fn report(&self) -> serde_json::Value {
        serde_json::json!({"attempts": self.entries.len(), "hits": self.hits, "uses": self.uses,
            "graph_hits": self.graph_hits, "with_stores": self.stores, "probe_visits": self.visits})
    }

    pub(super) fn block(&mut self, m: &mut Machine) -> Option<()> {
        let (key, dst, inputs) = Key::block(m)?;
        let result = self.apply(m, key, &inputs, None)?;
        let frame = m.stack.last_mut().unwrap();
        frame.registers[dst] = result;
        frame.pc += 2;
        Some(())
    }

    pub(super) fn method(&mut self, m: &mut Machine, call: &Call, blocks: Option<&mut Cache>) -> Option<Value> {
        let (key, inputs) = Key::method(m, call)?;
        self.apply(m, key, &inputs, blocks)
    }

    fn apply(&mut self, m: &mut Machine, key: Key, inputs: &[Value], blocks: Option<&mut Cache>) -> Option<Value> {
        use std::collections::hash_map::Entry;
        let full = self.entries.len() >= LIMIT;
        let (entry, hit) = match self.entries.entry(key) {
            Entry::Occupied(entry) => (entry, true),
            Entry::Vacant(entry) => {
                let budget = if blocks.is_some() { 2 * BUDGET } else { BUDGET };
                if full || m.node_budget.saturating_sub(m.counts.instructions) < budget { return None; }
                let mut probe = m.summary_probe(budget);
                let (mut proof, source) = super::record_inputs(&mut probe, entry.key().rid, |probe| {
                    entry.key().prove(probe, blocks)
                });
                if let Some(proof) = &mut proof { proof.summary.source = source; }
                self.visits += probe.counts.instructions;
                m.counts.instructions += probe.counts.instructions;
                (entry.insert_entry(proof), false)
            }
        };
        let proof = entry.get().as_ref()?;
        let summary = &proof.summary;
        entry.key().graph.guard(m, inputs, &summary.reads, proof.field_only)?;
        if hit { crate::load_hints::inputs::inherit(summary.source.as_deref()); }
        self.graph_hits += usize::from(hit && entry.key().graph.linked);
        self.stores += usize::from(summary.graph.has_writes());
        let Outcome::Return(result) = summary.apply(m, inputs) else { unreachable!() };
        self.uses += 1;
        self.hits += usize::from(hit);
        Some(result)
    }
}
