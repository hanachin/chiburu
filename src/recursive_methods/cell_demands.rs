//! Requirements on the value behind a compiler-owned instance variable cell.
//! A shared pointer can be forwarded through a body without ever inspecting
//! the value. Record reads during analysis, including folded predicates, and
//! pull the callee's requirements back onto the caller's actual pointers.
use super::{Function, Machine, Value};
use crate::{ids::ExprId, read_predicates::IntegerTest, request_environment::Domain};
use std::{cell::RefCell, collections::BTreeMap, rc::Rc};

#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct Access {
    read: bool,
    tests: Vec<(IntegerTest, bool)>,
    stores: Option<Domain>,
}

impl Access {
    fn merge(&mut self, other: Self) {
        self.read |= other.read;
        for test in other.tests {
            if !self.tests.contains(&test) { self.tests.push(test); }
        }
        if let Some(value) = other.stores {
            self.stores = Some(self.stores.map_or(value, |prior| prior.union(value)));
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Demands(Option<Rc<RefCell<BTreeMap<ExprId, Access>>>>);

impl Demands {
    pub(super) fn rebind(&mut self, slot: impl Fn(ExprId) -> Option<ExprId>) -> Option<()> {
        if let Some(previous) = &self.0 {
            let slots = previous.borrow().iter().map(|(&id, access)| Some((slot(id)?, access.clone())))
                .collect::<Option<BTreeMap<_, _>>>()?;
            self.0 = Some(Rc::new(RefCell::new(slots)));
        }
        Some(())
    }

    pub(super) fn snapshot(&self) -> Self {
        Self(self.0.as_ref().map(|slots| Rc::new(RefCell::new(slots.borrow().clone()))))
    }

    // All paths in a solve share this accumulator. Adding observations can
    // only restrict reuse. No call may consult it before the body is closed.
    pub(super) fn new(cells: impl Iterator<Item = ExprId>) -> Self {
        let slots: BTreeMap<_, _> = cells.map(|id| (id, Access::default())).collect();
        Self((!slots.is_empty()).then(|| Rc::new(RefCell::new(slots))))
    }

    fn note(&self, pointer: &Value, access: Access) {
        let Some(slots) = &self.0 else { return };
        let Value::Dynamic { id, .. } = pointer else { return };
        if let Some(slot) = slots.borrow_mut().get_mut(id) {
            slot.merge(access);
        }
    }

    pub(crate) fn read(&self, pointer: &Value) {
        self.note(pointer, Access { read: true, ..Access::default() });
    }

    pub(crate) fn predicate(&self, pointer: &Value, test: &IntegerTest, result: bool) {
        if self.0.is_some() {
            self.note(pointer, Access { tests: vec![(test.clone(), result)], ..Access::default() });
        }
    }

    pub(crate) fn write(&self, pointer: &Value, value: Domain) {
        self.note(pointer, Access { stores: Some(value), ..Access::default() });
    }

    fn get(&self, id: ExprId) -> Option<Access> {
        self.0.as_ref()?.borrow().get(&id).cloned()
    }

    pub(super) fn collect_tests(&self, id: ExprId, out: &mut Vec<IntegerTest>) {
        let Some(slots) = &self.0 else { return };
        let slots = slots.borrow();
        let Some(access) = slots.get(&id) else { return };
        for (test, _) in &access.tests {
            if !out.contains(test) { out.push(test.clone()); }
        }
    }

    pub(crate) fn permits(&self, id: ExprId, actual: Domain) -> bool {
        let Some(slots) = &self.0 else { return false };
        slots.borrow().get(&id).is_some_and(|access| !access.read
            && access.stores.is_none_or(|writes| actual.union(writes) == actual)
            && access.tests.iter().all(|(test, result)| {
                actual.finite_integer_predicate(|n| test.matches(n)) == Some(*result)
            }))
    }

    // Do this before constant-call elimination: a folded callee can still
    // depend on a field. An unfinished recursive edge requires exact inputs.
    pub(super) fn forward(m: &Machine, callee: &Function, args: &[Value]) {
        let Some(frame) = &m.native_frame else { return };
        let Some(slots) = &frame.cell_demands.0 else { return };
        for (i, actual) in args.iter().enumerate() {
            let Value::Dynamic { id, .. } = actual else { continue };
            if !slots.borrow().contains_key(id) { continue; }
            let access = callee.body.as_ref().and_then(|_| callee.parameters.get(i))
                .and_then(|&slot| callee.cell_demands.get(slot))
                .unwrap_or_else(|| Access { read: true, ..Access::default() });
            frame.cell_demands.note(actual, access);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{expr::{PureOp, Types}, world::World};

    #[test]
    fn folded_tests_and_stores_are_obligations_on_every_path() {
        let world = World::new(serde_json::json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let m = Machine::new(world).unwrap();
        let int = |n| Domain::for_field(&m, &Value::int(n), &Value::Bool(true)).unwrap();
        let id = ExprId(1);
        let pointer = Value::Dynamic { id, types: Types::HASH };
        let facts = Demands::new([id].into_iter());
        assert!(facts.permits(id, int(1)));
        assert!(!facts.permits(ExprId(2), int(1)));
        facts.predicate(&pointer, &IntegerTest::Compare(PureOp::Greater, 0), true);
        assert!(facts.permits(id, int(3).union(int(4))));
        assert!(!facts.permits(id, int(0).union(int(4))));
        assert!(!facts.permits(id, Domain::cursor()));
        let exceptional = facts.clone();
        facts.write(&pointer, int(3));
        exceptional.write(&pointer, int(4));
        assert!(!facts.permits(id, int(3)));
        assert!(facts.permits(id, int(3).union(int(4))));
        exceptional.read(&pointer);
        assert!(!facts.permits(id, int(3).union(int(4))));
    }
}
