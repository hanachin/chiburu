//! Restore lexical environments by identity; captured cells are shared within a request.
use crate::{machine::Machine, value::Value};
use indexmap::IndexMap;
use serde_json::Value as J;
impl Machine {
    fn capture_env(&mut self, id: u64) -> Result<Value, String> {
        let before = self.state.clone();
        let result = self.capture_env_inner(id, &mut std::collections::HashSet::new());
        if result.is_err() {
            self.state = before
        }
        result
    }
    fn capture_env_inner(
        &mut self,
        id: u64,
        active: &mut std::collections::HashSet<u64>,
    ) -> Result<Value, String> {
        if active.contains(&id) {
            return Err("captured environment cycle".into());
        }
        if let Some(v) = self.state.captures.get(&id) {
            return Ok(Value::Local(*v));
        }
        active.insert(id);
        let environment = self.world.saved_environment(id)?;
        let size = environment.locals;
        let (frame, state) =
            self.state
                .allocate("Frame", "Frame", IndexMap::new(), vec![Value::Nil; size]);
        self.state = state;
        self.state.captures.insert(id, frame.local()?);
        let parent = if let Some(id) = environment.parent {
            self.capture_env_inner(id, active)?
        } else {
            Value::Nil
        };
        let mut data = vec![Value::Nil; size];
        for (slot, cell_id) in environment.cells {
            let cell = &self.world.objects[&cell_id];
            let value = self.world.decode(&cell["value"])?;
            self.state.capture_cells.entry(cell_id).or_insert(value);
            self.state
                .capture_slots
                .insert((frame.local()?, slot), cell_id);
            data[slot] = self.state.capture_cells[&cell_id].clone();
        }
        self.state = self.state.update(&frame, |o| {
            o.data = data;
            if let Some(entry) = self.world.capture_entries.get(&id) {
                o.ivars.insert("method_entry".into(), Value::Symbol(entry.clone()));
            }
            o.ivars.insert("parent".into(), parent);
            o.ivars.insert("return_home".into(), Value::Nil);
            o.ivars.insert("backref_owner".into(), frame.clone());
            // A restored lexical environment captures cells, not the
            // previous activation's MatchData. A new match (including
            // failure) must define $~ before this closure can observe it.
            o.ivars.insert("backref".into(), crate::loop_backref::unknown());
        })?;
        active.remove(&id);
        Ok(frame)
    }
    pub(crate) fn saved_closure(
        &mut self,
        closure: &J,
        rid: u64,
        receiver: &Value,
        method: bool,
    ) -> Result<Value, String> {
        if closure.is_null() {
            return Ok(Value::Nil);
        }
        if let Some(id) = closure["request_closure"].as_u64() {
            let (owner, key) = self.world.request_closures.get(&id).ok_or("request closure missing")?;
            let captured = self.state.world_ivars.get(owner).and_then(|fields| fields.get(key))
                .ok_or("request closure environment missing")?;
            let Value::Block { rid: body, frame, receiver: bound, incoming, strict, copy } = captured
                else { return Err("request method needs a lexical closure".into()) };
            if *body != rid {
                return Err("request method body mismatch".into());
            }
            return Ok(Value::Block {
                rid, frame: *frame, receiver: if method { Box::new(receiver.clone()) } else { bound.clone() },
                incoming: incoming.clone(), strict: method || *strict, copy: *copy,
            });
        }
        let (_, object) = self.world.closure(closure, rid)?;
        let environment = self.world.saved_reference(&object["env"])?.0;
        let lexical_entry = object["defined_super_method_entry"].as_str().map(str::to_owned);
        let strict = method || object["strict"] == true;
        let receiver = if method {
            receiver.clone()
        } else {
            self.world.decode(&object["self"])?
        };
        let frame = self.capture_env(environment)?;
        if !method {
            if let Some(entry) = lexical_entry {
                let (owner, _) = entry.split_once('#').ok_or("saved lexical method entry")?;
                if !self.world.classes.contains_key(owner) {
                    return Err("saved lexical method owner missing".into());
                }
                let entry = Value::Symbol(entry.into());
                if self.state.object(&frame)?.ivars.get("method_entry").is_some_and(|old| old != &entry) {
                    return Err("saved lexical environment has conflicting method entries".into());
                }
                self.state = self.state.write(&frame, "method_entry", entry)?;
            }
        }
        Ok(Value::Block {
            rid,
            receiver: Box::new(receiver),
            frame: frame.local()?,
            incoming: Box::new(Value::Nil),
            strict,
            copy: None,
        })
    }
}

