//! Read-only root summaries shared by the exits of one analysis.
use crate::{immutable_references::Pool, state::Instance, value::Value};
use std::{collections::{HashMap, HashSet}, rc::{Rc, Weak}};

/// Allocation normally gives consecutive IDs. Bound the dense prefix by
/// the actual heap size: resumptions, sparse heaps and handler references
/// may contain arbitrary u64 IDs and must still compare exactly.
pub(crate) struct Live {
    words: Vec<u64>,
    sparse: HashSet<u64>,
}

impl Live {
    pub fn new(objects: usize) -> Self {
        Self { words: vec![0; objects / 16 + 1], sparse: HashSet::new() }
    }

    pub fn insert(&mut self, id: u64) -> bool {
        if id / 64 >= self.words.len() as u64 { return self.sparse.insert(id); }
        let word = &mut self.words[(id / 64) as usize];
        let mask = 1 << (id % 64);
        let fresh = *word & mask == 0;
        *word |= mask;
        fresh
    }

    pub fn contains(&self, id: &u64) -> bool {
        if id / 64 >= self.words.len() as u64 { return self.sparse.contains(id); }
        self.words[(id / 64) as usize] & (1 << (id % 64)) != 0
    }
}

// A scheduler can reuse outgoing edges between successive joins. Only
// the allocation identifies an object, never the local ID in a branch.
pub(crate) type Shared = Rc<std::cell::RefCell<Scan>>;

#[derive(Default)]
pub(crate) struct Scan {
    values: Pool,
    objects: HashMap<*const Instance, (Weak<Instance>, Box<[u64]>)>,
}

impl Scan {
    pub(crate) fn scheduler() -> Shared {
        // Keep the immutable container pool small over a whole worklist.
        Rc::new(std::cell::RefCell::new(Self { values: Pool::new(256), ..Self::default() }))
    }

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
        // A Weak reserves the address without retaining the object. Even
        // for a sole owner, Rc::make_mut must detach before a write. Never
        // cache transitive reachability: a child can change on another arm.
        let start = roots.len();
        for value in object.ivars.values().chain(&object.data).chain(object.site.values()) {
            self.value(value, roots);
        }
        for (key, value) in &object.pairs {
            self.value(key, roots);
            self.value(value, roots);
        }
        self.value(&object.default, roots);
        if roots.len() - start <= 64 {
            if self.objects.len() == 4096 {
                self.objects.clear();
            }
            self.objects.insert(key, (Rc::downgrade(object), roots[start..].into()));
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
    fn scheduler_edges_do_not_retain_objects_or_survive_in_place_updates() {
        let (array, mut state) = State::default().allocate("Array", "Array", Default::default(), vec![Value::Local(1)]);
        let mut object = state.heap.remove(&array.local().unwrap()).unwrap();
        let shared = Scan::scheduler();
        let mut roots = vec![];
        shared.borrow_mut().object(&object, &mut roots);
        assert_eq!(Rc::strong_count(&object), 1);
        let old = Rc::downgrade(&object);
        Rc::make_mut(&mut object).data[0] = Value::Local(2);
        assert!(old.upgrade().is_none());
        shared.borrow_mut().object(&object, &mut roots);
        assert_eq!(roots, [1, 2]);
    }

    #[test]
    fn caller_roots_match_explicit_walk_even_for_sparse_and_missing_ids() {
        let (parent, mut entry) = State::default().allocate("Array", "Array", Default::default(), vec![]);
        let sparse = u64::MAX - 1;
        entry.heap.insert(sparse, entry.object_ref(&parent).unwrap().clone());
        let (child, exit) = entry.allocate("Array", "Array", Default::default(), vec![parent.clone()]);
        let (runtime, exit) = exit.allocate("Hash", "Hash", Default::default(), vec![]);
        let (dead, exit) = exit.allocate("Array", "Array", Default::default(), vec![]);
        let mut exit = exit.replace_data(&parent, vec![child.clone()]).unwrap();
        exit.heap.remove(&sparse);
        exit.runtime_hashes.insert(sparse, runtime.clone());
        exit.assumptions.insert(Value::Local(sparse), Value::Bool(true));
        let roots = [parent, Value::Local(sparse)];
        for handler in [false, true] {
            let result = exit.project(&[], &entry, handler);
            assert_eq!(result, exit.project(&roots, &State::default(), handler));
            assert!(result.object(&runtime).is_ok());
            assert!(result.object(&child).is_ok());
            assert!(result.object(&dead).is_err());
            assert_eq!(result.assumptions.get(&Value::Local(sparse)), Some(&Value::Bool(true)));
        }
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
