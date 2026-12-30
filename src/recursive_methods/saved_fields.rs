//! A matched save/restore of receiver fields is a private activation
//! record if the save stack itself is unobservable. Ordinary reads of a
//! saved field need its incoming value in the receiver projection. This
//! projection verifies that every returning exit has restored the frame.
//! A recoverable exception while the frame is live invalidates the proof.
//! Only an exception that terminates the export can abandon a live frame.
use super::*;
use crate::opcode::Opcode::*;

const ACTIVE: &str = "active projected receiver frame";

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Frame {
    pub(super) record: u64,
    terminal_raise: bool,
    inherited: bool,
    stack: String,
    fields: Vec<String>,
    save: (usize, usize, usize),
    restore: (usize, usize, usize),
}

impl Frame {
    fn pattern(record: &crate::flow::Record, start: usize) -> Option<Self> {
        let code = &record.instructions;
        let get = |i: usize| {
            let row = code.get(i)?;
            (row.op == GetIvar).then(|| (row.args[0], record.symbols[row.args[1] as usize].clone()))
        };
        let (base, stack) = get(start)?;
        if base < record.nlocals as i64 { return None; }
        let mut fields = Vec::new();
        let mut pc = start + 1;
        while let Some((slot, field)) = get(pc) {
            if field == stack || fields.contains(&field) || slot != base + (pc - start) as i64 { return None; }
            fields.push(field);
            pc += 1;
        }
        let array = code.get(pc)?;
        let push = code.get(pc + 1)?;
        if fields.is_empty() || array.op != Array || array.args.as_ref() != [base + 1, fields.len() as i64]
            || push.op != Send || push.args[0] != base || push.args[2] != 1
            || record.symbols[push.args[1] as usize] != "push"
        { return None; }
        let save = (start, pc + 2, base as usize);
        let end = (pc + 2..code.len()).find(|i| get(*i).is_some_and(|(_, name)| name == stack))?;
        let (tmp, _) = get(end)?;
        let pop = code.get(end + 1)?;
        if pop.op != SendZero || pop.args[0] != tmp || record.symbols[pop.args[1] as usize] != "pop"
        { return None; }
        // Parallel assignment can read the popped tuple directly or
        // splat it into an empty array. The matched push proves the pop
        // returns an Array. Both forms must restore every field in order.
        let (first, tuple) = if code.get(end + 2)?.op == ArrayConcat {
            let nil = code.get(end - 1)?;
            if nil.op != LoadNil || nil.args[0] != tmp - 1 || code[end + 2].args[0] != tmp - 1 {
                return None;
            }
            (end + 3, tmp - 1)
        } else {
            (end + 2, tmp)
        };
        if tuple < record.nlocals as i64 { return None; }
        for (i, name) in fields.iter().enumerate() {
            let item = code.get(first + i * 2)?;
            let store = code.get(first + i * 2 + 1)?;
            if item.op != ArrayRef || item.args.as_ref() != [tuple + 1, tuple, i as i64]
                || store.op != SetIvar || store.args[0] != tuple + 1 || &record.symbols[store.args[1] as usize] != name
            { return None; }
        }
        let restore = (end, first + fields.len() * 2, tuple as usize);
        Some(Self { record: record.id, terminal_raise: false, inherited: false, stack, fields, save, restore })
    }

