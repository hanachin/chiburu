//! The local Hash default slot retains a lexical Proc separately from a value default.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    expr::{self, Types},
    machine::{Machine, Step},
    value::Value,
};

type R<T> = Result<T, Failure>;

const CALLBACK: &str = "HashDefaultProc";

pub(crate) fn callback(value: &Value) -> Option<&Value> {
    let Value::Record(name, args) = value else { return None };
    let [block] = args.as_slice() else { return None };
    (name.as_ref() == CALLBACK).then_some(block)
}

fn proc_default(m: &Machine, block: &Value) -> R<Value> {
    let Value::Block { rid, strict, .. } = block else {
        if m.world.owner(block, &m.state)? == "Proc" {
            return Err("Hash default requires a captured lexical Proc".into());
        }
        return Err(error("TypeError"));
    };
    if *strict {
        use crate::opcode::Opcode::Enter;
        let record = m.records.get(rid).ok_or("Hash default Proc body missing")?;
        let spec = record.instructions.iter().find(|instruction| instruction.op == Enter)
            .and_then(|instruction| instruction.args.first().copied()).unwrap_or(0);
        let required = ((spec >> 18) & 31) + ((spec >> 7) & 31);
        let optional_or_rest = (spec >> 12) & 63;
        if if optional_or_rest == 0 { required != 2 } else { required > 2 } {
            return Err(error("TypeError"));
        }
    }
    Ok(Value::Record(CALLBACK.into(), vec![block.clone()].into()))
}

pub(crate) fn initialize(
    m: &mut Machine, receiver: &Value, owner: &str, args: &[Value], block: &Value, implicit: bool,
) -> R<()> {
    verify(m, owner, "initialize", implicit)?;
    crate::runtime_hashes::mutable(m, receiver)?;
    let default = match (args, block) {
        ([], Value::Nil) | ([Value::Nil], Value::Nil) => return Ok(()),
        ([value], Value::Nil) => value.clone(),
        ([], block) => proc_default(m, block)?,
        _ => return Err(error("ArgumentError")),
    };
    m.state = m.state.update(receiver, |hash| hash.default = default)?;
    Ok(())
}

pub(crate) fn get(m: &mut Machine, receiver: &Value, args: &[Value], destination: usize) -> R<Option<Step>> {
    let default = m.state.object(receiver)?.default.clone();
    return_default(m, receiver, args, default, destination)
}

pub(crate) fn return_default(
    m: &mut Machine, receiver: &Value, args: &[Value], default: Value, destination: usize,
) -> R<Option<Step>> {
    if args.len() > 1 {
        return Err(crate::exceptions::wrong_arguments(args.len(), "0..1"));
    }
    let Some(block) = callback(&default) else { return returning(m, default, destination) };
    let Some(key) = args.first() else { return returning(m, Value::Nil, destination) };
    m.call(block.clone(), "call", vec![receiver.clone(), key.clone()], Value::Nil, false, vec![], destination)
        .map(Some)
}

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value], block: &Value,
    implicit: bool, destination: usize,
) -> R<Option<Step>> {
    if crate::collection_equality::known_kind(m, receiver)? != Some("Hash") {
        return Ok(None);
    }
    match name {
        "initialize" => {
            initialize(m, receiver, owner, args, block, implicit)?;
            returning(m, receiver.clone(), destination)
        }
        "default" => {
            verify(m, owner, name, implicit)?;
            get(m, receiver, args, destination)
        }
        "default_proc" => {
            verify(m, owner, name, implicit)?;
            if !args.is_empty() {
                return Err(error("ArgumentError"));
            }
            let default = &m.state.object(receiver)?.default;
            returning(m, callback(default).cloned().unwrap_or(Value::Nil), destination)
        }
        "default=" | "default_proc=" => {
            verify(m, owner, name, implicit)?;
            let [value] = args else { return Err(error("ArgumentError")) };
            crate::runtime_hashes::mutable(m, receiver)?;
            let default = if name == "default_proc=" && *value != Value::Nil {
                proc_default(m, value)?
            } else {
                value.clone()
            };
            m.state = m.state.update(receiver, |hash| hash.default = default)?;
            returning(m, value.clone(), destination)
        }
        "[]" if *block == Value::Nil
            && callback(&m.state.object(receiver)?.default).is_some() =>
        {
            let [key] = args else { return Err(error("ArgumentError")) };
            // The existing String and nil lookup also handles dynamic keys.
            if expr::types(key).is_some_and(|types| types.subset(Types::OPTIONAL_BYTES))
                && *key != Value::Nil
            {
                return Ok(None);
            }
            lookup(m, receiver, owner, key, implicit, destination)
        }
        _ => Ok(None),
    }
}

pub(crate) fn lookup(
    m: &mut Machine, receiver: &Value, owner: &str, key: &Value, implicit: bool, destination: usize,
) -> R<Option<Step>> {
    verify(m, owner, "[]", implicit)?;
    let (_, token, _) = crate::hash_constructor::checked_key(m, key)?;
    for (candidate, value) in m.state.object(receiver)?.pairs.clone() {
        if crate::hash_constructor::checked_key(m, &candidate)?.1 == token {
            return returning(m, value, destination);
        }
    }
    m.call(receiver.clone(), "default", vec![key.clone()], Value::Nil, false, vec![], destination).map(Some)
}

fn error(class: &str) -> Failure {
    Failure::Ruby(Value::error(class))
}
