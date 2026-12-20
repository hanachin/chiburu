//! Scalar replacement of a private accumulator. Its identity cannot be
//! replaced when a caller can distinguish the seed from a later result.
use super::{Machine, Value};
use crate::state::State;

pub(super) struct Carry {
    seed: Value,
    class: String,
    field: String,
    pub(super) initial: Value,
}

impl Carry {
    pub(super) fn private(m: &Machine, seed: &Value, end: usize, registers: &[Option<Value>]) -> Option<Self> {
        let id = seed.local().ok()?;
        let obj = m.state.object(seed).ok()?;
        if obj.kind != "Instance" || obj.ivars.len() != 1 || !obj.site.is_empty()
            || obj.default != Value::Nil || !obj.data.is_empty() || !obj.pairs.is_empty() || m.state.frozen.contains(&id)
        { return None; }
        let (field, initial) = obj.ivars.first()?;
        let (frame, parents) = m.stack.split_last()?;
        let live = m.register_liveness(frame)?;
        let after = live.at_join.get(end)?;
        // Transfers can copy the seed into a different register while
        // preparing arguments. Check the registers that will be published.
        if registers.iter().enumerate().any(|(i, v)| after.bit(i as u64) && v.as_ref() == Some(seed)) {
            return None;
        }
        // Keep every heap root except the seed and dead copies of its
        // reference. Projection follows captures, ivars, and nested aliases.
        let state = m.state.update(&frame.frame, |object| {
            for (slot, value) in object.data.iter_mut().enumerate() {
                if value == seed && !after.bit(slot as u64) { *value = Value::Nil; }
            }
        }).ok()?;
        let mut base = state.clone();
        base.heap.remove(&id)?;
        let mut roots = vec![];
        for activation in &m.stack {
            roots.extend([activation.receiver.clone(), activation.block.clone(), activation.closure.clone()]);
            roots.extend(activation.args.iter().cloned());
            for (key, value) in &activation.keywords {
                roots.extend([key.clone(), value.clone()]);
            }
        }
        for parent in parents {
            roots.extend(parent.registers.iter().cloned());
        }
        if state.project(&roots, &base, false).heap.contains_key(&id) { return None; }
        Some(Self {
            seed: seed.clone(), class: obj.class.clone(), field: field.clone(), initial: initial.clone(),
        })
    }

    pub(super) fn wrap(&self, m: &mut Machine, scalar: Value) -> Value {
        let fields = [(self.field.clone(), scalar)].into_iter().collect();
        let (value, state) = m.state.allocate(&self.class, "Instance", fields, vec![]);
        m.state = state;
        value
    }

    pub(super) fn extract(&self, m: &Machine, caller: &State, result: &Value) -> Option<Value> {
        let id = result.local().ok()?;
        let obj = m.state.object(result).ok()?;
        if id < caller.next_id || m.state.frozen.contains(&id)
            || obj.kind != "Instance" || obj.class != self.class || obj.ivars.len() != 1
            || obj.default != Value::Nil || !obj.data.is_empty() || !obj.pairs.is_empty() || !obj.site.is_empty()
        { return None; }
        obj.ivars.get(&self.field).cloned()
    }

    pub(super) fn publish(&self, m: &mut Machine, value: Value) -> Option<Value> {
        m.state = m.state.write(&self.seed, &self.field, value).ok()?;
        Some(self.seed.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::block_reuse::tests::machine;

    #[test]
    fn replacement_requires_a_private_seed_before_and_after_argument_moves() {
        // The instruction after the pipeline reads slot 1 and ignores slot 2.
        let mut m = machine(&[]);
        let fields = [("@n".to_owned(), Value::int(0))].into_iter().collect();
        let (seed, state) = m.state.allocate("Total", "Instance", fields, vec![]);
        m.state = state;
        m.stack.last_mut().unwrap().registers[2] = seed.clone();
        m.flush().unwrap();
        let mut registers = vec![None; 8];
        assert!(Carry::private(&m, &seed, 0, &registers).is_some());
        registers[1] = Some(seed.clone());
        assert!(Carry::private(&m, &seed, 0, &registers).is_none());
        registers[1] = None;
        let _alias = m.allocate_literal_array(vec![seed.clone()]);
        assert!(Carry::private(&m, &seed, 0, &registers).is_none());
    }
}
