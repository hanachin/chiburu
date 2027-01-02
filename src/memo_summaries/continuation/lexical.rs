//! Project only the lexical slots touched by a block. The proof sees extra
//! registers, never a caller's frame ID. Their values are live at every cut:
//! a suspended outer activation can read them after return or on unwind.
use super::{Activation, Machine, Value};
use crate::{capture, flow::Instruction, opcode::Opcode::*};

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub(super) struct Slot {
    depth: usize,
    index: usize,
}

impl Slot {
    fn decode(ins: &Instruction) -> Option<Self> {
        let [_, index, depth] = *ins.args else { return None };
        Some(Self { depth: depth.try_into().ok()?, index: index.try_into().ok()? })
    }

    pub(super) fn collect(frame: &Activation, limit: usize) -> Vec<Self> {
        let mut slots = Vec::new();
        if matches!(frame.closure, Value::Block { .. }) {
            for ins in &frame.record.instructions[frame.pc..limit.min(frame.pc + 64)] {
                if !matches!(ins.op, GetUpvar | SetUpvar) { continue; }
                let Some(slot) = Self::decode(ins) else { continue };
                if !slots.contains(&slot) { slots.push(slot); }
            }
        }
        slots
    }

    pub(super) fn bind(self, m: &Machine, frame: &Activation, others: &[Target]) -> Option<Target> {
        let Value::Block { frame: parent, .. } = frame.closure else { return None };
        let (owner, cell) = capture::slot(&m.state, parent, self.depth, self.index).ok()??;
        let value = capture::read(&m.state, parent, self.depth, self.index).ok()?;
        if crate::request_environment::shared(&value).is_some() { return None; }
        let object = m.state.object(&owner).ok()?;
        // Distinct coordinates must be independent. In particular two
        // restored lexical environments can refer to the same saved Cell.
        if owner == frame.frame || object.kind != "Frame" || object.data.get(self.index)? != &value
            || others.iter().any(|t| t.owner == owner && t.index == self.index
                || cell.is_some() && t.cell == cell)
        { return None; }
        Some(Target { owner, cell, index: self.index, value })
    }

    pub(super) fn transfer(m: &mut Machine, slots: &[Self]) -> Option<()> {
        m.begin_instruction().ok()?;
        let frame = m.stack.last_mut()?;
        let ins = frame.record.instructions.get(frame.pc)?;
        let slot = Self::decode(ins)?;
        let outer = frame.record.nregs + slots.iter().position(|s| *s == slot)?;
        let local = usize::try_from(ins.args[0]).ok()?;
        if local >= frame.record.nregs { return None; }
        let (dst, src) = if ins.op == GetUpvar { (local, outer) } else { (outer, local) };
        frame.registers[dst] = frame.registers[src].clone();
        frame.pc += 1;
        Some(())
    }
}

pub(super) struct Target {
    owner: Value,
    index: usize,
    cell: Option<u64>,
    pub(super) value: Value,
}

impl Target {
    pub(super) fn publish(self, m: &mut Machine, value: Value) -> bool {
        if self.value == value { return false; }
        // Both destinations were validated when binding this invocation.
        capture::write(&mut m.state, &self.owner, self.index, self.cell, value)
            .expect("bound lexical slot");
        m.counts.heap_writes += 1;
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::World;

    #[test]
    fn publishing_updates_the_shared_cell_and_only_the_bound_frame() {
        let world = World::new(serde_json::json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let mut m = Machine::new(world).unwrap();
        let initial = vec![Value::Nil, Value::int(3)];
        let (a, state) = m.state.allocate("Frame", "Frame", Default::default(), initial.clone());
        let (b, state) = state.allocate("Frame", "Frame", Default::default(), initial);
        m.state = state;
        for owner in [&a, &b] {
            m.state.capture_slots.insert((owner.local().unwrap(), 1), 7);
        }
        m.state.capture_cells.insert(7, Value::int(3));
        let target = || Target { owner: a.clone(), index: 1, cell: Some(7), value: Value::int(3) };
        assert!(!target().publish(&mut m, Value::int(3)));
        assert!(target().publish(&mut m, Value::int(9)));
        assert_eq!(m.counts.heap_writes, 1);
        assert_eq!(m.state.object(&a).unwrap().data[1], Value::int(9));
        assert_eq!(m.state.object(&b).unwrap().data[1], Value::int(3));
        assert_eq!(capture::read(&m.state, b.local().unwrap(), 0, 1).unwrap(), Value::int(9));
    }
}
