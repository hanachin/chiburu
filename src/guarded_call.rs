//! Share the false continuation of `condition && predicate(*tuple)`.
//! The tuple is private. Probe its callee using the actual argument values
//! and admit only effect-free Boolean results.
use crate::{
    expr::{self, Types},
    machine::{Call, Completion, Machine, Step},
    opcode::Opcode::*,
    value::Value,
};

pub(crate) struct Guard {
    pub(crate) test: Value,
    pub(crate) predicate: Value,
    pub(crate) fallthrough: usize,
    pub(crate) taken: usize,
}

pub(crate) fn splat(m: &mut Machine, condition: &Value, stop: Option<usize>) -> Option<Guard> {
    let frame = m.stack.last()?;
    let pc = frame.pc;
    let fallthrough = pc + 6;
    let rows = frame.record.instructions.get(pc..fallthrough)?;
    let [guard, init, copy, concat, call, jump] = rows else { return None };
    let (JumpNot, [base, _]) = (&guard.op, guard.args.as_ref()) else { return None };
    let (Move, [temp, source]) = (&copy.op, copy.args.as_ref()) else { return None };
    let (SendSelf, [dest, selector, 15]) = (&call.op, call.args.as_ref()) else { return None };
    let (JumpIf, [result, _]) = (&jump.op, jump.args.as_ref()) else { return None };
    let taken = frame.flow.targets[pc + 5]?;
    let packed = base.checked_add(1)?;
    if !m.rack_resources || m.array_callback_depth != 0 || m.contracts.is_none()
        || m.world.request_dispatch_changed || !frame.flow.valid || !frame.record.catch_handlers.is_empty()
        || *base <= 0 || base != dest || base != result || *source == packed || packed.checked_add(1)? != *temp
        || init.op != LoadNil || init.args.as_ref() != [packed]
        || concat.op != ArrayConcat || concat.args.as_ref() != [packed]
        || frame.flow.targets[pc] != Some(pc + 5) || taken <= fallthrough
        || stop.is_some_and(|stop| stop <= taken)
        || rows.iter().any(|row| row.core_fixed.is_some() || row.core_operation.is_some()
            || row.aot_jump_target.is_some())
    { return None; }
    let live = m.register_liveness(frame)?;
    for exit in [fallthrough, taken] {
        let mask = live.before.get(exit)?;
        if (*base..=*temp).any(|i| mask.bit(i as u64)) { return None; }
    }
    let array = m.resolve(frame.registers.get(*source as usize)?);
    let id = array.local().ok()?;
    let tuple = m.state.object(&array).ok()?;
    if tuple.class != "Array" || tuple.kind != "Array" || !tuple.site.is_empty()
        || tuple.data.len() > 14 || m.state.runtime_arrays.contains_key(&id)
        || m.state.escaped_arrays.contains(&id)
    { return None; }
    let receiver = m.resolve(&frame.receiver);
    let owner = m.world.owner(&receiver, &m.state).ok()?;
    let name = frame.record.symbols.get(*selector as usize)?;
    let mut probe = m.clone();
    let (rid, closure, entry) = probe.world.lookup(&owner, name, true, true, false, None).ok()??;
    let record = m.records.get(&rid)?;
    let args = tuple.data.iter().map(|value| m.resolve(value)).collect::<Vec<_>>();
    if !closure.is_null() || !record.children.is_empty() || !record.catch_handlers.is_empty()
        || record.instructions.len() > 32 || record.instructions.first()?.op != Enter
        || record.instructions[0].args.as_ref() != [(args.len() as i64) << 18]
        || m.world.snapshot["core_methods"][&entry].as_u64() == Some(rid)
    { return None; }
    probe.enter(Call {
        rid, receiver, args, closure: Value::Nil, block: Value::Nil, entry: Some(entry),
        keywords: vec![], destination: *dest as usize,
    }).ok()?;
    let predicate = boolean_result(&mut probe, &mut 64)?;
    let test = match predicate {
        Value::Bool(true) => condition.clone(),
        Value::Bool(false) => Value::Bool(false),
        _ => m.expressions.borrow_mut().select(condition.clone(), predicate.clone(), Value::Bool(false)).ok()?,
    };
    m.world = probe.world;
    m.contracts = probe.contracts;
    m.pure_summaries.borrow_mut().guard_hits += 1;
    Some(Guard { test, predicate, fallthrough, taken })
}