pub(crate) fn slot(state: &crate::state::State, frame: u64, depth: usize, index: usize)
    -> Result<Option<(Value, Option<u64>)>, String>
{
    let mut target = Value::Local(frame);
    for _ in 0..depth {
        if target == Value::Nil {
            return Ok(None);
        }
        target = state.object(&target)?.ivars.get("parent").cloned()
            .ok_or("missing lexical parent")?;
    }
    if target == Value::Nil {
        return Ok(None);
    }
    let id = target.local()?;
    let cell = state.capture_slots.get(&(id, index)).copied();
    if cell.is_none() && state.captures.values().any(|saved| *saved == id) {
        if index == 0 {
            return Err("capture coordinates".into());
        }
        if index >= state.object(&target)?.data.len() {
            return Ok(None);
        }
        return Err("missing captured Cell".into());
    }
    Ok(Some((target, cell)))
}

pub(crate) fn read(state: &crate::state::State, frame: u64, depth: usize, index: usize)
    -> Result<Value, String>
{
    match slot(state, frame, depth, index)? {
        None => Ok(Value::Nil),
        Some((_, Some(cell))) => state.capture_cells.get(&cell).cloned().ok_or("missing captured Cell".into()),
        Some((target, None)) => state.object(&target)?.data.get(index).cloned().ok_or("upvar slot".into()),
    }
}
// Both ordinary SETUPVAR and a committed residual write update the
// physical frame and the Cell shared by restored lexical environments.
pub(crate) fn write(state: &mut crate::state::State, target: &Value, index: usize,
    cell: Option<u64>, value: Value) -> Result<(), String> {
    state.write_frame_slot(target, index, value.clone())?;
    if let Some(cell) = cell { state.capture_cells.insert(cell, value); }
    Ok(())
}

