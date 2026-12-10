//! Lexical call ownership and state carried across exception boundaries.
use crate::{
    builtins::Failure,
    machine::{Activation, Completion},
    state::State,
    value::Value,
};
use std::collections::HashSet;

pub(crate) fn method_entry(state: &State, activation: &Activation) -> Option<String> {
    if let Some(entry) = &activation.entry {
        return Some(entry.clone());
    }
    let mut frame = state.object(&activation.frame).ok()?.ivars.get("parent")?;
    let mut seen = HashSet::new();
    while let Ok(id) = frame.local() {
        if !seen.insert(id) {
            return None;
        }
        let ivars = &state.object(frame).ok()?.ivars;
        if let Some(Value::Symbol(entry)) = ivars.get("method_entry") {
            return Some(entry.to_string());
        }
        frame = ivars.get("parent")?;
    }
    None
}

pub(crate) fn completion(pending: Value) -> Result<Option<Completion>, Failure> {
    match pending {
        Value::Nil => Ok(None),
        Value::Error { .. } => Ok(Some(Completion::Raise(pending))),
        value if crate::exception_union::Alternatives::exception(&value).is_some() =>
            Ok(Some(Completion::Raise(value))),
        Value::Transfer { .. } => Ok(Some(Completion::Control(pending))),
        _ => Err("invalid pending exception".into()),
    }
}

pub(crate) struct HandlerArrival {
    pub(crate) handler: usize,
    pub(crate) pending: Value,
}

impl HandlerArrival {
    pub(crate) fn resume(self, frame: &mut Activation, state: &State) -> Result<State, Failure> {
        let target = frame.record.catch_handlers[self.handler].target;
        let pc = *frame.flow.indices.get(&target).ok_or("handler target")?;
        let completion = completion(self.pending.clone())?;
        let state = state.write(&frame.frame, "pending", self.pending)?;
        let registers = state.object(&frame.frame)?.data.clone();
        if let Some(Completion::Raise(error)) = completion {
            let interval = *frame.flow.extents.get(&self.handler)
                .ok_or("exception context extent needs control-flow analysis")?;
            crate::control_context::push(frame, interval, error);
        }
        frame.handled.insert(self.handler);
        frame.registers = registers;
        frame.pc = pc;
        Ok(state)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{flow::Record, machine::{Call, Machine}, world::World};
    use serde_json::json;

    #[test]
    fn handler_resumes_from_owned_state() {
        let world = World::new(json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let record: Record = serde_json::from_value(json!({
            "id": 1, "nregs": 3, "ilen": 4,
            "instructions": [
                {"pc": 0, "op": "NOP"},
                {"pc": 1, "op": "RETNIL"},
                {"pc": 2, "op": "EXCEPT", "args": [2]},
                {"pc": 3, "op": "RAISEIF", "args": [2]}
            ],
            "catch_handlers": [{"type": 1, "begin": 0, "end": 1, "target": 2}]
        })).unwrap();
        machine.insert(record);
        machine.enter(Call {
            rid: 1, receiver: Value::Nil, args: vec![Value::int(2)],
            closure: Value::Nil, block: Value::Nil, entry: None,
            keywords: vec![], destination: 0,
        }).unwrap();
        let frame = machine.stack.last_mut().unwrap();
        let state = machine.state.replace_data(&frame.frame, vec![Value::Nil, Value::int(3), Value::Nil]).unwrap();
        let pending = Value::Transfer {
            kind: "return".into(), value: Box::new(Value::int(3)), target: Box::new(Value::Nil),
        };
        let state = HandlerArrival { handler: 0, pending: pending.clone() }.resume(frame, &state).unwrap();
        assert_eq!(frame.pc, 2);
        assert_eq!(frame.registers[1], Value::int(3));
        assert!(frame.handled.contains(&0));
        let saved = state.object(&frame.frame).unwrap().ivars["pending"].clone();
        assert!(matches!(completion(saved).unwrap(), Some(Completion::Control(value)) if value == pending));
        assert!(completion(Value::Nil).unwrap().is_none());
        assert!(completion(Value::int(0)).is_err());
    }
}
