//! Join a conditional replacement of a local Array element with a fresh
//! empty Array. Preserve the original reference on the untouched edge.
//! The guard may include statically decidable protocol checks. Any hook,
//! observable intermediate register, or unrepresented mutation needs a fork.
use super::{decode, Input, Operation};
use crate::{
    expr::{self, Expr, Types}, machine::Machine, opcode::Opcode::*,
    runtime_hashes::Allocation, value::Value,
};
use num_traits::ToPrimitive;

pub(crate) struct Replacement {
    pub(crate) allocations: Vec<Allocation>,
    pub(crate) event: u32,
    pub(crate) selected: Value,
}

fn responds(m: &mut Machine, value: &Value, symbol: &Value) -> Option<Value> {
    if !matches!(symbol, Value::Symbol(_)) { return None; }
    let args = std::slice::from_ref(symbol);
    if let Some(found) = crate::reflection::union_response(m, value, args, false) {
        return matches!(found, Value::Bool(_)).then_some(found);
    }
    let owner = m.world.owner(value, &m.state).ok()?;
    if !matches!(owner.as_str(), "Array" | "String" | "NilClass")
        || !crate::exception_union::intrinsic(m, &owner, "respond_to?", false).ok()?
    {
        return None;
    }
    crate::dynamic::verify(m, &owner, "respond_to?", false).ok()?;
    crate::reflection::static_response(m, &owner, args).ok()
}

pub(crate) fn join(m: &mut Machine, test: &Value, stop: Option<usize>) -> Option<Replacement> {
    let frame = m.stack.last()?;
    let start = frame.pc;
    let end = frame.flow.targets[start]?;
    if end < start + 5 || end > start + 32 || stop.is_some_and(|stop| stop <= end)
        || !frame.flow.valid || frame.fresh_split.is_some() || !frame.exception_contexts.is_empty()
        || !frame.record.catch_handlers.is_empty() || !m.source_transfers_enabled
        || m.native_frame.is_some() || m.array_callback_depth != 0 || m.contracts.is_none()
        || !crate::projection_reads::dependencies::stable_dispatch(m)
    { return None; }

    let record = &frame.record;
    let arm = record.instructions.get(start + 1..end)?;
    let [.., array, send] = arm else { return None };
    let [base, selector, 2] = send.args.as_ref() else { return None };
    if send.op != Send || record.symbols.get(*selector as usize)? != "[]="
        || array.op != Array || array.args.as_ref() != [*base + 2, 0]
        || arm.iter().any(|row| row.aot_jump_target.is_some() || row.core_fixed.is_some() || row.core_operation.is_some())
    { return None; }
    let base = usize::try_from(*base).ok()?;
    let live = m.register_liveness(frame)?;
    let mask = live.before.get(end)?;
    if base + 2 >= frame.registers.len() || (base..=base+2).any(|reg| mask.bit(reg as u64)) {
        return None;
    }
    let mut probe = m.clone();
    let mut registers = frame.registers.clone();
    let mut pc = start + 1;
    while pc < end - 2 {
        let row = record.instructions.get(pc)?;
        let (dest, value) = match (&row.op, row.args.as_ref()) {
            (Send, [slot, name, 1]) if record.symbols.get(*name as usize)? == "respond_to?" => {
                let slot = usize::try_from(*slot).ok()?;
                let receiver = m.resolve(registers.get(slot)?);
                let symbol = m.resolve(registers.get(slot + 1)?);
                (slot, responds(&mut probe, &receiver, &symbol)?)
            }
            (JumpNot | JumpIf, [slot, _]) => {
                let taken = registers.get(*slot as usize)?.truth_known()? == (row.op == JumpIf);
                if taken {
                    let target = frame.flow.targets[pc]?;
                    if target <= pc || target > end - 2 { return None; }
                    pc = target;
                    continue;
                }
                pc += 1;
                continue;
            }
            (Move | LoadSymbol | LoadI0 | LoadI1 | LoadI2 | LoadI3 | LoadI4 | LoadI5 | LoadI6 | LoadI7 | LoadI8, _) => {
                let Operation::Write(dest, input) = decode(record, &frame.flow, pc, row)? else { return None };
                (dest, match input {
                    Input::Register(src) => m.resolve(registers.get(src)?),
                    Input::Constant(value) => value,
                    _ => return None,
                })
            }
            _ => return None,
        };
        if mask.bit(dest as u64) { return None; }
        *registers.get_mut(dest)? = value;
        pc += 1;
    }
    let tuple = m.resolve(&registers[base]);
    let Value::Integer(index) = &registers[base + 1] else { return None };
    let index = index.to_usize()?;
    let id = tuple.local().ok()?;
    let object = m.state.object(&tuple).ok()?;
    if object.class != "Array" || object.kind != "Array" || m.state.frozen.contains(&id)
        || m.state.escaped_arrays.contains(&id) || m.state.runtime_arrays.contains_key(&id)
        || m.iterator_append_target == Some(id) || m.world.owner(&tuple, &m.state).ok()? != "Array"
        || !crate::exception_union::intrinsic(&mut probe, "Array", "[]=", false).ok()?
    { return None; }
    crate::dynamic::verify(&mut probe, "Array", "[]=", false).ok()?;
    let old = probe.materialize(&m.resolve(object.data.get(index)?)).ok()?;
    let (original, allocations, element) = if expr::types(&old).is_some_and(|t| t.subset(Types::OPTIONAL_BYTES)) {
        (old, Vec::new(), (Types(0), None))
    } else {
        if probe.world.owner(&old, &probe.state).ok()? != "Array" || old == tuple { return None; }
        let (original, allocations) = if let Some(value) = crate::runtime_hashes::shared_array(&probe, &old) {
            (value, Vec::new())
        } else {
            for item in probe.state.object(&old).ok()?.data.clone() {
                let item = probe.materialize(&item).ok()?;
                if !expr::types(&item)?.subset(Types::OPTIONAL_BYTES) { return None; }
            }
            crate::fresh_result::share(&mut probe, &old).ok()??
        };
        let arena = probe.expressions.borrow();
        let element = arena.element(&original).or_else(|| {
            Some((arena.heap_regions(&original)?.whole.values(Types::ARRAY)?, None))
        })?;
        if !element.0.subset(Types::OPTIONAL_BYTES) { return None; }
        (original, allocations, element)
    };
    let mut arena = probe.expressions.borrow_mut();
    let encoding = arena.encoding(&original);
    // The merged value can be mutated after the join. Both Array arms
    // must have a shared header, including the initially empty arm.
    let empty = arena.fresh(Expr::SharedEmptyArray, Types::ARRAY);
    let selected = if record.instructions[start].op == JumpNot {
        arena.select(test.clone(), empty, original)
    } else {
        arena.select(test.clone(), original, empty)
    }.ok()?;
    let event = arena.nodes.len() as u32;
    let binding = arena.fresh(Expr::HandlerValue {
        event, field: 0, encoding, modes: None, element: Some(element),
        non_ascii: None, joined_string: false, shared_heap_read: true,
    }, expr::types(&selected)?);
    drop(arena);
    probe.state = probe.state.update(&tuple, |object| object.data[index] = binding).ok()?;
    probe.stack.last_mut()?.pc = end;
    *m = probe;
    Some(Replacement { allocations, event, selected })
}
