//! Preserve the identity of the initialized guest's current Fiber in static Hashes.
use crate::{builtins::Failure, dynamic::verify, machine::{Machine, Step}, value::Value};

pub(crate) const IDENTITY: &str = "current-fiber";

pub(crate) fn current(
    m: &mut Machine, owner: &str, implicit: bool, destination: usize,
) -> Result<Step, Failure> {
    let class = m.world.classes.get("Fiber").ok_or("missing Fiber class")?;
    if class["builtin"] != true || !class["native_methods"].as_array()
        .is_some_and(|methods| methods.iter().any(|method| method == "current"))
    {
        return Err("Fiber.current requires the initialized core implementation".into());
    }
    verify(m, owner, "current", implicit)?;
    let value = m.world.current_fiber.map_err(|()| "invalid saved current Fiber")?
        .map_or_else(|| Value::Record(IDENTITY.into(), Default::default()), Value::Saved);
    crate::arrays::returning(m, value, destination)?.ok_or("Fiber.current continuation".into())
}

pub(crate) fn lookup(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value], implicit: bool,
) -> Result<Option<Value>, Failure> {
    let ("[]", [key]) = (name, args) else { return Ok(None) };
    let saved = m.world.current_fiber;
    let is_current = |value: &Value| {
        matches!(value, Value::Record(kind, fields) if kind.as_ref() == IDENTITY && fields.is_empty())
            || matches!(value, Value::Saved(id) if saved == Ok(Some(*id)))
    };
    if !is_current(key) {
        return Ok(None);
    }
    let Ok(hash) = m.state.object(receiver) else { return Ok(None) };
    if hash.kind != "Hash" || hash.class != "Hash" || !hash.pairs.iter().all(|(key, _)| {
        is_current(key) || matches!(key, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Symbol(_) | Value::Bytes(_))
    }) {
        return Err("current Fiber lookup needs a static Hash with immutable keys".into());
    }
    let found = hash.pairs.iter().find(|(key, _)| is_current(key)).map(|(_, value)| value.clone());
    let value = found.clone().unwrap_or_else(|| hash.default.clone());
    verify(m, "Hash", name, implicit)?;
    verify(m, "Fiber", "hash", false)?;
    verify(m, "Fiber", "eql?", false)?;
    if found.is_none() {
        verify(m, "Hash", "default", false)?;
    }
    Ok(Some(value))
}
