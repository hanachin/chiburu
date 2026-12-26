//! Bytecode-local analysis can survive a relink independently of request
//! state, dispatch and even the order in which methods are specialized.
use super::*;
use crate::analysis_log::Reporter;
use std::collections::HashSet;

#[derive(Default)]
struct Source {
    raw: im_rc::HashMap<u64, Rc<serde_json::Value>>,
    keys: HashMap<Vec<u8>, Vec<u64>>,
    records: im_rc::HashMap<u64, Rc<Record>>,
    readers: im_rc::HashMap<u64, crate::ivar_getter::Reader>,
    flows: FlowCache,
    live: LivenessCache,
    blocks: crate::block_reuse::SharedCache,
}

thread_local! {
    static SOURCE: RefCell<Source> = RefCell::default();
}

pub(crate) fn extend() {
    SOURCE.with_borrow_mut(Source::seal);
}

pub(crate) fn finish() { SOURCE.take(); }

pub(crate) fn prepare(world: World, reporter: Option<Reporter>) -> Result<Machine, String> {
    if crate::world::LOAD_REQUEST.get().is_none() || !crate::recursive_methods::native_reuse_enabled()
        || !crate::load_hints::tracking(&world)
    {
        return Machine::new(world);
    }
    SOURCE.with_borrow_mut(|source| source.prepare(world, reporter))
}

impl Source {
    fn seal(&mut self) {
        // The linker moves the core when a file adds source records.
        // Index by local bytecode. Never use this equivalence for dispatch.
        for (&id, row) in &self.raw {
            let key = crate::load_hints::inputs::body_key(row);
            self.keys.entry(key).or_default().push(id);
        }
        self.raw.clear();
    }

