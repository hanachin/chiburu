//! Demand-driven fixed point. An edge is a read of a provisional result,
//! including a negative answer which may leave no call in the emitted plan.
//! Function indices also give the order used by a full round. A reader
//! already visited this round runs in the next one (including self edges).
use crate::heap_strings::{Answer, Query};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Default)]
pub(super) struct Worklist {
    heap: BTreeMap<Query, BTreeMap<usize, Answer>>,
    readers: BTreeMap<usize, BTreeSet<usize>>,
    ready: BTreeMap<usize, &'static str>,
    next: BTreeMap<usize, &'static str>,
}

impl Worklist {
    pub(super) fn discover(&mut self, id: usize) {
        self.ready.insert(id, "native: first build in solve");
    }

    pub(super) fn pop(&mut self) -> Option<(usize, &'static str)> {
        self.ready.pop_first()
    }

    pub(super) fn forget(&mut self, reader: usize, old: impl Iterator<Item = usize>) {
        for id in old {
            if let Some(readers) = self.readers.get_mut(&id) {
                readers.remove(&reader);
                if readers.is_empty() { self.readers.remove(&id); }
            }
        }
    }

    pub(super) fn observe(&mut self, reader: usize, inputs: impl Iterator<Item = usize>) {
        for id in inputs { self.readers.entry(id).or_default().insert(reader); }
    }

    pub(super) fn observe_heap(&mut self, id: usize, reads: &BTreeMap<Query, Answer>) {
        for (&query, &answer) in reads {
            self.heap.entry(query).or_default().insert(id, answer);
        }
    }

    pub(super) fn forget_heap(&mut self, id: usize, reads: &BTreeMap<Query, Answer>) {
        for query in reads.keys() {
            if let Some(readers) = self.heap.get_mut(query) {
                readers.remove(&id);
                if readers.is_empty() { self.heap.remove(query); }
            }
        }
    }

    // A store can change a query through transitive heap flow without
    // changing the writer's return. Resolve each distinct query once.
    pub(super) fn check_heap(&mut self, answer: impl Fn(Query) -> Answer) {
        for (&query, readers) in &self.heap {
            let current = answer(query);
            for (&id, &old) in readers {
                if current != old { self.next.entry(id).or_insert("native: heap facts changed"); }
            }
        }
    }

    pub(super) fn changed(&mut self, id: usize) {
        let Some(readers) = self.readers.get(&id) else { return };
        for &reader in readers {
            let queue = if reader > id { &mut self.ready } else { &mut self.next };
            queue.entry(reader).or_insert("native: callee summary changed");
        }
    }

    pub(super) fn invalidate(&mut self, id: usize, reason: &'static str) {
        self.next.entry(id).or_insert(reason);
    }

    pub(super) fn scheduled(&self, id: usize) -> bool { self.next.contains_key(&id) }

    pub(super) fn advance(&mut self) -> bool {
        debug_assert!(self.ready.is_empty());
        std::mem::swap(&mut self.ready, &mut self.next);
        !self.ready.is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_three_vertex_graph_reaches_the_full_iteration_result() {
        // Include every self edge, SCC, disconnected graph and
        // combination of initially empty/nonempty summaries. Propagate sets
        // of causes, so a new bit matters even after a normal exit is known.
        for edges in 0..512 {
            for seeds in 0..8 {
                let inputs = |id: usize| (0..3usize).filter(move |&j| edges & (1 << (3 * id + j)) != 0);
                let transfer = |id: usize, facts: &[u8; 3]| {
                    inputs(id).fold(seeds & (1 << id), |bits, j| bits | facts[j])
                };
                let mut full = [0; 3];
                let mut rounds = 0;
                loop {
                    let old = full;
                    for i in 0..3 { full[i] = transfer(i, &full); }
                    rounds += 1;
                    if full == old { break; }
                }
                let mut work = Worklist::default();
                let mut found = [0; 3];
                let mut visits = 0;
                for i in 0..3 { work.discover(i); }
                loop {
                    while let Some((i, _)) = work.pop() {
                        visits += 1;
                        assert!(visits <= rounds * 3);
                        work.observe(i, inputs(i));
                        let value = transfer(i, &found);
                        if found[i] != value {
                            found[i] = value;
                            work.changed(i);
                        }
                    }
                    if !work.advance() { break; }
                }
                assert_eq!(found, full, "edges={edges} seeds={seeds}");
            }
        }
    }

    #[test]
    fn heap_only_updates_wake_readers_of_the_changed_answer() {
        use crate::heap_strings::Slot;
        let mut work = Worklist::default();
        let a = Query::Frozen(Slot::Array);
        let b = Query::Frozen(Slot::Hash);
        let old = BTreeMap::from([(a, Answer::Frozen(true))]);
        work.observe_heap(1, &old);
        work.observe_heap(2, &BTreeMap::from([(b, Answer::Frozen(true))]));
        work.observe_heap(3, &old);
        work.forget_heap(3, &old);
        // No change notification for a method result.
        work.check_heap(|q| Answer::Frozen(q != a));
        assert!(work.advance());
        assert_eq!(work.pop(), Some((1, "native: heap facts changed")));
        assert!(work.pop().is_none());
        work.forget_heap(1, &old);
        work.observe_heap(1, &BTreeMap::from([(a, Answer::Frozen(false))]));
        work.check_heap(|q| Answer::Frozen(q != a));
        assert!(!work.advance());
    }

    #[test]
    fn replaced_edges_and_stable_intermediates_stop_propagation() {
        let mut work = Worklist::default();
        work.observe(0, [1].into_iter());
        work.observe(1, [2].into_iter());
        work.forget(1, [2].into_iter());
        work.observe(1, [3, 4].into_iter());
        work.changed(2);
        assert!(!work.advance());
        work.changed(3);
        work.changed(4);
        assert!(work.advance());
        assert_eq!(work.pop().unwrap().0, 1);
        // Both updates were consumed together. The intermediate still has
        // the same result, so reader zero never needs another visit.
        assert!(work.pop().is_none());
        assert!(!work.advance());
    }
}
