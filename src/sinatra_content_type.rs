//! Split a verified Sinatra header assignment from its String computation.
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
        if call.entry.as_deref() != Some("Sinatra::Helpers#content_type")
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
        let receiver = Value::Class(object.class.as_str().into());
        Some((prefix, Call { receiver, ..call.clone() }))
    }

    fn suffix(record: &Record) -> Option<Self> {
        if !record.catch_handlers.is_empty() {
            return None;
        }
        let end = record.instructions.len().checked_sub(6)?;
        let [response, key, value, result, store, ret] = record.instructions.get(end..)? else {
            return None;
        };
        let selector = |idx: i64, name: &str| {
            record.symbols.get(idx as usize).is_some_and(|selector| selector == name)
        };
        use Opcode::*;
        if response.op != SendSelfZero
            || !matches!(response.args.as_ref(), [7, name] if selector(*name, "response"))
            || key.op != StringLiteral
            || !matches!(key.args.as_ref(), [8, idx] if record.pool.get(*idx as usize)
                .and_then(|item| item["bytes"].as_str()) == Some("636f6e74656e742d74797065"))
            || value.op != Move || value.args.as_ref() != [9, 5]
            || result.op != Move || result.args.as_ref() != [6, 9]
            || store.op != Send || !matches!(store.args.as_ref(), [7, name, 2] if selector(*name, "[]="))
            || ret.op != Return || ret.args.as_ref() != [6]
        {
            return None;
        }
        Some(Self { end, value: 5 })
    }
}
