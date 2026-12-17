//! Prove that a read-only traversal reaches only empty Array#each calls.
use crate::{
    builtins::Failure,
    dynamic::{self, verify},
    ivar_getter,
    machine::{Call, Machine},
    opcode::Opcode::*,
    value::Value,
};

/// Both arms can be discarded when the traversal has no effects and the
/// result and argument registers are dead at the join.
pub(crate) fn join_dead_call(m: &mut Machine, stop: Option<usize>) -> Result<(bool, u64), Failure> {
    let Some(frame) = m.stack.last() else { return Ok((false, 0)) };
    let pc = frame.pc;
    let join = pc + 5;
    if !frame.flow.valid || stop.is_some_and(|stop| stop <= join) {
        return Ok((false, 0));
    }
    let Some(rows) = frame.record.instructions.get(pc..join) else { return Ok((false, 0)) };
    let [condition, skip, jump, symbol, send] = rows else { unreachable!() };
    let (LoadNil, [skipped], LoadSymbol, [argument, kind], SendSelf, [destination, selector, 1]) =
        (&skip.op, skip.args.as_ref(), &symbol.op, symbol.args.as_ref(), &send.op, send.args.as_ref())
    else {
        return Ok((false, 0));
    };
    let symbols = &frame.record.symbols;
    if !matches!(condition.op, JumpNot | JumpIf) || jump.op != Jump || skipped != destination
        || destination.checked_add(1) != Some(*argument)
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
    let (Some(name), Some(key)) = (symbols.get(*selector as usize), symbols.get(*kind as usize))
        else { return Ok((false, 0)) };
    let receiver = frame.receiver.clone();
    let Ok(owner) = m.world.owner(&receiver, &m.state) else { return Ok((false, 0)) };
    let Ok(Some((rid, closure, entry))) = m.world.lookup(&owner, name, true, true, false, None)
        else { return Ok((false, 0)) };
    if !closure.is_null() { return Ok((false, 0)); }
    let call = Call {
        rid, receiver, args: vec![Value::Symbol(key.as_str().into())], closure: Value::Nil,
        block: Value::Nil, entry: Some(entry), keywords: vec![], destination: *destination as usize,
    };
    if result(m, &call).is_none() { return Ok((false, 1)); }
    m.begin_instruction()?;
    m.stack.last_mut().unwrap().pc = join;
    Ok((true, 1))
}

pub(crate) fn result(m: &mut Machine, call: &Call) -> Option<Value> {
    if m.native_frame.is_some() || m.array_callback_depth != 0 || m.contracts.is_none()
        || call.closure != Value::Nil || !call.keywords.is_empty() || call.entry.is_none()
        || !matches!(call.block, Value::Nil | Value::Block { .. })
        || m.world.request_dispatch_changed || m.world.request_constants_changed
        || !m.world.dispatch_unchanged()
    {
        return None;
    }
    let record = m.records.get(&call.rid)?;
    if record.children.is_empty() || record.instructions.len() > 64 || record.nregs > 64
        || !record.symbols.iter().any(|name| name == "each")
    {
        return None;
    }
    let value = walk(m, call, 0, &mut 1024)?;
    m.pure_summaries.borrow_mut().iteration_hits += 1;
    Some(value)
}