    // An inlined callee may use the same private stack to save just one
    // current field. Only its own push/pop pair can see that suffix. Unlike
    // the projected caller, it has the concrete value returned by the pop.
    fn nested(&self, m: &Machine, frame: &crate::machine::Activation) -> Option<Self> {
        let record = &frame.record;
        let code = &record.instructions;
        let stack_read = |pc: usize| {
            let op = code.get(pc)?;
            (op.op == GetIvar && record.symbols[op.args[1] as usize] == self.stack).then(|| op.args[0])
        };
        stack_read(frame.pc)?;
        if !record.catch_handlers.is_empty() { return None; }
        let mut reads = (0..code.len()).filter_map(|i| stack_read(i).map(|slot| (i, slot)));
        let (start, base) = reads.next()?;
        let (end, tmp) = reads.next()?;
        if reads.next().is_some() || start + 3 > end || base < record.nlocals as i64 || tmp < record.nlocals as i64 {
            return None;
        }
        let load = code.get(start + 1)?;
        let push = code.get(start + 2)?;
        let pop = code.get(end + 1)?;
        let store = code.get(end + 2)?;
        if load.op != GetIvar || load.args[0] != base + 1
            || push.op != Send || push.args[0] != base || push.args[2] != 1
            || record.symbols[push.args[1] as usize] != "push"
            || pop.op != SendZero || pop.args[0] != tmp || record.symbols[pop.args[1] as usize] != "pop"
            || store.op != SetIvar || store.args[0] != tmp || store.args[1] != load.args[1]
        { return None; }
        let name = &record.symbols[load.args[1] as usize];
        if !self.temporary(name) { return None; }
        let flow = m.flow_for(record);
        if !flow.valid || !flow.context_known || flow.targets.iter().flatten().any(|&pc|
            start < pc && pc < start + 3 || end < pc && pc < end + 3)
        { return None; }
        let receiver = m.state.object(&frame.receiver).ok()?;
        if !self.private_suffix(receiver, &frame.receiver) || m.state.frozen.contains(&frame.receiver.local().ok()?) {
            return None;
        }
        Some(Self {
            record: record.id, terminal_raise: self.terminal_raise, inherited: false, stack: self.stack.clone(),
            fields: vec![name.clone()], save: (start, start + 3, base as usize), restore: (end, end + 3, tmp as usize),
        })
    }

    fn private_suffix(&self, object: &crate::state::Instance, receiver: &Value) -> bool {
        if object.ivars.contains_key(ACTIVE) {
            object.ivars.get(&self.stack) == Some(&self.saved_stack(receiver))
        } else {
            self.inherited && !object.ivars.contains_key(&self.stack)
        }
    }

    // A separately scheduled helper may run between the push and pop.
    // Pass the proof of a private stack to its specialization, never its
    // contents. Direct reads of the missing stack still fail in check().
    pub(super) fn inherit(m: &mut Machine, call: &Call) -> Option<Self> {
        let parent = if let Some(native) = &m.native_frame {
            let (formal, projection) = native.projection.as_ref()?;
            let parent = projection.graph.saved.as_ref()?;
            if !formal.is_root(&call.receiver) || call.rid == parent.record
                || !parent.private_suffix(m.state.object(&call.receiver).ok()?, &call.receiver)
                || m.state.frozen.contains(&call.receiver.local().ok()?)
            { return None; }
            parent.clone()
        } else {
            // The first invocation can still be inline. Prove privacy
            // against the actual Array and the new call's operands here.
            let record = m.stack.iter().rev().filter(|f|
                f.receiver == call.receiver && f.record.id != call.rid
            ).find_map(|f| {
                let frame = (0..f.pc.min(f.record.instructions.len())).find_map(|pc|
                    Self::pattern(&f.record, pc))?;
                (frame.save.1 <= f.pc && f.pc <= frame.restore.0).then_some(f.record.id)
            })?;
            Self::capture_for(m, call, record)?
        };
        Some(Self { inherited: true, terminal_raise: parent.terminal_raise && !m.may_resume_on_raise(), ..parent })
    }

    pub(super) fn capture(m: &mut Machine, call: &Call) -> Option<Self> {
        Self::capture_for(m, call, call.rid)
    }