/// Remove frames restored solely to read saved lexical cells inside a callback.
/// A cell shared with an earlier activation must still have its entry value.
pub(crate) fn discard_restored(
    world: &crate::world::World,
    entry: &crate::state::State,
    state: &mut crate::state::State,
) -> Result<(), String> {
    if state.captures.ptr_eq(&entry.captures) { return Ok(()); }
    let mut frames = std::collections::BTreeSet::new();
    let mut cells = std::collections::BTreeSet::new();
    for (saved, frame) in &state.captures {
        if entry.captures.contains_key(saved) {
            continue;
        }
        let environment = world.saved_environment(*saved)?;
        let value = Value::Local(*frame);
        let restored = state.object(&value)?;
        let parent = match environment.parent {
            Some(id) => Value::Local(*state.captures.get(&id).ok_or("restored capture parent")?),
            None => Value::Nil,
        };
        let method = world.capture_entries.get(saved).cloned().map(Value::Symbol);
        // A fresh restoration starts with an unreadable match. Its final
        // match is private unless independently retained by a caller root.
        if restored.kind != "Frame" || restored.ivars.len() != 4 + usize::from(method.is_some())
            || !restored.ivars.contains_key("backref")
            || restored.ivars.get("method_entry") != method.as_ref()
            || restored.ivars.get("parent") != Some(&parent)
            || restored.ivars.get("return_home") != Some(&Value::Nil)
            || restored.ivars.get("backref_owner") != Some(&value)
        {
            return Err("iterator changes a restored lexical frame".into());
        }
        for (slot, cell) in environment.cells {
            let original = match entry.capture_cells.get(&cell) {
                Some(value) => value.clone(),
                None => world.decode(&world.objects[&cell]["value"])?,
            };
            if state.capture_slots.get(&(*frame, slot)) != Some(&cell)
                || state.capture_cells.get(&cell) != Some(&original)
                || restored.data.get(slot) != Some(&original)
            {
                return Err("iterator changes a restored lexical cell".into());
            }
            cells.insert(cell);
        }
        frames.insert(*frame);
    }
    if frames.is_empty() { return Ok(()); }
    state.captures.retain(|_, frame| !frames.contains(frame));
    state.capture_slots.retain(|(frame, _), _| !frames.contains(frame));
    for cell in cells {
        if !entry.capture_cells.contains_key(&cell) {
            state.capture_cells.remove(&cell);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        machine::{Call, Completion},
        world::World,
    };
    use serde_json::json;
    use std::rc::Rc;
    fn machine() -> Machine {
        captured_machine(None, None)
    }

    fn captured_machine(first: Option<&str>, second: Option<&str>) -> Machine {
        let mut records = vec![];
        for id in [1, 2] {
            records.push(json!({"id":id,"nlocals":3,"nregs":4,"ilen":5,"instructions":[{"pc":0,"op":"ENTER","args":[0]},{"pc":1,"op":"GETUPVAR","args":[2,1,0]},{"pc":2,"op":"ADDI","args":[2,2]},{"pc":3,"op":"SETUPVAR","args":[2,1,0]},{"pc":4,"op":"RETURN","args":[2]}],"symbols":[],"children":[],"pool":[]}));
        }
        let mut objects = vec![
            json!({"id":10,"kind":"Cell","value":1}),
            json!({"id":11,"kind":"Env","scope_irep":1,"closed":true,"parent":null,"cells":[[1,{"ref":10}]]}),
            json!({"id":12,"kind":"Env","scope_irep":2,"closed":true,"parent":null,"cells":[[1,{"ref":10}]]}),
            json!({"id":13,"kind":"Closure","irep":1,"env":{"ref":11},"self":null,"strict":true}),
            json!({"id":14,"kind":"Closure","irep":2,"env":{"ref":12},"self":null,"strict":true}),
        ];
        if let Some(entry) = first { objects[3]["defined_super_method_entry"] = json!(entry); }
        if let Some(entry) = second {
            objects[4]["env"] = json!({"ref":11});
            objects[4]["defined_super_method_entry"] = json!(entry);
        }
        Machine::new(World::new(json!({"classes":{"Integer":{"id":1}},"methods":{},"ireps":records,"objects":objects})).unwrap()).unwrap()
    }
    #[test]
    fn restored_lexical_owner_replays_only_for_an_unchanged_capture() {
        let mut m = captured_machine(Some("Integer#a"), Some("Integer#a"));
        let before = m.state.clone();
        let frame = m.capture_env(11).unwrap();
        let owner = Value::Symbol("Integer#a".into());
        assert_eq!(m.state.object(&frame).unwrap().ivars.get("method_entry"), Some(&owner));
        let mut changed = m.state.write(&frame, "method_entry", Value::Nil).unwrap();
        assert!(discard_restored(&m.world, &before, &mut changed).is_err());
        discard_restored(&m.world, &before, &mut m.state).unwrap();
        let again = m.capture_env(11).unwrap();
        assert_eq!(m.state.object(&again).unwrap().ivars.get("method_entry"), Some(&owner));

        let mut conflicting = captured_machine(Some("Integer#a"), Some("Integer#b"));
        let before = conflicting.state.clone();
        conflicting.saved_closure(&json!({"ref":13}), 1, &Value::Nil, false).unwrap();
        assert!(discard_restored(&conflicting.world, &before, &mut conflicting.state).is_err());
        assert!(conflicting.saved_closure(&json!({"ref":14}), 2, &Value::Nil, false).is_err());
    }

    #[test]
    fn a_freshly_restored_match_must_be_defined_in_its_own_activation() {
        let mut m = machine();
        let entry = m.state.clone();
        let home = m.capture_env(11).unwrap();
        assert!(crate::loop_backref::read(&m.state, &home).is_err());
        let (data, state) = m.state.allocate("MatchData", "Instance", Default::default(), vec![]);
        m.state = state.write(&home, "backref", data.clone()).unwrap();
        assert_eq!(crate::loop_backref::read(&m.state, &home).unwrap(), data);
        discard_restored(&m.world, &entry, &mut m.state).unwrap();
        let next = m.capture_env(11).unwrap();
        assert!(crate::loop_backref::read(&m.state, &next).is_err());
        m.state = m.state.write(&next, "backref", Value::Nil).unwrap();
        assert_eq!(crate::loop_backref::read(&m.state, &next).unwrap(), Value::Nil);
        discard_restored(&m.world, &entry, &mut m.state).unwrap();
    }

    #[test]
    fn saved_closures_share_cells_and_branch_copies_do_not_leak() {
        let mut m = machine();
        let first = m
            .saved_closure(&json!({"ref":13}), 1, &Value::Nil, true)
            .unwrap();
        let second = m
            .saved_closure(&json!({"ref":14}), 2, &Value::Nil, true)
            .unwrap();
        let untouched = m.clone();
        for (rid, closure, want) in [(1, first, 3), (2, second, 5)] {
            m.enter(Call {
                rid,
                receiver: Value::Nil,
                args: vec![],
                closure,
                block: Value::Nil,
                entry: None,
                keywords: vec![],
                destination: 0,
            })
            .unwrap();
            assert!(matches!(m.run().unwrap(),Completion::Return(v)if v==Value::int(want)));
        }
        assert_eq!(m.state.capture_cells[&10], Value::int(5));
        assert_eq!(untouched.state.capture_cells[&10], Value::int(1));
    }
    #[test]
    fn open_capture_environment_is_refused() {
        let mut m = machine();
        Rc::make_mut(&mut m.world.objects).get_mut(&11).unwrap()["closed"] = json!(false);
        assert!(m
            .saved_closure(&json!({"ref":13}), 1, &Value::Nil, true)
            .is_err());
    }
}
