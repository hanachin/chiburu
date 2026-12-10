//! Owned instruction values and the local references they retain.
use crate::{immutable_references::Pool, value::Value};
use serde::{Deserialize, Serialize};
use std::{cell::OnceCell, hash::{DefaultHasher, Hash, Hasher}, rc::Rc};

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(transparent)]
pub struct Instruction(Rc<Payload>);

#[derive(Debug, Deserialize, Serialize)]
#[serde(transparent)]
struct Payload {
    value: Value,
    #[serde(skip)]
    roots: OnceCell<Vec<u64>>,
    #[serde(skip)]
    key_hash: OnceCell<u64>,
}

impl From<Value> for Instruction {
    fn from(value: Value) -> Self {
        Self(Rc::new(Payload { value, roots: OnceCell::new(), key_hash: OnceCell::new() }))
    }
}

impl Instruction {
    pub(crate) fn value(&self) -> &Value {
        &self.0.value
    }

    pub(crate) fn references(&self, pool: &mut Pool, output: &mut Vec<u64>) {
        output.extend(self.0.roots.get_or_init(|| {
            let mut roots = Vec::new();
            pool.extend(self.value(), &mut roots);
            roots
        }));
    }

    fn key_hash(&self) -> u64 {
        *self.0.key_hash.get_or_init(|| {
            let mut hash = DefaultHasher::new();
            self.value().hash(&mut hash);
            hash.finish()
        })
    }
}

impl PartialEq for Instruction {
    fn eq(&self, other: &Self) -> bool {
        Rc::ptr_eq(&self.0, &other.0)
            || (self.key_hash() == other.key_hash() && self.value() == other.value())
    }
}

impl Eq for Instruction {}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::State;

    #[test]
    fn instruction_ownership_preserves_exact_keys_roots_and_sequence_order() {
        let entry = State { next_id: 4, ..State::default() };
        let (local, mut state) = entry.allocate("Array", "Array", Default::default(), vec![]);
        let mut inputs = Rc::new(vec![local.clone(), Value::Bool(true)]);
        let original = Value::Record("effect".into(), inputs.clone());
        let instruction = Instruction::from(original.clone());
        state.code.push_back(instruction.clone());
        state.code.push_back(instruction.clone());
        Rc::make_mut(&mut inputs).reverse();
        assert_ne!(instruction, Value::Record("effect".into(), inputs).into());
        assert_eq!(instruction, original.clone().into());
        let mut pool = Pool::default();
        let mut roots = Vec::new();
        instruction.references(&mut pool, &mut roots);
        let first = pool.visits;
        instruction.clone().references(&mut pool, &mut roots);
        assert_eq!(first, pool.visits);
        assert_eq!(roots, [local.local().unwrap(); 2]);
        assert!(state.project(&[], &State::default(), false).object(&local).is_ok());
        assert_eq!(serde_json::to_value(&state.code).unwrap(), serde_json::json!([original.clone(), original]));
        println!("sealed-observation {}", serde_json::json!({"code_roots": [roots[0]]}));
    }
}
