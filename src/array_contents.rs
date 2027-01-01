//! An ordered Array read captures an address. Its contents can subsequently
//! change through a different name. Keep the address proof on the expression
//! and the current element contract on the path which performed the store.
//! Nothing in this table is emitted at runtime.
use crate::{
    arrays::objects::live, builtins::Failure, expr::{Expr, Expressions, Types},
    ids::ExprId, machine::Machine, state::State, value::Value,
};

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Contents(im_rc::HashMap<ExprId, Value>);

impl Contents {
    pub(crate) fn is_empty(&self) -> bool { self.0.is_empty() }

    pub(crate) fn read<'a>(&'a self, arena: &Expressions, value: &'a Value) -> &'a Value {
        if self.0.is_empty() { return value; }
        identity(arena, value).and_then(|key| self.0.get(&key)).unwrap_or(value)
    }

    pub(crate) fn check_read(&self, arena: &Expressions, value: &Value) -> Result<(), Failure> {
        let key = identity(arena, value).ok_or("unidentified Array read")?;
        for other in self.0.keys() {
            if key != *other && !crate::array_facts::disjoint(arena, &pointer(key), &pointer(*other)) {
                return Err("Array read may alias another header with changed contents".into());
            }
        }
        Ok(())
    }
}

pub(crate) fn pointer(id: ExprId) -> Value { Value::Dynamic { id, types: Types::ARRAY } }

/// Follow a *proven* identity, never a class layout. In particular, two
/// instances of the same class can own different lists in the same field.
pub(crate) fn identity(arena: &Expressions, value: &Value) -> Option<ExprId> {
    let Value::Dynamic { id, types: Types::ARRAY } = value else { return None };
    let event = match arena.nodes.get(id.0 as usize)? {
        Expr::CollectionSlot { event, .. } | Expr::Snapshot { event, .. } => ExprId(*event),
        _ => *id,
    };
    Some(arena.array_headers.get(&event).copied().unwrap_or(event))
}

pub(crate) fn publish(arena: &mut Expressions, value: &Value) {
    if let Some(header) = identity(arena, value) {
        arena.array_headers.insert(header, header);
    }
}

pub(crate) fn record(arena: &mut Expressions, snapshot: &Value, source: ExprId) {
    let Value::Dynamic { id, types: Types::ARRAY } = snapshot else { return };
    if let Some(header) = identity(arena, &pointer(source)) {
        arena.array_headers.insert(*id, header);
        arena.array_headers.insert(header, header);
    }
}

/// A private allocation can change domain for the rest of the caller's
/// lifetime. A header accessible through a field must regain a compatible
/// contract before handing it back to untracked code.
#[derive(Clone, Debug)]
pub(crate) struct Header {
    key: ExprId,
    owner: Option<u64>,
    pub(crate) event: u32,
}

impl Header {
    pub(crate) fn resolve(m: &Machine, receiver: &Value, array: &Value) -> Result<Self, Failure> {
        let arena = m.expressions.borrow();
        let key = identity(&arena, array).ok_or("destructive walk needs a represented Array")?;
        let owner = match receiver {
            Value::Local(id) if m.state.runtime_arrays.get(id) == Some(array)
                && !m.state.escaped_arrays.contains(id) && !arena.array_headers.contains_key(&key) => Some(*id),
            _ => None,
        };
        let event = match &arena.nodes[key.0 as usize] {
            Expr::CollectionSlot { event, .. } if *event == key.0 => *event,
            Expr::Snapshot { event, value: Value::Dynamic { id, .. }, .. }
                if matches!(arena.nodes[id.0 as usize], Expr::LoadField { .. }) => *event,
            _ => return Err("destructive walk needs a stable Array address".into()),
        };
        Ok(Self { key, owner, event })
    }

    pub(crate) fn install(&self, state: &mut State, value: Value) {
        if let Some(id) = self.owner {
            state.runtime_arrays.insert(id, value);
        } else {
            state.array_contents.0.insert(self.key, value);
        }
    }

    pub(crate) fn flatten(&self, m: &mut Machine, value: Value, leaves: Types,
        rows: Option<live::Shape>,
    ) -> Result<(), Failure> {
        if self.owner.is_some() {
            self.install(&mut m.state, value);
            return Ok(());
        }
        let base = pointer(self.key);
        let (types, shape) = {
            let arena = m.expressions.borrow();
            let types = arena.heap_regions(&base).and_then(|r| r.whole.values(Types::ARRAY));
            (types, live::root_shape(&arena, &base))
        };
        if !leaves.subset(types.unwrap_or(Types(0))) {
            self.install(&mut m.state, value);
            return Ok(());
        }
        if leaves.contains(Types::INSTANCE) {
            let actual = rows.ok_or("flattened object needs its element layout")?;
            crate::arrays::objects::tree::Schema::connect(m, shape, actual)?;
        }
        m.state.array_contents.0.remove(&self.key);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn allocate(arena: &mut Expressions) -> Value {
        let event = arena.nodes.len() as u32;
        arena.fresh(Expr::CollectionSlot { event, values: Some(Types::INT) }, Types::ARRAY)
    }

    fn capture(arena: &mut Expressions, value: &Value) -> Value {
        let event = arena.nodes.len() as u32;
        let snapshot = arena.fresh(Expr::Snapshot {
            event, value: value.clone(), frozen: false, ascii: false,
        }, Types::ARRAY);
        let Value::Dynamic { id, .. } = value else { unreachable!() };
        record(arena, &snapshot, *id);
        snapshot
    }

    #[test]
    fn writing_through_an_alias_forgets_only_the_affected_index_observations() {
        let mut arena = Expressions::default();
        let original = allocate(&mut arena);
        let captured = capture(&mut arena, &original);
        let other = allocate(&mut arena);
        let mut facts = crate::array_facts::Facts::default();
        facts.indexed_reads.insert((original.clone(), 0), Value::int(7));
        facts.indexed_reads.insert((original.clone(), -1), Value::int(9));
        facts.indexed_reads.insert((other.clone(), 0), Value::int(11));
        facts.write(&arena, &captured);
        assert_eq!(facts.indexed_reads.len(), 1);
        assert_eq!(facts.indexed_reads.get(&(other, 0)), Some(&Value::int(11)));
    }

    #[test]
    fn a_view_has_its_own_domain_but_keeps_the_header_on_one_path() {
        let mut arena = Expressions::default();
        let base = allocate(&mut arena);
        let alias = capture(&mut arena, &base);
        let alias_again = capture(&mut arena, &alias);
        let replacement = allocate(&mut arena);
        let key = identity(&arena, &base).unwrap();
        let view = arena.fresh(Expr::CollectionSlot {
            event: key.0, values: Some(Types::BYTES),
        }, Types::ARRAY);
        let original = Contents::default();
        let mut branch = original.clone();
        branch.0.insert(key, view.clone());
        assert_eq!(branch.read(&arena, &alias_again), &view);
        assert_eq!(original.read(&arena, &alias), &alias);
        assert_eq!(branch.read(&arena, &replacement), &replacement);
        assert!(!crate::array_facts::disjoint(&arena, &alias, &view));
        assert!(crate::array_facts::disjoint(&arena, &replacement, &view));
        assert_eq!(crate::array_facts::allocation(&arena, &view), None);
        let unknown = arena.fresh(Expr::HeapParameter { values: Types::INT }, Types::ARRAY);
        assert!(branch.check_read(&arena, &unknown).is_err());
        assert!(branch.check_read(&arena, &alias).is_ok());
        assert!(branch.check_read(&arena, &replacement).is_ok());
    }
}