// Use ordinary argument binding, reader dispatch and saved Hash facts on the
// current path. The only block creation we consume is immediately followed by
// a proven empty iteration. A recursive call must resolve to this same body.
fn walk(m: &mut Machine, call: &Call, depth: usize, budget: &mut usize) -> Option<Value> {
    if depth >= 64 { return None; }
    let record = m.records.get(&call.rid)?.clone();
    let flow = m.flow_for(&record);
    let prefix = crate::call_prefix::applicable(m, call, &record, &flow)?;
    if prefix.rest_from.is_some() { return None; }
    let mut regs = vec![Value::Nil; record.nregs];
    regs[0] = call.receiver.clone();
    prefix.initialize(&mut regs, call, &Value::Nil, &record);
    let symbol = |idx: i64| record.symbols.get(idx as usize).map(String::as_str);
    let row = |pc: usize| {
        let ins = record.instructions.get(pc)?;
        (ins.aot_jump_target.is_none() && ins.core_operation.is_none() && ins.core_fixed.is_none())
            .then_some((&ins.op, ins.args.as_ref()))
    };
    let mut pc = prefix.next;

    loop {
        *budget = budget.checked_sub(1)?;
        let (op, args) = row(pc)?;
        let (&a, rest) = args.split_first()?;
        let dst = a as usize;
        let get = |i: usize| regs.get(i).map(|v| m.resolve(v));
        let value = match (op, rest) {
            (Jump, []) => { pc = flow.targets[pc]?; continue; }
            (JumpIf | JumpNot, [_]) => {
                pc = if get(dst)?.truth_known()? == (*op == JumpIf) { flow.targets[pc]? } else { pc + 1 };
                continue;
            }
            (Move, [src]) => get(*src as usize)?,
            (LoadSymbol, [index]) => Value::Symbol(symbol(*index)?.into()),
            (GetIvar, [index]) => m.read_ivar(&call.receiver, symbol(*index)?).ok()?,
            (SendZero | SendSelfZero, [index]) => {
                let implicit = *op == SendSelfZero;
                let receiver = if implicit { call.receiver.clone() } else { get(dst)? };
                let name = symbol(*index)?;
                if name == "superclass" && matches!(receiver, Value::Class(_)) {
                    dynamic::send(m, &receiver, name, &[], implicit).ok()??
                } else {
                    let owner = m.world.owner(&receiver, &m.state).ok()?;
                    let (id, closure, entry) = m.world.lookup(&owner, name, implicit, true, false, None).ok()??;
                    if !closure.is_null() || m.world.snapshot["core_methods"][entry].as_u64() == Some(id)
                        || !matches!(m.ivar_readers.get(&id), Some(ivar_getter::Reader::Instance(_) | ivar_getter::Reader::ClassForward(_)))
                    { return None; }
                    ivar_getter::read(m, id, &receiver).ok()??
                }
            }
            (Send, [index, 1]) => {
                let receiver = get(dst)?;
                let key = get(dst.checked_add(1)?)?;
                match symbol(*index)? {
                    "[]" => m.saved_hash_lookup(&receiver, &key, false).ok()??,
                    "respond_to?" if matches!(key, Value::Symbol(_))
                        && matches!(receiver, Value::Class(_) | Value::Nil) => {
                        let owner = m.world.owner(&receiver, &m.state).ok()?;
                        verify(m, &owner, "respond_to?", false).ok()?;
                        crate::reflection::static_response(m, &owner, &[key]).ok()?
                    }
                    _ => return None,
                }
            }
            (SendSelf | SendSelfBlock, [index, n]) if (0..15).contains(n) => {
                let start = dst.checked_add(1)?;
                let end = start.checked_add(*n as usize)?;
                let args = regs.get(start..end)?.to_vec();
                let block = if *op == SendSelfBlock { get(end)? } else { Value::Nil };
                if !matches!(block, Value::Nil | Value::Block { .. }) { return None; }
                let owner = m.world.owner(&call.receiver, &m.state).ok()?;
                let (rid, closure, entry) = m.world.lookup(&owner, symbol(*index)?, true, true, false, None).ok()??;
                if rid != call.rid || !closure.is_null() { return None; }
                walk(m, &Call { args, block, entry: Some(entry), ..call.clone() }, depth + 1, budget)?
            }
            (Block, [child]) => {
                let (SendBlock, [base, index, 0]) = row(pc + 1)? else { return None };
                if base.checked_add(1)? != a || symbol(*index)? != "each"
                    || !m.records.contains_key(record.children.get(*child as usize)?)
                { return None; }
                let list = get(*base as usize)?;
                let Value::Saved(id) = list else { return None };
                let object = m.world.objects.get(&id)?;
                if m.state.forbidden_saved_reads.contains(&list) || object["kind"] != "Array"
                    || !object["singleton_class"].is_null()
                    || object.get("class").is_some_and(|class| class != "Array")
                    || !object["elements"].as_array()?.is_empty()
                { return None; }
                for (owner, selector, implicit) in [
                    ("Array", "each", false), ("Array", "block_given?", true),
                    ("Array", "length", true), ("Integer", "<", false),
                ] { verify(m, owner, selector, implicit).ok()?; }

                pc += 2;
                // The temporary block cannot escape. Only a dead temporary
                // may be discarded here.
                let (Return, [ret]) = row(pc)? else { return None };
                if ret != base { return None; }
                return Some(list);
            }
            _ => return None,
        };
        if dst == 0 { return None; }
        *regs.get_mut(dst)? = value;
        pc += 1;
    }
}
