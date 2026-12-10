//! A different initialized receiver is a finite specialization, not reentry.
use crate::value::Value;

pub(crate) fn reenters<'a>(rid: u64, receiver: &Value, stack: impl IntoIterator<Item = (u64, &'a Value)>) -> bool {
    stack.into_iter().any(|(active, prior)| {
        active == rid && !matches!((receiver, prior), (Value::Saved(current), Value::Saved(previous)) if current != previous)
    })
}
