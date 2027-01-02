//! Lexical input to native recursion. Direct invocation is the only
//! permitted use of a closed-over Proc. The owning activation and the
//! Proc object identities therefore never become Wasm operands.
use super::{Allocation, Call, Kind, Machine, Value, request_environment as env};
use crate::{builtins::Failure, opcode::Opcode::*};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Environment {
    slot: usize,
    strict: bool,
    siblings: BTreeMap<usize, u64>,
    objects: BTreeSet<usize>,
    cells: BTreeMap<usize, env::Domain>,
}

pub(super) fn home(m: &Machine, call: &Call) -> Option<Value> {
    let Value::Block { frame, strict: false, .. } = &call.closure else { return None };
    let target = m.state.object(&Value::Local(*frame)).ok()?.ivars.get("return_home")?;
    (m.outer_homes.contains(target) || m.stack.iter().any(|f| &f.frame == target)).then(|| target.clone())
}

// Distinct from both an opaque write and the input to a nested iterator.
// A read before the first local match must not observe nil by default.
pub(super) fn incoming_match() -> Value {
    Value::Record(crate::regexp::BACKREF.into(), vec![Value::Nil].into())
}

// A recursively invoked block shares its lexical match with the caller.
// The native ABI has no MatchData result. Never reuse a pre-call capture
// past such an invocation, even on an exceptional exit.
pub(super) fn invalidate_match(m: &mut Machine, call: &Call) -> Result<(), Failure> {
    let Value::Block { frame, .. } = &call.closure else { return Ok(()) };
    let owner = m.state.object(&Value::Local(*frame))?.ivars.get("backref_owner")
        .ok_or("missing lexical match owner")?;
    m.state = m.state.write(owner, "backref", crate::loop_backref::unknown())?;
    Ok(())
}

// GETUPVAR is relative to the lexical depth of the block which reads it.
// A nested block can read its own parent's arguments without extending
// the environment needed by the outer call. Other free variables can
// only be shared if the caller can supply an ordered binding.
fn direct_reads(m: &Machine, rid: u64, strict: bool) -> Option<(BTreeSet<usize>, BTreeSet<usize>, BTreeSet<usize>)> {
    let mut cells = BTreeSet::new();
    let mut reads = BTreeSet::new();
    let mut writes = BTreeSet::new();
    let mut records = vec![(rid, 0i64)];
    let mut seen = BTreeSet::new();
    while let Some((id, depth)) = records.pop() {
        if !seen.insert(id) { return None; }
        let r = m.records.get(&id)?;
        if depth == 0 && (r.instructions.first()?.op != Enter || r.instructions.first()?.args.as_ref() != [1 << 18]) {
            return None;
        }
        for (pos, ins) in r.instructions.iter().enumerate() {
            match ins.op {
                GetUpvar | SetUpvar => {
                    let &[reg, index, level] = ins.args.as_ref() else { return None };
                    if level < depth { continue; }
                    if level != depth || index <= 0 { return None; }
                    if ins.op == SetUpvar {
                        writes.insert(index as usize);
                        cells.insert(index as usize);
                        continue;
                    }
                    let arg = r.instructions.get(pos + 1)?;
                    let invoke = r.instructions.get(pos + 2)?;
                    if reg < r.nlocals as i64 || arg.op != Move || arg.args.first() != Some(&(reg + 1)) || invoke.op != Send
                        || invoke.args.first() != Some(&reg) || invoke.args.get(2) != Some(&1)
                        || r.symbols.get(*invoke.args.get(1)? as usize)? != "call"
                    {
                        cells.insert(index as usize);
                    } else {
                        reads.insert(index as usize);
                    }
                }
                ReturnBlock if strict => return None,
                Break if strict && depth == 0 => {},
                // A local match can supply captures to a nested block.
                // Reads of an incoming match are checked by loop_backref.
                GetGlobal if r.symbols.get(*ins.args.get(1)? as usize)? == "$~" => {},
                BlockPush | Super | ArgumentArray | Break | GetGlobal | SetGlobal => return None,
                _ => {}
            }
        }
        records.extend(r.children.iter().map(|child| (*child, depth + 1)));
    }
    reads.is_disjoint(&cells).then_some((reads, cells, writes))
}

