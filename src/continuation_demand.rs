//! Find the next point where a distinction between incoming states can
//! cease to matter. Stores only schedule a meeting. The join still
//! compares actual post-states, including exceptions, aliases and effects.
pub(crate) mod observations;
use crate::{
    flow::{Flow, Record}, frame_liveness, ids::NodeId, machine::Machine, opcode::Opcode::*,
    reference_scan::Scan, state::State, value::Value,
};
use num_bigint::BigUint;
use std::collections::{HashMap, HashSet};

/// A second backwards problem separate from value liveness. At a given
/// instruction, which registers can supply the target of a later mutation?
/// A call can mutate through any of its operands, including a block.
#[derive(Clone, Debug)]
pub(crate) struct Stores {
    inputs: Vec<BigUint>,
    targets: Vec<BigUint>,
}

impl Stores {
    fn analyze(record: &Record, flow: &Flow) -> Self {
        let n = record.instructions.len();
        let mut inputs = vec![BigUint::default(); n];
        let mut targets = vec![BigUint::default(); n];
        let mut pending = Vec::new();
        let mut queued = vec![false; n];
        for (pc, row) in record.instructions.iter().enumerate() {
            let mask = match row.op {
                SetIvar => BigUint::from(1u8),
                SetUpvar => BigUint::from(1u8) << record.nregs,
                SetIndex | Send | SendZero | SendSelf | SendSelfZero | SendBlock
                | SendSelfBlock | Super | BlockCall | ArrayPush | ArrayConcat | HashAdd | HashConcat =>
                    Self::transfer(record, pc).0,
                _ => continue,
            };
            targets[pc] = mask.clone();
            inputs[pc] = mask;
            pending.push(pc);
            queued[pc] = true;
        }
        if !pending.is_empty() {
            let pred = flow.predecessors().expect("liveness requires a decoded control graph");
            while let Some(pc) = pending.pop() {
                queued[pc] = false;
                for &before in &pred[pc] {
                    let (uses, defs) = Self::transfer(record, before);
                    let mut demand = inputs[pc].clone();
                    let defined = &demand & &defs;
                    if defined.bits() != 0 {
                        // A handler can still see the old destination.
                        if !flow.exceptional[before].contains(&pc) { demand ^= defined; }
                        demand |= uses;
                    }
                    demand |= &inputs[before];
                    if demand != inputs[before] {
                        inputs[before] = demand;
                        if !queued[before] {
                            pending.push(before);
                            queued[before] = true;
                        }
                    }
                }
            }
        }
        Self { inputs, targets }
    }

    fn transfer(record: &Record, pc: usize) -> (BigUint, BigUint) {
        let row = &record.instructions[pc];
        let (mut uses, defs) = frame_liveness::operands(row, record.nregs);
        // Liveness retains self for dispatch. Explicit sends only pass
        // the actual receiver, arguments and (possibly captured) block.
        if matches!(row.op, Send | SendZero | SendBlock) && row.args.first().is_some_and(|&i| i > 0) {
            uses.set_bit(0, false);
        }
        // The lexical environment is a separate root, not the receiver
        // of every implicit send. Creating a block can capture this root.
        if matches!(row.op, GetUpvar | Block | Lambda | BlockPush | BlockCall) {
            uses.set_bit(record.nregs as u64, true);
        }
        if matches!(row.op, LoadSelf | GetIvar | GetConstant | GetClassVariable | GetGlobal) {
            uses.set_bit(0, true);
        }
        (uses, defs)
    }

    // Intersect forward alias flow with backward demand at each PC. Mark
    // only successors reachable via a write to an affected operand. The
    // next meeting may jump over a whole diamond, so carry the fact to
    // its exit. Reaching the origin starts a new iteration.
    fn after(&self, record: &Record, flow: &Flow, origin: usize, roots: BigUint) -> Vec<bool> {
        let n = self.inputs.len();
        let mut after = vec![false; n];
        let mut aliases = vec![BigUint::default(); n];
        aliases[origin] = roots & &self.inputs[origin];
        let mut pending = vec![origin];
        while let Some(pc) = pending.pop() {
            let wrote = after[pc] || (&self.targets[pc] & &aliases[pc]).bits() != 0;
            let (uses, defs) = Self::transfer(record, pc);
            let mut out = aliases[pc].clone();
            out ^= &aliases[pc] & &defs;
            if (&aliases[pc] & uses).bits() != 0 { out |= defs; }
            for &next in flow.unwind[pc].iter().chain(&flow.exceptional[pc]) {
                if next == origin { continue; }
                let mut changed = wrote && !after[next];
                after[next] |= wrote;
                if !after[next] {
                    let mut incoming = &out & &self.inputs[next];
                    if flow.exceptional[pc].contains(&next) {
                        incoming |= &aliases[pc] & &self.inputs[next];
                    }
                    incoming |= &aliases[next];
                    if incoming != aliases[next] {
                        aliases[next] = incoming;
                        changed = true;
                    }
                }
                if changed { pending.push(next); }
            }
        }
        after
    }
}

