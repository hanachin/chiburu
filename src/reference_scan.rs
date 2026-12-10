//! Read-only root summaries shared by the exits of one analysis.
use crate::{immutable_references::Pool, state::Instance, value::Value};
use std::{collections::HashMap, rc::Rc};

#[derive(Default)]
pub(crate) struct Scan {
    values: Pool,
    objects: HashMap<*const Instance, (Rc<Instance>, Box<[u64]>)>,
}

impl Scan {
    pub(crate) fn value(&mut self, value: &Value, roots: &mut Vec<u64>) {
        self.values.extend(value, roots);
    }

    pub(crate) fn instruction(&mut self, value: &crate::sealed_code::Instruction, roots: &mut Vec<u64>) {
        value.references(&mut self.values, roots);
    }

    pub(crate) fn object(&mut self, object: &Rc<Instance>, roots: &mut Vec<u64>) {
        let key = Rc::as_ptr(object);
        if let Some((_, found)) = self.objects.get(&key) {
            roots.extend_from_slice(found);
            return;
        }
        // An owned Rc forces writes to fork a new object. Cache outgoing
        // edges, not transitive heap reachability, which is path-specific.
        let start = roots.len();
        for value in object.ivars.values().chain(&object.data).chain(object.site.values()) {
            self.value(value, roots);
        }
        for (key, value) in &object.pairs {
            self.value(key, roots);
            self.value(value, roots);
        }
        self.value(&object.default, roots);
        if self.objects.len() < 4096 {
            self.objects.insert(key, (object.clone(), roots[start..].into()));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::State;

    #[test]
    fn ordinary_projection_skips_a_walk_when_all_identities_are_live() {
        let (array, entry) = State::default().allocate("Array", "Array", Default::default(), vec![]);
        let exit = entry.freeze(&array).unwrap();
        let mut scan = Scan::default();
        let projected = exit.project_with(&[], &entry, false, &mut scan);
        assert_eq!(projected, exit);
        assert!(scan.objects.is_empty());

        // A handler may drop facts that refer to a separate dead identity.
        let mut exit = exit;
        exit.assumptions.insert(Value::Local(99), Value::Bool(true));
        let projected = exit.project_with(&[], &entry, true, &mut scan);
        assert!(projected.assumptions.is_empty());
    }

    #[test]
    fn shared_parent_reads_each_exits_child() {
        let (parent, state) = State::default().allocate("Array", "Array", Default::default(), vec![]);
        let (child, state) = state.allocate("Array", "Array", Default::default(), vec![]);
        let (left, state) = state.allocate("Array", "Array", Default::default(), vec![]);
        let (right, state) = state.allocate("Array", "Array", Default::default(), vec![]);
        let state = state.replace_data(&parent, vec![child.clone()]).unwrap();
        let first = state.replace_data(&child, vec![left.clone()]).unwrap();
        let second = state.replace_data(&child, vec![right.clone(), parent.clone()]).unwrap();
        let mut scan = Scan::default();
        for (exit, expected, absent) in [(&first, &left, &right), (&second, &right, &left), (&first, &left, &right)] {
            let projected = exit.project_with(std::slice::from_ref(&parent), &State::default(), false, &mut scan);
            assert_eq!(projected.heap.len(), 3);
            assert!(projected.object(expected).is_ok());
            assert!(projected.object(absent).is_err());
        }
        assert_eq!(scan.objects.len(), 5);
    }

    #[test]
    fn projection_preserves_bookkeeping_roots_and_drops_dangling_handler_facts() {
        let mut state = State::default();
        let mut values = Vec::new();
        for _ in 0..6 {
            let (value, next) = state.allocate("Array", "Array", Default::default(), vec![]);
            values.push(value);
            state = next;
        }
        let [env, frozen, escaped, owner, site, unused] = values.try_into().unwrap();
        state.env_presence.insert(env.clone(), Value::Bool(true));
        state.frozen_arrays.insert(frozen.clone());
        state.escaped_arrays.insert(escaped.local().unwrap());
        state = state.update(&owner, |object| { object.site.insert("owner".into(), site.clone()); }).unwrap();
        state.assumptions.insert(owner.clone(), unused.clone());
        let projected = state.project(std::slice::from_ref(&owner), &State::default(), true);
        for value in [env, frozen, escaped, owner, site] {
            assert!(projected.object(&value).is_ok());
        }
        assert!(projected.object(&unused).is_err());
        assert!(projected.assumptions.is_empty());
    }
}
