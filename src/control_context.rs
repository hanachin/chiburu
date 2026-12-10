//! Ruby's active exception follows reachable lexical handler intervals.
use crate::{machine::Activation, value::Value};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Context {
    pub(crate) interval: (u32, u32),
    pub(crate) error: Value,
}

pub(crate) fn push(frame: &mut Activation, interval: (u32, u32), error: Value) {
    // A newer context with the same interval permanently shadows the older one.
    frame.exception_contexts.retain(|context| context.interval != interval);
    frame.exception_contexts.push(Context { interval, error });
}

pub(crate) fn take_handler_error(frame: &mut Activation, handler: usize, error: &Value) -> Option<(u32, u32)> {
    let interval = *frame.flow.extents.get(&handler)?;
    let last = frame.exception_contexts.last()?;
    if last.interval != interval || &last.error != error {
        return None;
    }
    frame.exception_contexts.pop();
    Some(interval)
}

pub(crate) fn errors(frame: &Activation) -> impl Iterator<Item = &Value> {
    frame.exception_contexts.iter().map(|context| &context.error)
}

pub(crate) fn normalize(frame: &mut Activation) {
    frame.exception_contexts.retain(|context| {
        frame.flow.context_reachable(&frame.record, frame.pc, context.interval)
    });
}

pub(crate) fn active(stack: &[Activation]) -> Value {
    for frame in stack.iter().rev() {
        let pc = frame.record.instructions[frame.pc].pc;
        for Context { interval: (begin, end), error } in frame.exception_contexts.iter().rev() {
            if (*begin..*end).contains(&pc) {
                return error.clone();
            }
        }
        if let Some(error) = &frame.inherited_exception {
            return error.clone();
        }
    }
    Value::Nil
}
