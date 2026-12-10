//! Elide a filter walk only when each inherited list is still empty.
use crate::{
    builtins::Failure,
    dynamic::{self, verify},
    flow::Flow,
    ivar_getter,
    machine::{Call, Machine},
    opcode::Opcode::*,
    value::Value,
};

/// Skip the two arms of Sinatra's conditional after-filter when their only
/// observable difference would be a filter walk that has been proved empty.
pub(crate) fn join_after(m: &mut Machine, stop: Option<usize>) -> Result<(bool, u64), Failure> {
    let Some(frame) = m.stack.last() else { return Ok((false, 0)) };
    if frame.entry.as_deref() != Some("Sinatra::Base#dispatch!") {
        return Ok((false, 0));
    }
    let pc = frame.pc;
    let join = pc + 5;
    if !frame.flow.valid || stop.is_some_and(|stop| stop <= join) {
        return Ok((false, 0));
    }
    let Some(rows) = frame.record.instructions.get(pc..join) else { return Ok((false, 0)) };
    let [condition, skip, jump, symbol, send] = rows else { unreachable!() };
    let (LoadNil, [result], LoadSymbol, [argument, kind], SendSelf, [destination, selector, 1]) =
        (&skip.op, skip.args.as_ref(), &symbol.op, symbol.args.as_ref(), &send.op, send.args.as_ref())
    else {
        return Ok((false, 0));
    };
    let symbols = &frame.record.symbols;
    if condition.op != JumpNot || jump.op != Jump || result != destination
        || destination.checked_add(1) != Some(*argument)
        || symbols.get(*kind as usize).map(String::as_str) != Some("after")
        || symbols.get(*selector as usize).map(String::as_str) != Some("filter!")
        || rows.iter().any(|ins| ins.aot_jump_target.is_some()
            || ins.core_fixed.is_some() || ins.core_operation.is_some())
        || frame.flow.targets[pc] != Some(pc + 3) || frame.flow.targets[pc + 2] != Some(join)
        || frame.flow.protection[pc..join].iter().any(|handlers| *handlers != frame.flow.protection[pc])
    {
        return Ok((false, 0));
    }
    let Some(live) = m.register_liveness(frame).and_then(|live| live.before.get(join).cloned()) else {
        return Ok((false, 0));
    };
    if live.bit(*destination as u64) || live.bit(*argument as u64) {
        return Ok((false, 0));
    }
    let mut probe = m.clone();
    let receiver = frame.receiver.clone();
    let owner = m.world.owner(&receiver, &m.state)?;
    let Some(rid) = reader(&mut probe, &owner, "filter!", true) else { return Ok((false, 0)) };
    let call = Call {
        rid, receiver, args: vec![Value::Symbol("after".into())], closure: Value::Nil,
        block: Value::Nil, entry: Some("Sinatra::Base#filter!".into()), keywords: vec![],
        destination: *destination as usize,
    };
    if empty(&mut probe, &call).is_none() {
        return Ok((false, 1));
    }
    m.begin_instruction()?;
    m.stack.last_mut().unwrap().pc = join;
    Ok((true, 1))
}

pub(crate) fn empty(m: &mut Machine, call: &Call) -> Option<Value> {
    if !m.rack_resources || m.native_frame.is_some() || m.array_callback_depth != 0
        || m.contracts.is_none() || call.closure != Value::Nil || !call.keywords.is_empty()
        || !matches!(call.block, Value::Nil | Value::Block { .. })
    {
        return None;
    }
    let (kind, settings) = match call.args.as_slice() {
        [kind @ Value::Symbol(_)] => (kind, None),
        [kind @ Value::Symbol(_), settings @ Value::Class(_)] => (kind, Some(settings.clone())),
        _ => return None,
    };
    let record = m.records.get(&call.rid)?;
    let ops = [
        (Enter, &[270337][..]), (Jump, &[3]), (Jump, &[6]), (SendSelfZero, &[5, 0]),
        (Move, &[2, 5]), (Move, &[4, 3]), (Move, &[5, 2]), (SendZero, &[5, 1]),
        (LoadSymbol, &[6, 2]), (Send, &[5, 3, 1]), (JumpNot, &[5, 16]),
        (Move, &[6, 1]), (Move, &[7, 2]), (SendZero, &[7, 1]), (Move, &[8, 4]),
        (SendSelfBlock, &[5, 4, 2]), (Move, &[5, 2]), (SendZero, &[5, 2]),
        (Move, &[6, 1]), (Send, &[5, 5, 1]), (Block, &[6, 0]), (SendBlock, &[5, 6, 0]),
        (Return, &[5]),
    ];
    if record.nregs < 9 || !record.catch_handlers.is_empty() || record.children.len() != 1
        || record.symbols != ["settings", "superclass", "filters", "respond_to?", "filter!", "[]", "each"]
        || record.instructions.len() != ops.len()
        || !record.instructions.iter().zip(ops).all(|(ins, (op, args))| {
            ins.op == op && ins.args.as_ref() == args && ins.aot_jump_target.is_none()
                && ins.core_fixed.is_none() && ins.core_operation.is_none()
        })
    {
        return None;
    }
    let flow = Flow::decode(record);
    if !flow.valid || flow.targets[1] != Some(3) || flow.targets[2] != Some(5)
        || flow.targets[10] != Some(16)
    {
        return None;
    }
    for (owner, selector, implicit) in [
        ("Array", "each", false), ("Array", "block_given?", true),
        ("Array", "length", true), ("Integer", "<", false),
    ] {
        verify(m, owner, selector, implicit).ok()?;
    }
    let owner = m.world.owner(&call.receiver, &m.state).ok()?;
    let mut settings = match settings {
        Some(settings) => settings,
        None => {
            let rid = reader(m, &owner, "settings", true)?;
            ivar_getter::read(m, rid, &call.receiver).ok()??
        }
    };
    let mut result = None;
    let filters = Value::Symbol("filters".into());
    for _ in 0..64 {
        let Value::Class(_) = &settings else { return None };
        let class = m.world.owner(&settings, &m.state).ok()?;
        let rid = reader(m, &class, "filters", false)?;
        let table = ivar_getter::read(m, rid, &settings).ok()??;
        let list = m.saved_hash_lookup(&table, kind, false).ok()??;
        let list = m.resolve(&list);
        let Value::Saved(id) = &list else { return None };
        let object = m.world.objects.get(id)?;
        if m.state.forbidden_saved_reads.contains(&list)
            || object["kind"] != "Array" || !object["singleton_class"].is_null()
            || object.get("class").is_some_and(|class| class != "Array")
            || !object["elements"].as_array()?.is_empty()
        {
            return None;
        }
        // The outer call returns its own list after walking its parents.
        result.get_or_insert(list);
        let parent = dynamic::send(m, &settings, "superclass", &[], false).ok()??;
        let parent_class = m.world.owner(&parent, &m.state).ok()?;
        verify(m, &parent_class, "respond_to?", false).ok()?;
        match crate::reflection::static_response(m, &parent_class, std::slice::from_ref(&filters)).ok()? {
            Value::Bool(false) => return result,
            Value::Bool(true) if reader(m, &owner, "filter!", true) == Some(call.rid) => {
                settings = parent;
            }
            _ => return None,
        }
    }
    None
}

fn reader(m: &mut Machine, owner: &str, selector: &str, implicit: bool) -> Option<u64> {
    let (rid, closure, _) = m.world.lookup(owner, selector, implicit, true, false, None).ok()??;
    closure.is_null().then_some(rid)
}
