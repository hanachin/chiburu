//! A straight-line residual program. The producer decides which operations
//! are legal and where the next effect boundary is. Slots are local to one
//! program, never IDs in the heap or expression arena of the proving machine.
use crate::{builtins::Failure, machine::Machine, value::Value};

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) enum Operand {
    Current(Value),
    Slot(usize),
}

impl Operand {
    pub(crate) fn current(&self) -> Option<&Value> {
        match self { Self::Current(v) => Some(v), Self::Slot(_) => None }
    }

    pub(crate) fn resolve(&self, values: &[Value]) -> Value {
        match self { Self::Current(v) => v.clone(), Self::Slot(i) => values[*i].clone() }
    }
}

/// The definitions may be cached expressions and identities, or the
/// allocations of a single block invocation. Define every identity before
/// committing writes, so a field can point back to its own receiver.
#[derive(Debug)]
pub(crate) struct Program<N> {
    pub(crate) nodes: Vec<N>,
    pub(crate) writes: Vec<(Operand, String, Operand)>,
}

impl<N> Default for Program<N> {
    fn default() -> Self { Self { nodes: Vec::new(), writes: Vec::new() } }
}

impl<N> Program<N> {
    pub(crate) fn define(&mut self, node: N) -> Operand {
        let result = Operand::Slot(self.nodes.len());
        self.nodes.push(node);
        result
    }

    pub(crate) fn store(&mut self, target: Operand, name: String, value: Operand) {
        self.writes.push((target, name, value));
    }

    pub(crate) fn latest(&self, target: &Operand, name: &str) -> Option<&Operand> {
        self.writes.iter().rev().find(|(r, f, _)| r == target && f == name).map(|(_, _, v)| v)
    }

    // Keep insertion order for instance_variables. Saved objects are
    // shadowed in the request, local ones are updated in the persistent heap.
    pub(crate) fn publish(&self, m: &mut Machine, values: &[Value]) -> Result<(), Failure> {
        for group in self.writes.chunk_by(|a, b| a.0 == b.0) {
            let target = group[0].0.resolve(values);
            let fields = group.iter().map(|(_, k, v)| (k, v.resolve(values)));
            if matches!(target, Value::Saved(_)) {
                let row = m.state.world_ivars.entry(target.clone()).or_default();
                for (key, value) in fields {
                    row.insert(key.clone(), value);
                    if let Some(capture) = &m.projection_capture {
                        capture.borrow_mut().observe(&target, key, &Value::Nil, true);
                    }
                }
            } else {
                m.state = m.state.update_ivars(&target, fields)?;
            }
        }
        Ok(())
    }
}
