//! Seed the input contracts of nested, initialized request delegates together.
use crate::{flow::Record, machine::{Call, Machine}, opcode::Opcode::*, request_environment::Keys, value::Value};
use std::{collections::HashSet, rc::Rc};

#[derive(Debug)]
pub(crate) struct Summary {
    member: String,
    method: String,
    key: Rc<str>,
    pub(crate) small_edit: bool,
}

pub(crate) fn decode(record: &Record) -> Option<Summary> {
    // One required argument, an unconditional delegate call, then a literal
    // lookup on that same argument. Stop before any alternate control flow.
    let [enter, ivar, arg, send, rest @ ..] = record.instructions.as_slice() else { return None };
    let [receiver, member] = ivar.args.as_ref() else { return None };
    let [target, method, 1] = send.args.as_ref() else { return None };
    if enter.op != Enter || enter.args.as_ref() != [1 << 18] || !record.catch_handlers.is_empty()
        || ivar.op != GetIvar || *receiver < 2 || arg.op != Move
        || arg.args.as_ref() != [receiver.checked_add(1)?, 1] || send.op != Send || target != receiver {
        return None;
    }
    for (i, ins) in rest.iter().enumerate() {
        let [dst, src] = ins.args.as_ref() else { return None };
        if ins.op != Move || *dst < 2 { return None; }
        if *src != 1 { continue; }
        let literal = rest.get(i + 1)?;
        let index = rest.get(i + 2)?;
        let [slot, pool] = literal.args.as_ref() else { return None };
        if literal.op != StringLiteral || *slot != dst.checked_add(1)? { return None; }
        match (&index.op, index.args.as_ref()) {
            (GetIndex, [base]) if base == dst => (),
            (Send, [base, selector, 1]) if base == dst && record.symbols.get(*selector as usize)? == "[]" => (),
            _ => return None,
        }
        let encoded = record.pool.get(*pool as usize)?["bytes"].as_str()?;
        if encoded.len() > 256 { return None; }
        let key = String::from_utf8(crate::value::unhex(encoded).ok()?).ok()?;
        // Exclude the Rack resources that have their own input contracts.
        if !crate::request_environment::field_name(&key) { return None; }
        return Some(Summary {
            member: record.symbols.get(*member as usize)?.clone(),
            method: record.symbols.get(*method as usize)?.clone(),
            key: key.into(),
            small_edit: small_edit(record),
        });
    }
    None
}

/// At most one small response modifier is inlined into another. A native
/// boundary below the pair keeps independent request conditions from multiplying.
fn small_edit(record: &Record) -> bool {
    if record.instructions.len() > 32 { return false; }
    let mut branches = 0;
    let mut writes = 0;
    for ins in &record.instructions[4..] {
        match (&ins.op, ins.args.as_ref()) {
            (Send, [_, selector, n]) => match (record.symbols.get(*selector as usize).map(String::as_str), n) {
                (Some("[]="), 2) => writes += 1,
                (Some("[]" | "==" | "eql?"), 1) => (),
                _ => return false,
            },
            (SetIndex, _) => writes += 1,
            (JumpIf | JumpNot | JumpNil, [_, offset]) if *offset >= 0 => branches += 1,
            (Move | StringLiteral | LoadSymbol | LoadI0 | LoadI1 | LoadTrue | LoadFalse | LoadNil |
                GetIndex | GetIndexZero | Equal | Return, _) => (),
            _ => return false,
        }
    }
    branches == 1 && writes == 1
}

pub(crate) fn seed(m: &mut Machine, call: &Call) {
    if m.projection_capture.is_some() { return; }
    let mut record = call.rid;
    let mut receiver = call.receiver.clone();
    let mut layers = Vec::new();
    let mut seen = HashSet::new();
    while seen.insert((receiver.clone(), record)) {
        let Some(summary) = m.records.get(&record).and_then(|r| m.world.delegate_reads(r)) else { break };
        layers.push((record, summary.key.clone()));
        let Value::Saved(_) = receiver else { break };
        let Ok(next) = m.ivar_binding(&receiver, &summary.member) else { break };
        if !matches!(next, Value::Saved(_)) { break; }
        let Ok(owner) = m.world.owner(&next, &m.state) else { break };
        let Ok(Some((rid, closure, _))) = m.world.lookup(&owner, &summary.method, false, false, false, None) else { break };
        if !closure.is_null() { break; }
        receiver = next;
        record = rid;
    }
    // Only hints about possible reads. The normal interpreter still proves
    // dispatch, writes, aliases and exceptional exits against the actual caller.
    let mut keys = Keys::new();
    let mut admission = m.native_admission.borrow_mut();
    for (record, key) in layers.into_iter().rev() {
        keys.insert(key, (false, None));
        admission.expand_environment(record, &keys);
    }
}
