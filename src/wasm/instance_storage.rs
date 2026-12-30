//! Resolve symbolic instance variables once the residual program is available.
//! All allocating sites for a class agree on the location of a named field,
//! including sites in different loops and recursive specializations. This
//! agreement concerns addresses only: no type facts flow through this table.
use crate::expr::{Expr, Expressions, FieldKey};
use std::{collections::{BTreeMap, BTreeSet}, rc::Rc};

#[derive(Default)]
pub(super) struct Instances {
    slots: BTreeMap<Rc<str>, BTreeMap<Rc<str>, usize>>,
    pub(super) omitted: usize,
    pub(super) reserved: usize,
}

impl Instances {
    pub(super) fn analyze(arena: &Expressions) -> Self {
        // Include reads in exceptional paths, blocks and recursive callees.
        // Unreachable expressions may retain a slot but can never remove one.
        let mut reads = BTreeMap::<Rc<str>, BTreeSet<Rc<str>>>::new();
        for expr in &arena.nodes {
            if let Expr::LoadField { field: FieldKey::Ivar { class, name }, .. } = expr {
                reads.entry(class.clone()).or_default().insert(name.clone());
            }
        }
        let slots = reads.into_iter().map(|(class, names)| {
            let fields = names.into_iter().enumerate().map(|(i, name)| (name, i)).collect();
            (class, fields)
        }).collect();
        Self { slots, ..Self::default() }
    }

    pub(super) fn slot(&self, field: &FieldKey) -> Option<usize> {
        match field {
            FieldKey::Projection { .. } => None,
            FieldKey::Ivar { class, name } => self.slots.get(class)?.get(name).copied(),
        }
    }

    // A projection is constrained by the tuple it aliases. Resolve
    // its name against the actual view, including cyclic graphs with
    // several members of the same class.
    pub(super) fn access(&self, arena: &Expressions, row: &crate::value::Value, field: &FieldKey) -> Option<usize> {
        if matches!(field, FieldKey::Projection { .. }) {
            let shape = crate::arrays::objects::live::shape(arena, row)?;
            return arena.object_rows.get(&shape.rows)?.projection(shape.member, field);
        }
        self.slot(field)
    }

    pub(super) fn reserve(&mut self, fields: &[FieldKey]) -> usize {
        let mut size = 0;
        for field in fields {
            if let Some(index) = self.slot(field) {
                size = size.max(index + 1);
            } else {
                self.omitted += 1;
            }
        }
        self.reserved += size;
        size
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{expr::Types, value::Value};

    #[test]
    fn separate_constructors_agree_on_named_fields_regardless_of_order() {
        let mut arena = Expressions::default();
        let a = FieldKey::ivar("Node", "@a");
        let b = FieldKey::ivar("Node", "@b");
        let c = FieldKey::ivar("Node", "@c");
        for field in [c.clone(), a.clone(), FieldKey::ivar("Other", "@b")] {
            arena.fresh(Expr::LoadField { row: Value::Nil, field, modes: None }, Types::BYTES);
        }
        let mut plan = Instances::analyze(&arena);
        assert_eq!(plan.reserve(&[b.clone(), c.clone(), a.clone()]), 2);
        assert_eq!(plan.reserve(&[a.clone(), b.clone(), c.clone()]), 2);
        assert_eq!(plan.slot(&a), Some(0));
        assert_eq!(plan.slot(&c), Some(1));
        assert_eq!(plan.slot(&b), None);
        assert_eq!(plan.slot(&FieldKey::ivar("Other", "@b")), Some(0));
        assert_eq!(plan.omitted, 2);
    }
}
