//! Maintain the index between expression placement and temporary transport.
//! Placement removes only leaf functions. Later rewrites remove private
//! globals but never functions. Keep the two renumberings separate.
use super::*;
use std::{cell::OnceCell, rc::Rc};

#[derive(Default)]
pub(super) struct Analysis {
    pub(super) control_sites: Option<Vec<u32>>,
    edges: OnceCell<Option<Rc<Control>>>,
    exclusive: OnceCell<HashSet<usize>>,
}

impl Function<'_> {
    pub(super) fn edges(&self, ops: &[I<'_>]) -> Option<Rc<Control>> {
        self.analysis.edges.get_or_init(|| {
            control::successors(ops, true, self.analysis.control_sites.as_deref()).map(Rc::new)
        }).clone()
    }

    pub(super) fn exclusive(&self, ops: &[I<'_>], graph: &Graph<'_>) -> &HashSet<usize> {
        self.analysis.exclusive.get_or_init(|| memo::exclusive_calls(self, ops, graph))
    }

    // Wrapping or unwrapping a whole payload moves instruction offsets,
    // but does not change which calls can occur together.
    pub(super) fn guard_changed(&mut self) {
        self.analysis.control_sites = None;
        self.analysis.edges.take();
        self.getter = None;
    }

    fn remap(&mut self, ids: &[Option<usize>]) {
        self.calls.retain_mut(|id| match ids[*id] {
            Some(new) => { *id = new; true }
            None => false,
        });
        for caller in &mut self.callers { *caller = ids[*caller].unwrap(); }
        if let Some(calls) = self.analysis.exclusive.get_mut() {
            *calls = calls.drain().filter_map(|id| ids[id]).collect();
        }
    }
}

impl<'a> Graph<'a> {
    pub(super) fn cache_slot(&mut self, field: usize, name: Id<'a>, owner: usize, reads: usize) -> Result<(), String> {
        if self.slot_ids.insert(name.name(), self.slots.len()).is_some() {
            return Err(format!("duplicate cache global ${}", name.name()));
        }
        self.slots.push(Slot {
            name, field, owner: Some(owner), writes: 1, shared_writer: false, reads: vec![owner; reads],
        });
        Ok(())
    }

    pub(super) fn inline_leaves(
        &mut self, fields: &mut Vec<ModuleField<'a>>, leaves: &HashMap<usize, usize>,
    ) {
        if leaves.is_empty() { return; }
        let mut removed = vec![false; fields.len()];
        let mut kept = 0;
        let ids: Vec<_> = self.functions.iter().enumerate().map(|(id, f)| {
            if leaves.contains_key(&id) {
                removed[f.field] = true;
                None
            } else {
                kept += 1;
                Some(kept - 1)
            }
        }).collect();
        // The read moves to the only caller, at precisely the call site.
        for slot in &mut self.slots {
            let mut moved = false;
            for reader in &mut slot.reads {
                if let Some(&caller) = leaves.get(reader) {
                    *reader = caller;
                    moved = true;
                }
                *reader = ids[*reader].unwrap();
            }
            if moved { slot.reads.sort_unstable(); }
            if let Some(owner) = &mut slot.owner { *owner = ids[*owner].unwrap(); }
        }
        for (_, writer) in &mut self.earlier_writers { *writer = ids[*writer].unwrap(); }
        self.function_ids.retain(|_, id| match ids[*id] {
            Some(new) => { *id = new; true }
            None => false,
        });
        self.functions.retain(|f| !removed[f.field]);
        for f in &mut self.functions { f.remap(&ids); }
        self.compact_fields(fields, &removed);
    }

    fn compact_fields(&mut self, fields: &mut Vec<ModuleField<'a>>, removed: &[bool]) {
        let mut offsets = Vec::with_capacity(fields.len());
        let mut kept = 0;
        fields.retain(|_| {
            let keep = !removed[offsets.len()];
            offsets.push(kept);
            kept += usize::from(keep);
            keep
        });
        for f in &mut self.functions { f.field = offsets[f.field]; }
        for s in &mut self.slots { s.field = offsets[s.field]; }
    }

    fn remove_slots(&mut self, fields: &mut Vec<ModuleField<'a>>, removed: &[bool]) {
        let mut ids = vec![None; self.slots.len()];
        let mut kept = 0;
        for (id, slot) in self.slots.iter().enumerate() {
            if removed[slot.field] {
                self.slot_ids.remove(slot.name.name());
            } else {
                ids[id] = Some(kept);
                if id != kept { self.slot_ids.insert(slot.name.name(), kept); }
                kept += 1;
            }
        }
        self.slots.retain(|s| !removed[s.field]);
        for f in &mut self.functions { f.getter = f.getter.and_then(|id| ids[id]); }
        for (slot, _) in &mut self.earlier_writers { *slot = ids[*slot].unwrap(); }
        self.compact_fields(fields, removed);
    }

    pub(super) fn update_getter(&mut self, fields: &[ModuleField<'a>], id: usize) {
        let f = &mut self.functions[id];
        let ModuleField::Func(def) = &fields[f.field] else { unreachable!() };
        let FuncKind::Inline { expression, locals } = &def.kind else { unreachable!() };
        f.getter = None;
        if locals.is_empty() && !f.exported && !f.explicit_type
            && def.ty.inline.as_ref().is_some_and(|ty| ty.results.as_ref() == [ValType::I32])
        {
            if let [I::global_get(Index::Id(name))] = expression.instrs.as_ref() {
                f.getter = self.slot_ids.get(name.name()).copied();
            }
        }
    }
}

// The memo passes can drop calls and introduce locals. Global accesses
// outside the private guard slots are unchanged. A shared memo additionally
// moves its single definition and reads to the original call sites.
#[derive(Default)]
pub(super) struct Edits {
    pub rewritten: Vec<usize>,
    pub stripped: Vec<usize>,
    pub moved: Vec<(usize, usize, Vec<usize>)>,
    pub removed: Vec<bool>,
}

impl Edits {
    pub(super) fn apply<'a>(self, graph: &mut Graph<'a>, fields: &mut Vec<ModuleField<'a>>) {
        for (slot, owner, mut readers) in self.moved {
            let info = &mut graph.slots[slot];
            info.owner = Some(owner);
            readers.sort_unstable();
            info.reads = readers;
        }
        for id in self.stripped {
            graph.functions[id].guard_changed();
            graph.update_getter(fields, id);
        }
        // Re-index only callers whose instructions actually changed. Keep
        // multiplicity and source order, including repeated calls to one target.
        let mut touched = HashSet::new();
        for id in self.rewritten {
            let f = &mut graph.functions[id];
            f.analysis = Analysis::default();
            let ModuleField::Func(def) = &fields[f.field] else { unreachable!() };
            let FuncKind::Inline { locals, expression } = &def.kind else { unreachable!() };
            f.declared.truncate(def.ty.inline.as_ref().map_or(0, |ty| ty.params.iter().filter(|p| p.0.is_some()).count()));
            f.declared.extend(locals.iter().filter_map(|local| local.id.map(|id| id.name())));
            let old = std::mem::take(&mut f.calls);
            f.tail_call = false;
            for op in &expression.instrs {
                if let I::call(Index::Id(name)) | I::return_call(Index::Id(name)) = op {
                    f.tail_call |= matches!(op, I::return_call(_));
                    if let Some(&callee) = graph.function_ids.get(name.name()) { f.calls.push(callee); }
                }
            }
            if old != f.calls {
                let calls = f.calls.clone();
                for target in old.into_iter().collect::<HashSet<_>>() {
                    graph.functions[target].callers.retain(|&caller| caller != id);
                }
                for target in calls {
                    graph.functions[target].callers.push(id);
                    touched.insert(target);
                }
            }
            graph.update_getter(fields, id);
        }
        for id in touched { graph.functions[id].callers.sort_unstable(); }
        if !self.removed.is_empty() { graph.remove_slots(fields, &self.removed); }
        #[cfg(test)]
        graph.check(fields);
    }
}

#[cfg(test)]
impl Graph<'_> {
    // Independent oracle for every intermediate index, not just the final Wasm.
    pub(super) fn check(&self, fields: &[ModuleField<'_>]) {
        let fresh = Graph::new(fields).unwrap();
        assert_eq!(self.function_ids, fresh.function_ids);
        assert_eq!(self.slot_ids, fresh.slot_ids);
        assert_eq!(self.earlier_writers, fresh.earlier_writers);
        assert_eq!(self.functions.len(), fresh.functions.len());
        assert_eq!(self.slots.len(), fresh.slots.len());
        for (a, b) in self.slots.iter().zip(&fresh.slots) {
            assert_eq!((a.field, a.owner, a.writes, a.shared_writer, &a.reads),
                       (b.field, b.owner, b.writes, b.shared_writer, &b.reads));
        }
        for (a, b) in self.functions.iter().zip(&fresh.functions) {
            assert_eq!((a.field, a.getter, &a.calls, &a.callers, &a.declared),
                       (b.field, b.getter, &b.calls, &b.callers, &b.declared));
            assert_eq!(a.tail_call, b.tail_call);
            let ops = body(fields, b);
            if let Some(known) = a.analysis.exclusive.get() {
                assert_eq!(known, b.exclusive(ops, &fresh));
            }
            if let Some(known) = a.analysis.edges.get() {
                let edges = b.edges(ops);
                assert_eq!(known.is_some(), edges.is_some());
                if let (Some(old), Some(new)) = (known, edges) {
                    assert_eq!(old.len(), new.len());
                    for pos in 0..old.len() {
                        assert!(old.targets(pos).eq(new.targets(pos)));
                    }
                }
            }
        }
    }
}
