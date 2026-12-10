//! Ordered Array set operations over statically comparable elements.
use crate::{arrays::returning, builtins::Failure, collection_equality::known_kind, dynamic::verify,
    machine::{Machine, Step}, value::Value};
use std::collections::HashSet;
use std::rc::Rc;

pub(crate) fn send(m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value],
    implicit: bool, destination: usize) -> Result<Option<Step>, Failure> {
    if !matches!(name, "-" | "difference" | "|" | "union" | "&" | "intersection" | "intersect?") {
        return Ok(None);
    }
    verify(m, owner, name, implicit)?;
    let binary = matches!(name, "-" | "|" | "&" | "intersect?");
    if binary && args.len() != 1 { return Err(crate::exceptions::wrong_arguments(args.len(), 1)); }
    let mut others = Vec::with_capacity(args.len());
    for arg in args {
        if known_kind(m, arg)? != Some("Array") {
            if matches!(arg, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Symbol(_) | Value::Bytes(_)) {
                let reason = if binary { format!("{} cannot be converted to Array", arg.class()) }
                    else { "can't convert passed argument to Array".into() };
                return Err(Failure::Ruby(Value::error_with_message("TypeError", Value::text(&reason))));
            }
            return Err("Array set operand needs known Array storage".into());
        }
        others.push(m.state.object(arg)?.data.clone());
    }
    let items = m.state.object(receiver)?.data.clone();
    let mut checked = HashSet::new();
    let mut key = |value: &Value| -> Result<Value, Failure> {
        let (owner, key) = match value {
            Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Symbol(_) => (value.class(), value.clone()),
            _ => {
                let bytes = m.expressions.borrow().literal_bytes(value).filter(|bytes| bytes.is_ascii())
                    .ok_or("Array set comparison needs known scalar keys")?;
                ("String", Value::Bytes(Rc::new(bytes)))
            }
        };
        if checked.insert(owner.to_owned()) {
            for selector in ["==", "eql?", "hash"] { verify(m, owner, selector, false)?; }
        }
        Ok(key)
    };
    let mut result = Vec::new();
    let mut seen = HashSet::new();
    if matches!(name, "|" | "union") {
        for item in items.into_iter().chain(others.into_iter().flatten()) {
            if seen.insert(key(&item)?) { result.push(item); }
        }
    } else {
        let total: usize = others.iter().map(Vec::len).sum();
        let keys = others.iter().map(|array| array.iter().map(&mut key).collect())
            .collect::<Result<Vec<HashSet<_>>, Failure>>()?;
        let mut intersects = false;
        for item in items {
            let identity = key(&item)?;
            let any = keys.iter().any(|set| set.contains(&identity));
            match name {
                "difference" | "-" if !any => result.push(item),
                "intersect?" if any => { intersects = true; break; }
                "&" | "intersection" => {
                    // mruby 4.0 uses a single temporary table for more than 32 operand entries.
                    let present = if total > 32 { any } else { !keys.is_empty() && keys.iter().all(|s| s.contains(&identity)) };
                    if present && seen.insert(identity) { result.push(item); }
                }
                _ => {}
            }
        }
        if name == "intersect?" { return returning(m, Value::Bool(intersects), destination); }
    }
    let (value, state) = m.state.allocate("Array", "Array", Default::default(), result);
    m.state = state;
    returning(m, value, destination)
}