    fn capture_for(m: &mut Machine, call: &Call, rid: u64) -> Option<Self> {
        let record = m.records.get(&rid)?;
        if !record.catch_handlers.is_empty() { return None; }
        let mut frame = (0..record.instructions.len()).find_map(|pc| Self::pattern(record, pc))?;
        // This flag participates in projection equality. An exception may
        // abandon the saved slots only if it terminates the export, including
        // across all recursive callers. A rescue or ensure needs real state.
        let terminal = match &m.native_frame {
            None => matches!(m.entry_result, Some(crate::application::EntryResult::Text)),
            Some(native) => native.projection.as_ref().and_then(|(_, p)| p.graph.saved.as_ref())
                .is_some_and(|caller| caller.terminal_raise),
        };
        frame.terminal_raise = terminal && !m.may_resume_on_raise();
        let flow = m.flow_for(record);
        if !flow.valid || !flow.context_known || flow.targets.iter().flatten().any(|pc|
            [frame.save, frame.restore].iter().any(|(start, end, _)| start < pc && pc < end))
        { return None; }
        let receiver = m.state.object(&call.receiver).ok()?;
        if m.state.frozen.contains(&call.receiver.local().ok()?) { return None; }
        // A recursive edge inside the same proof sees the private suffix.
        if let Some((formal, projection)) = m.native_frame.as_ref().and_then(|f| f.projection.as_ref()) {
            if formal.is_root(&call.receiver) && projection.graph.saved.as_ref().is_some_and(|s|
                s.record == frame.record && s.private_suffix(receiver, &call.receiver))
            { return Some(frame); }
        }
        let stack = receiver.ivars.get(&frame.stack)?;
        let id = stack.local().ok()?;
        let array = m.state.object(stack).ok()?;
        if call.args.contains(stack) || array.kind != "Array" || array.class != "Array" || !array.site.is_empty()
            || !array.ivars.is_empty() || m.state.frozen.contains(&id) || m.state.escaped_arrays.contains(&id)
            || receiver.ivars.values().filter(|v| *v == stack).count() != 1
            || frame.fields.iter().any(|name| !receiver.ivars.contains_key(name))
        { return None; }
        crate::dynamic::verify(m, "Array", "push", false).ok()?;
        crate::dynamic::verify(m, "Array", "pop", false).ok()?;
        Some(frame)
    }

    fn restore(&self, object: &mut crate::state::Instance, formal: &crate::projection_reads::Formal) {
        object.ivars.shift_remove(ACTIVE);
        object.ivars.shift_remove(&self.stack);
        for name in &self.fields {
            match formal.root_field(name) {
                Some(original) => { object.ivars.insert(name.clone(), original.clone()); }
                None => { object.ivars.shift_remove(name); }
            }
        }
    }

    pub(super) fn local_cursor(&self, m: &Machine, receiver: &Value) -> Option<(String, Value)> {
        let receiver = m.state.object(receiver).ok()?;
        let mut candidates = self.fields.iter().filter_map(|key| {
            let value = receiver.ivars.get(key)?;
            let id = value.local().ok()?;
            (id >= m.iterator_local_start.or_else(|| m.source_loop.as_ref().map(|s| s.first_local))? && m.state.heap.get(&id)?.kind == "StringScanner")
                .then(|| (key.clone(), value.clone()))
        });
        let candidate = candidates.next()?;
        candidates.next().is_none().then_some(candidate)
    }

    pub(crate) fn raises_terminate(&self) -> bool { self.terminal_raise }

    // A nested loop can stop in the middle of a callee's save/pop
    // pair. Its comparison point is the enclosing activation, whose
    // own save may still be live, not the top-level formal receiver.
    pub(crate) fn discard_terminal_frame(
        &self, formal: &crate::projection_reads::Formal, baseline: &crate::state::State,
        state: &mut crate::state::State,
    ) -> Result<(), Failure> {
        if !self.terminal_raise { return Ok(()); }
        let receiver = formal.receiver();
        let prior = baseline.object(&receiver)?;
        let current = state.object(&receiver)?;
        if current.ivars.get(ACTIVE) == prior.ivars.get(ACTIVE) { return Ok(()); }
        *state = state.update(&receiver, |object| {
            for name in [ACTIVE, self.stack.as_str()].into_iter().chain(self.fields.iter().map(String::as_str)) {
                match prior.ivars.get(name) {
                    Some(value) => { object.ivars.insert(name.to_owned(), value.clone()); }
                    None => { object.ivars.shift_remove(name); }
                }
            }
        })?;
        Ok(())
    }