    fn prepare(&mut self, mut world: World, reporter: Option<Reporter>) -> Result<Machine, String> {
        let mut records = im_rc::HashMap::new();
        let mut readers = im_rc::HashMap::new();
        let mut reused = 0;
        let mut relocated = Vec::new();
        for (&id, raw) in &world.records {
            let prior = if self.raw.get(&id).is_some_and(|old| Rc::ptr_eq(old, raw)) {
                Some(id)
            } else if !self.keys.is_empty() {
                self.keys.get(&crate::load_hints::inputs::body_key(raw)).map(|ids| {
                    if ids.contains(&id) { id } else { *ids.iter().min().unwrap() }
                })
            } else {
                None
            };
            let (record, reader) = if let Some(previous) = prior {
                let mut body = self.records[&previous].clone();
                reused += 1;
                if previous != id {
                    Rc::make_mut(&mut body).id = id;
                    relocated.push((previous, id));
                }
                (body, self.readers.get(&previous).copied())
            } else {
                Machine::decode_record(id, raw)?
            };
            if let Some(reader) = reader { readers.insert(id, reader); }
            records.insert(id, record);
        }
        self.keys.clear();
        let unchanged = |id: &u64, body: &Rc<Record>| records.get(id).is_some_and(|r| Rc::ptr_eq(r, body));
        let mut flows = self.flows.take();
        let mut live = self.live.take();
        for &(from, to) in &relocated {
            let record = &records[&to];
            let prior = &self.records[&from];
            if let Some((_, flow)) = flows.get(&from).filter(|(r, _)| Rc::ptr_eq(r, prior)) {
                self.flows.borrow_mut().insert(to, (record.clone(), flow.clone()));
            }
            if record.children.is_empty() {
                if let Some((_, info)) = live.get(&from).filter(|(r, _)| Rc::ptr_eq(r, prior)) {
                    self.live.borrow_mut().insert(to, (record.clone(), info.clone()));
                }
            }
        }
        flows.retain(|id, (body, _)| unchanged(id, body));
        self.flows.borrow_mut().extend(flows);
        // Capture slots depend on all lexical descendants, even if the
        // parent instructions didn't change. Calls do not affect liveness.
        live.retain(|id, (body, _)| {
            if !unchanged(id, body) { return false; }
            let mut todo = body.children.clone();
            let mut seen = HashSet::new();
            while let Some(child) = todo.pop() {
                if !seen.insert(child) { continue; }
                let Some(old) = self.records.get(&child) else { return false };
                if !unchanged(&child, old) { return false; }
                todo.extend_from_slice(&old.children);
            }
            true
        });
        self.live.borrow_mut().extend(live);
        let programs = self.blocks.borrow_mut().relink(unchanged);
        if let Some(log) = reporter.filter(|_| reused > 0) {
            log.event("capture_records", serde_json::json!({
                "reused": reused, "relocated": relocated.len(), "decoded": records.len() - reused, "flows": self.flows.borrow().len(),
                "liveness": self.live.borrow().len(), "block_programs": programs,
            }));
        }
        self.raw = world.records.clone();
        self.records = records.clone();
        self.readers = readers.clone();
        world.runtime_classes = crate::runtime_classes::RuntimeClasses::discover(&world, &records);
        let mut machine = Machine::with_records(world, records, readers);
        machine.flows = self.flows.clone();
        machine.liveness = self.live.clone();
        machine.source_transfers = self.blocks.clone();
        Ok(machine)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn image(position: u64, slot: usize) -> World {
        World::new(json!({
            "objects": [], "classes": {}, "methods": {},
            "ireps": [
                {"id":1,"position":position,"nregs":5,"nlocals":4,"ilen":1,"children":[2],
                    "instructions":[{"pc":0,"op":"RETNIL"}]},
                {"id":2,"nregs":2,"ilen":2,"instructions":[
                    {"pc":0,"op":"GETUPVAR","args":[1,slot,0]}, {"pc":1,"op":"RETURN","args":[1]}]},
                {"id":3,"nregs":3,"ilen":1,"instructions":[{"pc":0,"op":"RETNIL"}]}
            ]
        })).unwrap()
    }

    #[test]
    fn relocated_bytecode_reuses_flow_but_not_the_old_record_id() {
        let mut source = Source::default();
        let a = source.prepare(image(10, 1), None).unwrap();
        let old = a.flow_for(&a.records[&3]);
        source.seal();
        let mut moved = image(20, 1);
        let mut row = moved.records.remove(&3).unwrap();
        Rc::make_mut(&mut row)["id"] = json!(5);
        moved.records.insert(5, row);
        let b = source.prepare(moved, None).unwrap();
        assert_eq!(b.records[&5].id, 5);
        assert!(!b.records.contains_key(&3));
        assert!(Rc::ptr_eq(&old, &b.flow_for(&b.records[&5])));
    }

    #[test]
    fn changed_closure_invalidates_parent_liveness_but_not_flow_or_siblings() {
        let mut source = Source::default();
        let old = source.prepare(image(10, 1), None).unwrap();
        for id in [1, 3] {
            let record = old.records[&id].clone();
            let flow = old.flow_for(&record);
            let live = crate::frame_liveness::analyze(&old.records, &record, &flow).unwrap();
            source.live.borrow_mut().insert(id, (record, Some(Rc::new(live))));
        }
        let flow = old.flow_for(&old.records[&1]);
        source.seal();
        let new = source.prepare(image(50, 2), None).unwrap();
        assert!(Rc::ptr_eq(&old.records[&1], &new.records[&1]));
        assert!(!Rc::ptr_eq(&old.records[&2], &new.records[&2]));
        assert!(Rc::ptr_eq(&flow, &new.flow_for(&new.records[&1])));
        assert!(!new.liveness.borrow().contains_key(&1));
        assert!(new.liveness.borrow().contains_key(&3));
        let live = crate::frame_liveness::analyze(&new.records, &new.records[&1], &flow).unwrap();
        assert!(live.captured.bit(2));
        assert!(!live.captured.bit(1));
    }
}
