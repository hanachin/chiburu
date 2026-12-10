//! A varying lexical match can cross a loop only while it is unread.
use crate::{
    state::{Instance, State},
    value::Value,
};
use std::collections::BTreeSet;

const VARYING: &str = "loop-varying Regexp backreference";

pub(crate) fn unknown() -> Value {
    Value::Record(VARYING.into(), Default::default())
}

pub(crate) fn read(state: &State, home: &Value) -> Result<Value, String> {
    let value = state.object(home)?.ivars.get("backref");
    if value.is_some_and(varying) {
        return Err("reading loop-carried $~ needs MatchData storage".into());
    }
    Ok(value.cloned().unwrap_or(Value::Nil))
}

fn varying(value: &Value) -> bool {
    matches!(value, Value::Record(kind, _) if kind.as_ref() == VARYING)
}

fn only_backref(before: &Instance, after: &Instance) -> bool {
    if before.kind != "Frame" || after.kind != "Frame" {
        return false;
    }
    let mut before = before.clone();
    let mut after = after.clone();
    before.ivars.shift_remove("backref");
    after.ivars.shift_remove("backref");
    before == after
}

pub(crate) fn restore_for_projection(
    entry: &State,
    exit: &mut State,
    widened: &mut BTreeSet<u64>,
) -> Result<(), String> {
    for (id, before) in &entry.heap {
        let Some(after) = exit.heap.get(id) else {
            continue;
        };
        let backref = before.ivars.get("backref");
        if backref == after.ivars.get("backref") || !only_backref(before, after) {
            continue;
        }
        if !backref.is_some_and(varying) {
            widened.insert(*id);
        }
        *exit = exit.update(&Value::Local(*id), |frame| {
            frame.ivars = before.ivars.clone();
        })?;
    }
    Ok(())
}