    pub(crate) fn terminal_state(&self, state: &crate::state::State, formal: &crate::projection_reads::Formal)
        -> Result<Option<crate::state::State>, Failure>
    {
        if !self.terminal_raise { return Ok(None); }
        Ok(Some(state.update(&formal.receiver(), |o| self.restore(o, formal))?))
    }

    pub(super) fn synthetic_read(&self, key: &str) -> bool {
        self.stack == key || !self.inherited && self.temporary(key)
    }

    pub(crate) fn covers(&self, key: &str) -> bool { self.stack == key || self.temporary(key) }
    pub(crate) fn temporary(&self, key: &str) -> bool { self.fields.iter().any(|f| f == key) }
    pub(crate) fn saved_stack(&self, receiver: &Value) -> Value {
        Value::Record(ACTIVE.into(), vec![receiver.clone()].into())
    }

    // An activation may temporarily install a fresh stack, then
    // restore the original reference. The synthetic pop below checks
    // the identity of that stack. Other scalar bindings still have
    // to compare equal to their incoming values at every normal exit.
    pub(crate) fn permits_rebinding(
        &self, m: &Machine, formal: &crate::projection_reads::Formal,
        key: &str, value: &Value, first_local: u64,
    ) -> bool {
        let receiver = formal.receiver();
        let Ok(object) = m.state.object(&receiver) else { return false };
        if !object.ivars.contains_key(ACTIVE) { return false; }
        if self.stack == key {
            return *value == self.saved_stack(&receiver) || matches!(value, Value::Local(id) if *id >= first_local
                && !m.state.escaped_arrays.contains(id) && !m.state.frozen.contains(id)
                && !m.state.runtime_arrays.contains_key(id)
                && m.state.heap.get(id).is_some_and(|o| o.class == "Array" && o.kind == "Array"
                    && o.site.is_empty() && o.ivars.is_empty() && o.data.is_empty()));
        }
        let immediate = |v: &Value| matches!(v, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Symbol(_));
        formal.root_field(key).is_some_and(immediate) && immediate(value)
    }

    pub(crate) fn check_write(&self, state: &crate::state::State, receiver: &Value, key: &str) -> Result<(), Failure> {
        if self.stack == key || self.temporary(key) && !state.object(receiver)?.ivars.contains_key(ACTIVE) {
            return Err("recursive call writes outside its private receiver frame".into());
        }
        Ok(())
    }

    pub(crate) fn check(&self, formal: &crate::projection_reads::Formal, state: &crate::state::State, receiver: &Value, key: &str) -> Result<(), Failure> {
        if self.stack == key {
            let slots = &state.object(receiver)?.ivars;
            if slots.get(key) != Some(&self.saved_stack(receiver))
                && !(slots.contains_key(ACTIVE) && matches!(slots.get(key), Some(Value::Local(_))))
            {
                return Err("recursive call observes an unknown saved stack".into());
            }
        }
        if self.temporary(key) && !state.object(receiver)?.ivars.contains_key(key) {
            // Only the save itself is synthetic. A real read before the
            // first assignment borrows the incoming value from the caller.
            formal.check(receiver, key, false)?;
            return Err("missing projected value of saved field".into());
        }
        Ok(())
    }
}