fn boolean_result(m: &mut Machine, fuel: &mut usize) -> Option<Value> {
    loop {
        *fuel = fuel.checked_sub(1)?;
        let frame = m.stack.last()?;
        let ins = frame.record.instructions.get(frame.pc)?;
        if ins.aot_jump_target.is_some() || ins.core_fixed.is_some() || ins.core_operation.is_some() {
            return None;
        }
        match (&ins.op, ins.args.as_ref()) {
            (Enter | Move | LoadSymbol | LoadTrue | LoadFalse | LoadI8 | LoadIM1 | LoadINeg
                | LoadI0 | LoadI1 | LoadI2 | LoadI3 | LoadI4 | LoadI5 | LoadI6 | LoadI7, _) => {}
            (Send, [dest, method, 1]) => {
                let name = frame.record.symbols.get(*method as usize)?;
                let receiver = m.resolve(frame.registers.get(*dest as usize)?);
                let argument = m.resolve(frame.registers.get(dest.checked_add(1)? as usize)?);
                if name == "respond_to?" && matches!(argument, Value::Symbol(_)) {
                    let destination = *dest as usize;
                    let result = responds(m, &receiver, &argument)?;
                    let frame = m.stack.last_mut()?;
                    frame.registers[destination] = Value::Bool(result);
                    frame.pc += 1;
                    continue;
                }
                if name != "==" || argument.small().is_err() { return None; }
                let destination = *dest as usize;
                // An intrinsic call advances the frame. A disjoint type
                // comparison folds without calling it. Resume at the same
                // successor in both cases.
                let next = frame.pc + 1;
                let result = integer_equal(m, receiver, argument, destination)?;
                let frame = m.stack.last_mut()?;
                frame.registers[destination] = result;
                frame.pc = next;
                continue;
            }
            (JumpNot | JumpIf, [slot, _]) => {
                let condition = m.resolve(frame.registers.get(*slot as usize)?);
                if condition.truth_known().is_none() {
                    if expr::types(&condition) != Some(Types::BOOL) { return None; }
                    let pc = frame.pc;
                    let target = frame.flow.targets[pc]?;
                    if target <= pc { return None; }
                    let (yes, no) = if ins.op == JumpIf { (target, pc + 1) } else { (pc + 1, target) };
                    let mut other = m.clone();
                    m.stack.last_mut()?.pc = yes;
                    let positive = boolean_result(m, fuel)?;
                    other.stack.last_mut()?.pc = no;
                    other.world = m.world.clone();
                    other.contracts = m.contracts.clone();
                    let negative = boolean_result(&mut other, fuel)?;
                    m.world = other.world;
                    m.contracts = other.contracts;
                    return m.expressions.borrow_mut().select(condition, positive, negative).ok();
                }
            }
            (Return, [slot]) => {
                let result = m.resolve(frame.registers.get(*slot as usize)?);
                return (expr::types(&result) == Some(Types::BOOL)).then_some(result);
            }
            _ => return None,
        }
        if !matches!(m.step().ok()?, Step::Continue) { return None; }
    }
}

fn responds(m: &mut Machine, receiver: &Value, name: &Value) -> Option<bool> {
    let check = |m: &mut Machine, owner: &str| {
        crate::dynamic::verify(m, owner, "respond_to?", false).ok()?;
        crate::reflection::static_response(m, owner, std::slice::from_ref(name)).ok()?.truth_known()
    };
    if let Value::Dynamic { types, .. } = receiver {
        let mut result = None;
        for (domain, _, class) in m.world.runtime_classes.clone().iter() {
            if types.contains(domain) {
                let has = check(m, class)?;
                if result.is_some_and(|old| old != has) { return None; }
                result = Some(has);
            }
        }
        result
    } else {
        let class = m.world.owner(receiver, &m.state).ok()?;
        check(m, &class)
    }
}

// A call that raises before observing its block has no normal successor.
// This is usable only at a direct Rack boundary with no intervening handlers.
pub(crate) fn uncaught_raise(m: &mut Machine, start: usize) -> bool {
    if !m.world.dispatch_unchanged() || !crate::rack_response::uncaught_error(m) { return false; }
    let mut probe = m.clone();
    if raises_before_yield(&mut probe, start).is_none() { return false; }
    m.world = probe.world;
    m.contracts = probe.contracts;
    true
}

fn raises_before_yield(m: &mut Machine, start: usize) -> Option<()> {
    let frame = m.stack.last_mut()?;
    frame.pc = start;
    let [block, send] = frame.record.instructions.get(start..start + 2)? else { return None };
    let (SendSelfBlock, [dest, _, 0]) = (&send.op, send.args.as_ref()) else { return None };
    if block.op != Block || block.args.first() != dest.checked_add(1).as_ref()
        || !matches!(m.step().ok()?, Step::Continue)
    { return None; }
    let Step::Call(call) = m.step().ok()? else { return None };
    let record = m.records.get(&call.rid)?;
    if !record.catch_handlers.is_empty() || !record.children.is_empty() || call.closure != Value::Nil
        || !matches!(call.block, Value::Block { .. }) { return None; }
    m.enter(call).ok()?;
    for _ in 0..24 {
        let frame = m.stack.last()?;
        let row = frame.record.instructions.get(frame.pc)?;
        match (&row.op, row.args.as_ref()) {
            (Enter | Move | StringLiteral | GetConstant | JumpIf | JumpNot | Jump, _) => {}
            (SendSelf, [_, index, 2]) => {
                let selector = frame.record.symbols.get(*index as usize)?;
                if selector != "raise" && !selector.starts_with("__chiburu_defined_const_") { return None; }
            }
            _ => return None,
        }
        match m.step().ok()? {
            Step::Continue if m.effects.is_empty() => {}
            Step::Complete(Completion::Raise(Value::Error { .. })) if m.effects.is_empty() => return Some(()),
            _ => return None,
        }
    }
    None
}

fn integer_equal(m: &mut Machine, value: Value, integer: Value, destination: usize) -> Option<Value> {
    if let Some(types) = expr::types(&value) {
        let scalar = Types::NIL.union(Types::BOOL).union(Types::INT).union(Types::BYTES);
        if types == Types(0) || !types.subset(scalar) {
            return None;
        }
        for (domain, _, class) in m.world.runtime_classes.clone().iter() {
            if types.contains(domain) {
                crate::dynamic::verify(m, class, "==", false).ok()?;
            }
        }
        if !types.contains(Types::INT) {
            return Some(Value::Bool(false));
        }
    }
    // Use the ordinary comparison on a probe, including deferred Integers.
    // Any call with a continuation, effect or new state stays in the source.
    m.flush().ok()?;
    let before = m.state.clone();
    let pending_effects = m.effects.len();
    let step = m.call(value, "==", vec![integer], Value::Nil, false, vec![], destination).ok()?;
    if !matches!(step, Step::Continue) || m.state != before || m.effects.len() != pending_effects {
        return None;
    }
    let result = m.stack.last()?.registers.get(destination)?.clone();
    (expr::types(&result) == Some(Types::BOOL)).then_some(result)
}
