//! Outline a String computation and resume the original indexed assignment.
//! The native body gets an unreadable receiver of the same dispatch class.
//! Its exit checks require a String at the cut and no receiver mutation.
use crate::{
    flow::Record,
    machine::{Call, Machine},
    opcode::Opcode,
    value::Value,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Prefix {
    pub(crate) end: usize,
    pub(crate) value: usize,
}

impl Prefix {
    pub(crate) fn candidate(machine: &Machine, call: &Call) -> Option<(Self, Call)> {
        if call.args.len() != 1 || call.entry.is_none() || !matches!(call.receiver, Value::Local(_))
            || call.closure != Value::Nil || call.block != Value::Nil
            || !call.keywords.is_empty() || !machine.rack_resources
            || machine.native_frame.is_some() || machine.array_callback_depth != 0
            || machine.stack.iter().any(|frame| frame.record.id == call.rid)
        {
            return None;
        }
        let object = machine.state.object(&call.receiver).ok()?;
        if object.kind != "Instance" || !object.site.is_empty()
            || machine.state.frozen.contains(&call.receiver.local().ok()?)
        {
            return None;
        }
        let record = machine.records.get(&call.rid)?;
        let prefix = Self::suffix(record)?;
        let flow = machine.flow_for(record);
        if !flow.valid || flow.targets[..prefix.end].iter().flatten().any(|&target| target > prefix.end) {
            return None;
        }
        let receiver = Value::Class(object.class.as_str().into());
        Some((prefix, Call { receiver, ..call.clone() }))
    }

    fn suffix(record: &Record) -> Option<Self> {
        if !record.catch_handlers.is_empty() {
            return None;
        }
        let end = record.instructions.len().checked_sub(6)?;
        let [receiver, key, value, result, store, ret] = record.instructions.get(end..)? else {
            return None;
        };
        // The suffix reads only self and the computed value. Run the original
        // reader and []= (including any user overrides) on the caller's state.
        use Opcode::*;
        let (SendSelfZero | GetIvar, [base, name]) = (&receiver.op, receiver.args.as_ref()) else { return None };
        let (StringLiteral | LoadSymbol, [key_slot, literal]) = (&key.op, key.args.as_ref()) else { return None };
        let (Move, [arg, source]) = (&value.op, value.args.as_ref()) else { return None };
        let (Move, [out, copy]) = (&result.op, result.args.as_ref()) else { return None };
        let (Send, [dst, selector, 2]) = (&store.op, store.args.as_ref()) else { return None };
        if *base <= 0 || *out <= 0 || *source <= 1 || *dst != *base || *copy != *arg
            || base.checked_add(1)? != *key_slot || base.checked_add(2)? != *arg
            || *out >= *base || *source >= *base || *arg as usize >= record.nregs
            || ret.op != Return || ret.args.as_ref() != [*out]
            || record.symbols.get(*selector as usize)? != "[]="
            || record.symbols.get(*name as usize).is_none()
            || match key.op {
                StringLiteral => record.pool.get(*literal as usize).is_none(),
                _ => record.symbols.get(*literal as usize).is_none(),
            }
            || record.instructions[end..].iter().any(|i| i.core_fixed.is_some()
                || i.core_operation.is_some() || i.aot_jump_target.is_some())
        {
            return None;
        }
        Some(Self { end, value: *source as usize })
    }
}