pub(crate) fn step(m: &mut Machine) -> Result<bool, Failure> {
    let Some((formal, projection)) = m.native_frame.as_ref().and_then(|f| f.projection.as_ref()) else { return Ok(false) };
    let Some(saved) = &projection.graph.saved else { return Ok(false) };
    let Some(frame) = m.stack.last() else { return Ok(false) };
    if !formal.is_root(&frame.receiver) { return Ok(false); }
    let nested = if frame.record.id != saved.record {
        let Some(inner) = saved.nested(m, frame) else { return Ok(false) };
        Some(inner)
    } else { None };
    let saved = nested.as_ref().unwrap_or(saved);
    let save = frame.pc == saved.save.0;
    if !save && frame.pc != saved.restore.0 { return Ok(false); }
    let (_, next, first) = if save { saved.save } else { saved.restore };
    let live = m.register_liveness(frame).ok_or("recursive field frame needs register liveness")?;
    let pop_result = nested.is_some() && !save;
    if live.at_join.get(next).is_none_or(|bits| bits.bits() > (first + usize::from(pop_result)) as u64) {
        return Err("saved field tuple escapes its activation".into());
    }
    // A call on a fresh local argument may be inlined inside the projected
    // method. Its caller's slots are real symbolic values, unlike the
    // unknown incoming slots of the outer projection. Keep those values
    // reachable (including mutable aliases) until the matching pop.
    let slots = &m.state.object(&frame.receiver)?.ivars;
    if slots.contains_key(ACTIVE) && slots.get(&saved.stack) != Some(&saved.saved_stack(&frame.receiver)) {
        // A nested pair on the newly installed Array is ordinary Ruby.
        // The activation owning the hidden suffix must restore it first.
        if !save && matches!(slots.get(ACTIVE), Some(Value::Sequence(top)) if top.first() == Some(&frame.frame)) {
            return Err("recursive receiver did not restore its saved stack".into());
        }
        return Ok(false);
    }
    // Iterator callbacks suspend their caller's execution stack. Match the
    // activation by its symbolic frame, independent of that stack's depth.
    let mut values = vec![frame.frame.clone()];
    let mut returned = None;
    if save {
        if let Some(Value::Sequence(prior)) = slots.get(ACTIVE) {
            if prior.first() == Some(&frame.frame) {
                return Err("duplicate receiver field save".into());
            }
            values.push(Value::Sequence(prior.clone()));
            for name in &saved.fields {
                values.push(slots.get(name).ok_or("nested save of unknown receiver field")?.clone());
            }
        }
        // A helper starts without a concrete parent frame. Its first
        // scalar push must borrow the actual field for the pop result.
        if nested.is_some() && values.len() == 1 {
            let field = &saved.fields[0];
            formal.check(&frame.receiver, field, false)?;
            values.push(Value::Nil);
            values.push(slots.get(field).ok_or("missing borrowed receiver field")?.clone());
        }
        m.state = m.state.update(&frame.receiver, |o| {
            o.ivars.insert(saved.stack.clone(), saved.saved_stack(&frame.receiver));
            o.ivars.insert(ACTIVE.into(), Value::Sequence(values.into()));
        })?;
    } else {
        let Some(Value::Sequence(top)) = slots.get(ACTIVE) else {
            return Err("missing receiver field frame".into());
        };
        if top.first() != Some(&frame.frame) || top.len() != 1 && top.len() != saved.fields.len() + 2 {
            return Err("unbalanced receiver field frame".into());
        }
        if pop_result {
            returned = Some(top.get(2).ok_or("missing inlined receiver field")?.clone());
        }
        m.state = m.state.update(&frame.receiver, |o| {
            if top.len() == 1 || top.get(1) == Some(&Value::Nil) {
                saved.restore(o, formal);
            } else {
                o.ivars.insert(ACTIVE.into(), top[1].clone());
                for (name, value) in saved.fields.iter().zip(&top[2..]) {
                    o.ivars.insert(name.clone(), value.clone());
                }
            }
        })?;
    }
    let frame = m.stack.last_mut().unwrap();
    if let Some(value) = returned { frame.registers[first] = value; }
    frame.pc = next;
    Ok(true)
}
