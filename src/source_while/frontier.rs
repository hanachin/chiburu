//! A loop parameter has no consumers on a path that overwrites it first.
//! Analyze those paths before releasing the first reads of the old value.
//! The queue and all effect nodes stay in the same proof and expression scope.
use super::*;
use crate::{arrays::objects::field_versions::{self, Versions}, plan::Plan};
use num_bigint::BigUint;
use std::collections::BTreeMap;

type Job = (NodeId, Machine);

pub(crate) struct Frontier<'a> {
    points: BTreeMap<usize, BigUint>,
    stores: BTreeMap<usize, usize>,
    pending: Vec<Job>,
    home: Value,
    caller: &'a Machine,
    inputs: Vec<(usize, usize)>,
    domains: &'a mut [Operand],
    fields: &'a mut Versions,
    parameter: ExprId,
    before: &'a [Action],
}

impl<'a> Frontier<'a> {
    pub(super) fn new(
        caller: &'a Machine, m: &Machine, values: &[Value], domains: &'a mut [Operand],
        fields: &'a mut Versions, parameter: ExprId, before: &'a [Action],
    ) -> Option<Self> {
        let end = m.source_loop.as_ref()?;
        let frame = m.stack.last()?;
        let first = end.header;
        let last = *end.latches.last()?;
        if !fields.is_empty() || end.slots.is_empty() { return None; }
        let live = m.register_liveness(frame)?;
        let home = frame.frame.local().ok()?;
        let mut candidates = BigUint::default();
        let retained = crate::frame_liveness::captured_before(&m.records, &frame.record, first)?;
        for (i, &r) in end.slots.iter().enumerate() {
            // Mutable values may be observed through an alias before
            // the first direct use. Keep those on the ordinary path.
            if domains[i].types.subset(Types::NIL.union(Types::INT).union(Types::BOOL))
                && !live.assigned_by_child.bit(r as u64)
                && !retained.bit(r as u64)
                && !m.state.capture_slots.contains_key(&(home, r))
                && frame.registers[r] == values[i]
            { candidates.set_bit(r as u64, true); }
        }
        if candidates.bits() == 0 { return None; }
        // Backwards: can a latch get a fresh definition without first
        // consuming the incoming one? A read in a nested closure is a use
        // at construction. Do not guess across handlers or interior cycles.
        let mut effects = Vec::new();
        for pc in first..=last {
            if !frame.flow.protection[pc].is_empty()
                || frame.flow.targets[pc].is_some_and(|to| to <= pc && to != first)
            { return None; }
            let op = &frame.record.instructions[pc];
            let (mut uses, defs) = crate::frame_liveness::operands(op, frame.record.nregs);
            if matches!(op.op, Opcode::Block | Opcode::Lambda) { uses |= &live.captured; }
            effects.push((uses, defs));
        }
        let mut produces = vec![None; effects.len()];
        for pc in (first..=last).rev() {
            let mut entry = None;
            for &to in &frame.flow.normal[pc] {
                if to == first { entry = Some(BigUint::default()); }
                else if to <= last {
                    if let Some(mask) = &produces[to - first] {
                        *entry.get_or_insert_with(BigUint::default) |= mask;
                    }
                }
            }
            if let Some(mut mask) = entry {
                let (reads, writes) = &effects[pc - first];
                mask |= writes;
                mask ^= &mask & reads;
                produces[pc - first] = Some(mask);
            }
        }
        candidates &= produces[0].as_ref()?;
        if candidates.bits() == 0 { return None; }
        // An unrelated read can block every producer when several
        // slots are tracked together. Prefer the slots which actually
        // forced replay. We still verify the whole set at every latch.
        m.recursive_methods.borrow().loop_demands.prioritize(frame.record.id, first, &mut candidates);
        let inputs = end.slots.iter().copied().enumerate()
            .filter(|(_, r)| candidates.bit(*r as u64)).collect::<Vec<_>>();
        // Forward: follow just the header definitions until the first
        // consumer. A normal exit can export the old value as well.
        let mut points = BTreeMap::new();
        let mut stores = BTreeMap::new();
        let mut stop_at_store = false;
        'scan: loop {
            let mut producer = false;
            let mut reaching = BTreeMap::from([(first, candidates.clone())]);
            while let Some((pc, mut mask)) = reaching.pop_first() {
                let exit = pc > last;
                let latch = end.latches.binary_search(&pc).is_ok();
                if exit || latch || (&mask & &effects[pc - first].0).bits() != 0 {
                    if mask.bits() != 0 { points.insert(pc, mask); }
                    else if latch { producer = true; }
                    continue;
                }
                let killed = &mask & &effects[pc - first].1;
                if stop_at_store && killed.bits() != 0 {
                    // All paths still carry the original definition. A
                    // simple assignment already has its input available.
                    let op = &frame.record.instructions[pc];
                    if matches!(op.op, Opcode::Move | Opcode::LoadTrue | Opcode::LoadFalse | Opcode::LoadNil) {
                        let &(i, _) = inputs.iter().find(|(_, r)| killed.bit(*r as u64))?;
                        stores.insert(pc, i);
                        producer = true;
                    }
                    points.insert(pc, mask);
                    continue;
                }
                mask ^= killed;
                for &to in &frame.flow.normal[pc] {
                    if to <= pc { return None; }
                    if reaching.entry(to).or_insert_with(|| mask.clone()) != &mask {
                        // The old and new definitions would merge before
                        // the first read. Move the boundary to the first
                        // access on each path, before executing any store.
                        if stop_at_store { return None; }
                        stop_at_store = true;
                        points.clear();
                        continue 'scan;
                    }
                }
            }
            if !producer || points.is_empty() { return None; }
            break;
        }
        Some(Self { caller, points, stores, pending: Vec::new(), home: frame.frame.clone(), inputs,
            domains, fields, parameter, before })
    }

    pub(crate) fn stops(&self) -> Rc<[usize]> { self.points.keys().copied().collect() }

    pub(crate) fn waits(&self, m: &Machine) -> bool {
        m.stack.last().is_some_and(|f| f.frame == self.home && self.points.contains_key(&f.pc))
    }

    pub(crate) fn suspend(&mut self, slot: NodeId, m: Machine) { self.pending.push((slot, m)); }

    pub(crate) fn release(&mut self, plan: &Plan, work: &mut Vec<Job>) -> Result<(), Failure> {
        if let Some(next) = self.incoming(plan) {
            let fields = if self.before.is_empty() { Versions::default() }
                else { self.reaching_fields(plan).unwrap_or_default() };
            let mut replacements = Vec::new();
            for &(i, r) in &self.inputs {
                if next[i] == self.domains[i] { continue; }
                let value = formal(&mut plan.expressions.borrow_mut(), self.parameter.0, i, next[i], false);
                replacements.push((r, value));
                self.domains[i] = next[i];
            }
            if let Some(trace) = &self.caller.trace_log {
                let rid = self.caller.stack.last().unwrap().record.id;
                trace.source_loop(rid, || serde_json::json!({
                    "irep": rid, "phase": "resume", "waiting": self.pending.len(),
                    "stores": self.stores.len(),
                    "registers": replacements.iter().map(|(r,_)|r).collect::<Vec<_>>(),
                    "instruction_visits": plan.instruction_visits,
                }));
            }
            for (_, job) in &mut self.pending {
                let frame = job.stack.last_mut().unwrap();
                let mask = &self.points[&frame.pc];
                for (r, value) in &replacements {
                    if mask.bit(*r as u64) { frame.registers[*r] = value.clone(); }
                }
                job.flush()?;
                job.array_facts.fields.install(&fields);
            }
            *self.fields = fields;
        }
        for (_, job) in &mut self.pending {
            job.source_loop.as_mut().unwrap().wait = Rc::from([]);
        }
        work.append(&mut self.pending);
        Ok(())
    }

    fn incoming(&self, plan: &Plan) -> Option<Vec<Operand>> {
        if self.pending.is_empty() { return None; }
        // The reachability proof, not equality of the symbolic value,
        // identifies the input. A join may have folded a nil-only
        // parameter to literal nil or pruned a dead register.
        let mut next = self.domains.to_vec();
        // Widen provisionally from a scalar store. Its instruction still
        // executes after release, and the actual latches must independently
        // fit the new domain. Do not predict aliases or heap layouts here.
        for (_, job) in &self.pending {
            let frame = job.stack.last()?;
            let Some(&index) = self.stores.get(&frame.pc) else { continue };
            let op = &frame.record.instructions[frame.pc];
            let value = match op.op {
                Opcode::Move => job.resolve(frame.registers.get(*op.args.get(1)? as usize)?),
                Opcode::LoadTrue => Value::Bool(true),
                Opcode::LoadFalse => Value::Bool(false),
                Opcode::LoadNil => Value::Nil,
                _ => return None,
            };
            let incoming = Operand::from_value(job, &value)?;
            if !incoming.types.subset(Types::NIL.union(Types::BOOL).union(Types::INT)) { return None; }
            next[index].add(incoming);
        }
        for node in &plan.nodes {
            let Node::Exit(exit) = node else { continue };
            let Completion::Return(Value::Record(tag, values)) = &exit.completion else { continue };
            if tag.as_ref() != "while backedge" { continue; }
            for &(i, _) in &self.inputs {
                let incoming = Operand::from_value(self.caller, &values[i])?;
                if next[i].shape.zip(incoming.shape).is_some_and(|(a,b)| a != b) { return None; }
                next[i].add(incoming);
            }
        }
        for (new, old) in next.iter_mut().zip(self.domains.iter()) { new.widen(*old); }
        (next != self.domains).then_some(next)
    }

    // The provisional facts are checked again against *all* latches after
    // resumption. No write to a mixed column may intervene on a waiting path.
    fn reaching_fields(&self, plan: &Plan) -> Option<Versions> {
        let graph = crate::residual_cfg::Graph::new(plan).ok()?;
        let mut dirty = vec![false; plan.nodes.len()];
        let mut nodes = Vec::with_capacity(plan.nodes.len());
        for (i, node) in plan.nodes.iter().enumerate() {
            let current = match node {
                Node::Response | Node::RegionExit(usize::MAX) => EachNode::Invalid,
                Node::Exit(e) if matches!(&e.completion, Completion::Return(Value::Record(tag, _))
                    if tag.as_ref() == "while backedge") => EachNode::Advance { append: None, cursor: None },
                Node::Exit(_) => EachNode::Invalid,
                Node::Branch { test, yes, no } => EachNode::Branch { test: test.clone(), yes: *yes, no: *no },
                Node::Host { call, success, error, range } => EachNode::Host {
                    call: call.clone(), success: *success, error: *error, range: *range },
                Node::Jump(next) => EachNode::Jump(*next),
                Node::IteratorHash { action, next } => {
                    dirty[i] |= matches!(action.as_ref(), Action::NativeCall { .. } | Action::ConcatArray { .. } | Action::StoreField { .. })
                        || matches!(action.as_ref(), Action::PushArray { allocations, .. } if !allocations.is_empty());
                    EachNode::Hash { action: action.clone(), next: *next }
                }
                Node::ArrayEach { iteration, next, failures } =>
                    EachNode::Loop { iteration: iteration.clone(), next: *next, failures: failures.clone() },
                _ => return None,
            };
            for to in graph.edges[i].ordered() {
                if to <= i { return None; }
                dirty[to] |= dirty[i];
            }
            nodes.push(current);
        }
        if self.pending.iter().any(|(id,_)| dirty[id.0 as usize]) { return None; }
        Some(field_versions::summarize(&plan.expressions.borrow(), self.before, &nodes, 0).0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{machine::Call, plan::Exit, world::World};
    use serde_json::json;

    fn fixture(branch: i32) -> Machine {
        let mut m = Machine::new(World::new(json!({
            "classes": {}, "methods": {}, "objects": [],
            "ireps": [{"id": 1, "nregs": 4, "nlocals": 3, "ilen": 5, "instructions": [
                {"pc": 0, "op": "JMPIF", "args": [1, branch]},
                {"pc": 1, "op": "LOADTRUE", "args": [2]},
                {"pc": 2, "op": "JMP", "args": [-3]},
                {"pc": 3, "op": "MOVE", "args": [3, 2]},
                {"pc": 4, "op": "JMP", "args": [-5]}
            ]}]
        })).unwrap()).unwrap();
        m.enter(Call {
            rid: 1, receiver: Value::Nil, args: vec![], closure: Value::Nil,
            block: Value::Nil, keywords: vec![], entry: None, destination: 1,
        }).unwrap();
        let mut stop = Stop::with_latch(m.stack[0].frame.clone(), 2);
        stop.latches = Rc::from([2, 4]);
        stop.slots.push(2);
        m.source_loop = Some(stop);
        m
    }

    #[test]
    fn a_folded_nil_keeps_its_reaching_definition_at_the_first_read() {
        let mut m = fixture(2);
        let mut domains = [Operand::from_value(&m, &Value::Nil).unwrap()];
        let input = formal(&mut m.expressions.borrow_mut(), 0, 0, domains[0], false);
        m.stack[0].registers[2] = input.clone();
        let mut fields = Versions::default();
        let inputs = [input];
        let mut split = Frontier::new(&m, &m, &inputs, &mut domains, &mut fields, ExprId(0), &[]).unwrap();
        assert_eq!(&*split.stops(), &[3]);
        let mut consumer = m.clone();
        consumer.stack[0].pc = 3;
        consumer.stack[0].registers[2] = Value::Nil;
        split.suspend(NodeId(1), consumer);
        let mut plan = Plan { expressions: m.expressions.clone(), ..Default::default() };
        plan.push(Node::Exit(Rc::new(Exit {
            completion: Completion::Return(Value::Record("while backedge".into(), Rc::new(vec![Value::Bool(true)]))),
            state: m.state.clone(), effects: vec![],
        })));
        plan.push(Node::Response);
        let mut work = Vec::new();
        split.release(&plan, &mut work).unwrap();
        assert_eq!(work.len(), 1);
        let (at, resumed) = &work[0];
        assert_eq!(*at, NodeId(1));
        assert_eq!(resumed.stack[0].pc, 3);
        assert_eq!(expr::types(&resumed.stack[0].registers[2]), Some(Types::NIL.union(Types::BOOL)));
    }

    #[test]
    fn a_join_of_a_store_and_the_header_does_not_rebind_the_stored_value() {
        let mut m = fixture(1);
        let mut domains = [Operand::from_value(&m, &Value::Nil).unwrap()];
        let mut fields = Versions::default();
        let inputs = [formal(&mut m.expressions.borrow_mut(), 0, 0, domains[0], false)];
        m.stack[0].registers[2] = inputs[0].clone();
        let mut split = Frontier::new(&m, &m, &inputs, &mut domains, &mut fields, ExprId(0), &[]).unwrap();
        // PC 2 sees the old value on the direct edge. The other
        // predecessor must pause *before* replacing it with true.
        assert_eq!(&*split.stops(), &[1, 2]);
        for pc in [1, 2] {
            let mut job = m.clone();
            job.stack[0].pc = pc;
            split.suspend(NodeId(pc as u32), job);
        }
        let plan = Plan { expressions: m.expressions.clone(), ..Default::default() };
        let mut work = Vec::new();
        split.release(&plan, &mut work).unwrap();
        assert_eq!(work.len(), 2);
        for (id, job) in work {
            let frame = &job.stack[0];
            assert_eq!(frame.pc, id.0 as usize);
            assert_eq!(expr::types(&frame.registers[2]), Some(Types::NIL.union(Types::BOOL)));
        }
    }
}
