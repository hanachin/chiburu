//! Track globals whose values are established on the current request path.
use crate::{builtins::Failure, machine::Machine, value::Value};

fn storage() -> Value { Value::Symbol("$request-globals".into()) }

pub(crate) fn names(m: &Machine) -> Vec<Value> {
    let mut names = indexmap::IndexSet::new();
    if let Some(saved) = m.world.snapshot["global_variables"].as_object() {
        names.extend(saved.keys().map(|name| Value::Symbol(name.as_str().into())));
    }
    if let Some(fields) = m.state.world_ivars.get(&storage()) {
        names.extend(fields.keys().map(|name| Value::Symbol(name.as_str().into())));
    }
    names.into_iter().collect()
}

pub(crate) fn read(m: &Machine, name: &str) -> Result<Value, Failure> {
    if let Some(value) = m.state.world_ivars.get(&storage()).and_then(|fields| fields.get(name)) {
        return Ok(value.clone());
    }
    if let Some(saved) = m.world.snapshot["global_variables"].get(name) {
        return m.world.decode(saved).map_err(Into::into);
    }
    if ordinary(name) { return Ok(Value::Nil); }
    Err(format!("global {name} needs represented storage").into())
}

fn ordinary(name: &str) -> bool {
    let mut bytes = name.strip_prefix('$').unwrap_or_default().bytes();
    bytes.next().is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
        && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_')
        && !matches!(name, "$stdin" | "$stdout" | "$stderr" | "$LOAD_PATH" | "$LOADED_FEATURES"
            | "$VERBOSE" | "$DEBUG" | "$SAFE" | "$_")
}

pub(crate) fn assign(m: &mut Machine, name: &str, value: Value) -> Result<(), Failure> {
    if !ordinary(name)
        || m.world.snapshot["global_variables"].get(name).is_some()
        || m.native_frame.is_some() || m.pure_array_callback || m.hash_callback
    {
        return Err("global assignment needs represented request storage".into());
    }
    let storage = storage();
    let mut fields = m.state.world_ivars.get(&storage).cloned().unwrap_or_default();
    fields.insert(name.into(), value);
    m.state.world_ivars.insert(storage, fields);
    Ok(())
}