#[derive(Default)]
struct Changes {
    objects: HashSet<u64>,
    saved: HashSet<Value>,
    cells: bool,
    receiver_fields: HashSet<String>,
}

impl Changes {
    fn compare(&mut self, left: &State, right: &State, receiver: &Value) {
        let mut fields = |a: &indexmap::IndexMap<String, Value>, b: &indexmap::IndexMap<String, Value>| {
            for (name, value) in a {
                if b.get(name).is_some_and(|v| v != value) {
                    self.receiver_fields.insert(name.clone());
                }
            }
        };
        if !left.heap.ptr_eq(&right.heap) {
            for (&id, a) in &left.heap {
                let Some(b) = right.heap.get(&id) else { continue };
                if std::rc::Rc::ptr_eq(a, b) || a.kind == "Frame" || a == b { continue; }
                self.objects.insert(id);
                if *receiver == Value::Local(id) { fields(&a.ivars, &b.ivars); }
            }
        }
        // Saved objects and captured cells can also be reached through
        // lexical bindings and globals outside the current register graph.
        // Do not rule out a later write solely from a local reachability test.
        if left.world_ivars != right.world_ivars {
            for key in left.world_ivars.keys().chain(right.world_ivars.keys()) {
                if left.world_ivars.get(key) != right.world_ivars.get(key) {
                    self.saved.insert(key.clone());
                }
            }
            if let (Some(a), Some(b)) = (left.world_ivars.get(receiver), right.world_ivars.get(receiver)) {
                fields(a, b);
            }
        }
        self.cells |= left.capture_cells != right.capture_cells;
    }

    // Propagate changed identities back through the heap of *this* arm.
    // The same local id can have different outgoing edges on another arm.
    fn affected(&self, m: &Machine, scan: &mut Scan, mask: &mut BigUint) {
        let frame = m.stack.last().unwrap();
        let mut incoming = HashMap::<u64, Vec<u64>>::new();
        let mut pending = Vec::new();
        let mut roots = Vec::new();
        for (i, value) in frame.registers.iter().enumerate() {
            let from = pending.len();
            scan.value(value, &mut pending);
            for &id in &pending[from..] { roots.push((i, id)); }
        }
        // Local objects can be reachable exclusively through an
        // initialized object or a closed-over slot, even if the slot
        // itself is identical on every arm. Trace the current contents
        // of these roots along with the ordinary register roots.
        let mut owners = Vec::new();
        for (key, fields) in &m.state.world_ivars {
            let from = pending.len();
            for value in fields.values() { scan.value(value, &mut pending); }
            owners.extend(pending[from..].iter().map(|&child| (key, child)));
        }
        let mut captured = Vec::new();
        for value in m.state.capture_cells.values() { scan.value(value, &mut captured); }
        pending.extend_from_slice(&captured);
        let mut seen = HashSet::new();
        while let Some(id) = pending.pop() {
            if !seen.insert(id) { continue; }
            let Some(object) = m.state.heap.get(&id) else { continue };
            let from = pending.len();
            scan.object(object, &mut pending);
            for &child in &pending[from..] {
                incoming.entry(child).or_default().push(id);
            }
        }
        let mut affected = self.objects.clone();
        pending.extend(&affected);
        while let Some(child) = pending.pop() {
            for &parent in incoming.get(&child).into_iter().flatten() {
                if affected.insert(parent) { pending.push(parent); }
            }
        }
        let mut saved = self.saved.clone();
        for (owner, id) in owners {
            if affected.contains(&id) { saved.insert(owner.clone()); }
        }
        for (i, value) in frame.registers.iter().enumerate() {
            if saved.contains(value) { mask.set_bit(i as u64, true); }
        }
        if !saved.is_empty() { mask.set_bit(0, true); }
        if self.cells || captured.iter().any(|id| affected.contains(id)) {
            mask.set_bit(frame.record.nregs as u64, true);
            for (i, value) in frame.registers.iter().enumerate() {
                if matches!(value, Value::Block { .. }) { mask.set_bit(i as u64, true); }
            }
        }
        for (i, id) in roots {
            if affected.contains(&id) { mask.set_bit(i as u64, true); }
        }
    }
}