pub(super) fn capture(m: &Machine, call: &Call) -> Option<Environment> {
    let Value::Block { rid, frame, receiver, incoming, strict, .. } = &call.closure else { return None };
    if *rid != call.rid || **receiver != call.receiver || **incoming != Value::Nil
        || call.block != Value::Nil || call.entry.is_some() || call.args.len() != 1 || !call.keywords.is_empty()
        || !*strict && home(m, call).is_none()
    { return None; }
    let mut slot = None;
    let mut siblings = BTreeMap::new();
    let mut objects = BTreeSet::new();
    let (reads, values, writes) = direct_reads(m, *rid, *strict)?;
    let mut cells = BTreeMap::new();
    for index in values {
        let v = crate::capture::read(&m.state, *frame, 0, index).ok()?;
        // The binding does not change. Pass the actual RubyState object
        // as a hidden parameter so that writes to its fields stay visible.
        if !writes.contains(&index) && super::runtime_instance(m, &m.resolve(&v)).is_some() {
            objects.insert(index);
            continue;
        }
        let domain = if let Some((_, domain)) = env::shared(&v) {
            if domain != env::Domain::cursor() && domain != env::Domain::optional_scalar_array() { return None; }
            domain
        } else if crate::expr::types(&v) == Some(crate::expr::Types::INT) {
            env::Domain::cursor()
        } else {
            let candidate = env::Domain::optional_scalar_array();
            if candidate.union(env::Domain::of(m, &v)?) != candidate { return None; }
            candidate
        };
        cells.insert(index, domain);
    }
    for index in reads {
        let binding = crate::capture::read(&m.state, *frame, 0, index).ok()?;
        if binding == call.closure {
            if slot.replace(index).is_some() { return None; }
        } else {
            let Value::Block { rid, frame: source, receiver: owner, incoming, strict: true, .. } = binding else { return None };
            if source != *frame || &owner != receiver || *incoming != Value::Nil
                || !matches!(direct_reads(m, rid, true)?, (calls, c, _) if c.is_empty() && calls.iter().all(|other| *other == index))
            { return None; }
            siblings.insert(index, rid);
        }
    }
    Some(Environment { slot: slot?, strict: *strict, siblings, objects, cells })
}

impl Environment {
    pub(super) fn stores_arrays(&self) -> bool {
        self.cells.values().any(|d| d.types.contains(crate::expr::Types::ARRAY))
    }

    pub(super) fn relink(&mut self, links: &crate::load_hints::links::Links) -> Result<(), &'static str> {
        for target in self.siblings.values_mut() { *target = links.current(*target)?; }
        Ok(())
    }

    // Nested invocations forward the same ordered binding. The outer
    // invocation writes it back before dispatching any exit.
    pub(super) fn arguments(&self, m: &Machine, call: &Call, kinds: &mut Vec<Kind>,
        args: &mut Vec<Value>, allocations: &mut Vec<Allocation>) -> Result<Vec<(u64, usize, Value, env::Domain)>, Failure> {
        let Value::Block { frame, .. } = &call.closure else { return Err("missing capture home".into()) };
        let mut reload = Vec::new();
        for &slot in &self.objects {
            let value = m.resolve(&crate::capture::read(&m.state, *frame, 0, slot)?);
            kinds.push(super::runtime_instance(m, &value).ok_or("missing captured object layout")?);
            args.push(value);
        }
        for (&slot, &domain) in &self.cells {
            let v = crate::capture::read(&m.state, *frame, 0, slot)?;
            let pointer = if let Some((pointer, _)) = env::shared(&v) {
                pointer.clone()
            } else {
                let (cell, allocation) = env::prepare_cell(m, &v, Value::Bool(true), domain);
                let pointer = env::shared(&cell).ok_or("invalid captured cell")?.0.clone();
                allocations.push(allocation);
                reload.push((*frame, slot, pointer.clone(), domain));
                pointer
            };
            kinds.push(domain.kind());
            args.push(pointer);
        }
        Ok(reload)
    }

    pub(super) fn bind(&self, child: &mut Machine, rid: u64, receiver: &Value, args: &mut Vec<Value>) -> Result<Value, Failure> {
        let size = self.siblings.keys().chain(self.objects.iter()).chain(self.cells.keys()).copied().max().unwrap_or(0).max(self.slot) + 1;
        let (parent, mut state) = child.state.allocate("Frame", "Frame", indexmap::IndexMap::from([
            ("parent".into(), Value::Nil), ("backref".into(), incoming_match()),
        ]), vec![Value::Nil; size]);
        let frame = parent.local()?;
        state = state.update_ivars(&parent, [("return_home", parent.clone()), ("backref_owner", parent.clone())])?;
        let block = |rid, strict| Value::Block {
            rid, receiver: Box::new(receiver.clone()), frame,
            incoming: Box::new(Value::Nil), strict, copy: None,
        };
        let closure = block(rid, self.strict);
        state.write_frame_slot(&parent, self.slot, closure.clone())?;
        for (&slot, &rid) in &self.siblings {
            state.write_frame_slot(&parent, slot, block(rid, true))?;
        }
        let split = args.len().checked_sub(self.cells.len()).ok_or("missing capture operands")?;
        for ((&slot, &domain), pointer) in self.cells.iter().zip(args.drain(split..)) {
            state.write_frame_slot(&parent, slot, env::cell(pointer, domain))?;
        }
        let split = args.len().checked_sub(self.objects.len()).ok_or("missing captured objects")?;
        for (&slot, object) in self.objects.iter().zip(args.drain(split..)) {
            state.write_frame_slot(&parent, slot, object)?;
        }
        if !self.strict { child.outer_homes.push(parent); }
        child.state = state;
        Ok(closure)
    }
}
