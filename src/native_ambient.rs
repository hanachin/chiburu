//! An outlined activation binds the exception visible at its call site.
use crate::{builtins::Failure, control_context, machine::Activation, value::Value};
use std::rc::Rc;

pub(crate) fn bind(callee: &mut Activation, caller: &[Activation]) {
    callee.inherited_exception = Some(control_context::active(caller));
}


const UNAVAILABLE: &str = "native-ambient-unavailable";

pub(crate) fn require_independent(callee: &mut Activation) {
    callee.inherited_exception = Some(Value::Record(UNAVAILABLE.into(), Rc::new(vec![])));
}

pub(crate) fn observe(stack: &[Activation]) -> Result<Value, Failure> {
    let value = control_context::active(stack);
    if matches!(&value, Value::Record(kind, _) if kind.as_ref() == UNAVAILABLE) {
        return Err("native body depends on the caller exception".into());
    }
    Ok(value)
}