pub(crate) fn next(paths: &[(NodeId, Machine)]) -> Option<usize> {
    let first = &paths.first()?.1;
    let frame = first.stack.last()?;
    let live = first.register_liveness(frame)?;
    let mut different = BigUint::default();
    let mut changed = Changes::default();
    for (_, other) in &paths[1..] {
        for (i, (a, b)) in frame.registers.iter().zip(&other.stack.last()?.registers).enumerate() {
            if a != b { different.set_bit(i as u64, true); }
        }
        changed.compare(&first.state, &other.state, &frame.receiver);
    }
    different &= &live.at_join[frame.pc];
    let stores = (!changed.objects.is_empty() || !changed.saved.is_empty() || changed.cells).then(|| {
        live.stores.get_or_init(|| Stores::analyze(&frame.record, &frame.flow))
    }).and_then(|sites| {
        let inputs = &sites.inputs[frame.pc];
        if inputs.bits() == 0 { return None; }
        let mut scan = Scan::default();
        let mut affected = BigUint::default();
        for (_, m) in paths { changed.affected(m, &mut scan, &mut affected); }
        (&affected & inputs != BigUint::default()).then(||
            sites.after(&frame.record, &frame.flow, frame.pc, affected))
    });
    if different.bits() == 0 && stores.is_none() && changed.receiver_fields.is_empty() {
        return None;
    }
    crate::block_flow::last_use(&frame.flow, frame.pc, |pc| {
        (&different & &live.at_join[pc]) != different
            || live.overwritten[pc].and_then(|i| frame.record.symbols.get(i))
                .is_some_and(|key| changed.receiver_fields.contains(key))
            // A possible write alone cannot justify moving a meeting
            // onto a predicate. Let each arm refine its own condition
            // first and reconsider at the next common successor.
            || stores.as_ref().is_some_and(|after| after[pc])
                && !crate::flow::conditional(&frame.record.instructions[pc].op)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn receivers_flow_back_through_moves_and_around_loops() {
        let record: Record = serde_json::from_value(json!({
            "id": 1, "nregs": 5, "ilen": 6,
            "instructions": [
                {"pc": 0, "op":"MOVE", "args":[3, 1]},
                {"pc": 1, "op":"JMPIF", "args":[4, 2]},
                {"pc": 2, "op":"MOVE", "args":[3, 2]},
                {"pc": 3, "op":"JMP", "args":[-3]},
                {"pc": 4, "op":"SEND0", "args":[3, 0]},
                {"pc": 5, "op":"RETNIL"}
            ]
        })).unwrap();
        let stores = Stores::analyze(&record, &Flow::decode(&record));
        // The branch predicate is not a possible receiver. The old r3
        // is killed by the move but a later iteration can still supply r2.
        assert_eq!(stores.inputs[0], BigUint::from(0b00110u8));
        assert_eq!(stores.inputs[1], BigUint::from(0b01100u8));
        assert_eq!(stores.inputs[2], BigUint::from(0b00100u8));
        let flow = Flow::decode(&record);
        assert!(stores.after(&record, &flow, 0, BigUint::from(2u8))[5]);
        assert!(!stores.after(&record, &flow, 0, BigUint::from(16u8))[5]);
    }

    #[test]
    fn only_a_store_reached_by_the_changed_input_schedules_a_meeting() {
        let record: Record = serde_json::from_value(json!({
            "id": 1, "nregs": 6, "ilen": 7,
            "instructions": [
                {"pc": 0, "op":"SEND0", "args":[2, 0]},
                {"pc": 1, "op":"MOVE", "args":[3, 1]},
                {"pc": 2, "op":"JMPIF", "args":[4, 2]},
                {"pc": 3, "op":"SEND0", "args":[3, 0]},
                {"pc": 4, "op":"JMP", "args":[1]},
                {"pc": 5, "op":"LOADNIL", "args":[3]},
                {"pc": 6, "op":"RETNIL"}
            ]
        })).unwrap();
        let flow = Flow::decode(&record);
        let stores = Stores::analyze(&record, &flow);
        // r1 reaches the call inside one arm through a move. It cannot
        // reach the earlier call, even though both use the same selector.
        let after = stores.after(&record, &flow, 0, BigUint::from(2u8));
        assert_eq!(after, [false, false, false, false, true, false, true]);
        assert_eq!(crate::block_flow::last_use(&flow, 0, |pc| after[pc]), Some(6));
        assert!(!stores.after(&record, &flow, 0, BigUint::from(8u8))[6]);
    }
}
