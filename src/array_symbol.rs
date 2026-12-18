//! Scalarize selected Symbol callbacks on ordinary, statically shaped Arrays.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, PureOp, Types},
    integer_limits::{MAXIMUM, MINIMUM},
    machine::{Machine, Step},
    value::Value,
};

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, selector: &str, args: &[Value],
    block: &Value, implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let operation = match (selector, args, block) {
        ("map" | "collect", [], Value::Symbol(name)) if name.as_ref() == "bytesize" => None,
        ("reduce" | "inject", [initial, Value::Symbol(name)], Value::Nil)
            if name.as_ref() == "+" => Some(initial),
        _ => return Ok(None),
    };
    if !m.rack_resources || m.contracts.is_none() {
        return Ok(None);
    }
    let Ok(object) = m.state.object(receiver) else { return Ok(None) };
    if object.kind != "Array" || object.class != "Array" || object.data.len() > 512 {
        return Ok(None);
    }
    let items: Vec<_> = object.data.iter().map(|item| m.resolve(item)).collect();
    if verify(m, "Array", selector, implicit).is_err() {
        return Ok(None);
    }
    let result = match operation {
        Some(initial) => sum(m, selector, initial, &items),
        None => map_sizes(m, &items),
    };
    match result {
        Some(value) => crate::arrays::returning(m, value, destination),
        None => Ok(None),
    }
}

fn sizes(m: &mut Machine, items: &[Value]) -> Option<Vec<Value>> {
    {
        let arena = m.expressions.borrow();
        if items.iter().any(|value| {
            expr::types(value) != Some(Types::BYTES) || crate::heap_strings::tracked(&arena, value)
        }) {
            return None;
        }
    }
    for (owner, selector, implicit) in [
        ("Array", "block_given?", true), ("Array", "length", true), ("Array", "[]", true),
        ("Array", "<<", false), ("Integer", "<", false), ("Integer", "+", false),
        ("Symbol", "to_proc", false), ("String", "bytesize", false),
    ] {
        verify(m, owner, selector, implicit).ok()?;
    }
    let sizes = {
        let mut arena = m.expressions.borrow_mut();
        items.iter().map(|value| {
            match arena.literal_content(value) {
                Some((bytes, _)) => Value::int(bytes.len() as i64),
                None => arena.apply(PureOp::ByteSize, vec![value.clone()], Types::INT),
            }
        }).collect()
    };
    Some(sizes)
}

fn map_sizes(m: &mut Machine, items: &[Value]) -> Option<Value> {
    let items = sizes(m, items)?;
    Some(m.allocate_literal_array(items))
}

/// The mapped array has a single consumer. Share the dispatch and overflow
/// proofs with the two ordinary sends, without creating an observable Array.
pub(crate) fn sum_sizes(m: &mut Machine, receiver: &Value, map: &str, reduce: &str,
    initial: &Value) -> Option<Value>
{
    let id = receiver.local().ok()?;
    let array = m.state.heap.get(&id)?;
    if array.kind != "Array" || array.class != "Array" || !array.site.is_empty()
        || m.state.runtime_arrays.contains_key(&id) || array.data.len() > 512
    { return None; }
    let items = array.data.iter().map(|v| m.resolve(v)).collect::<Vec<_>>();
    verify(m, "Array", map, false).ok()?;
    verify(m, "Array", reduce, false).ok()?;
    let sizes = sizes(m, &items)?;
    sum(m, reduce, initial, &sizes)
}

fn sum(m: &mut Machine, selector: &str, initial: &Value, items: &[Value]) -> Option<Value> {
    {
        let arena = m.expressions.borrow();
        let (mut low, mut high) = arena.integer_interval(initial, 64)?;
        if low < MINIMUM || high > MAXIMUM { return None; }
        for item in items {
            let (min, max) = arena.integer_interval(item, 64)?;
            low = low.checked_add(min)?;
            high = high.checked_add(max)?;
            if min < MINIMUM || max > MAXIMUM || low < MINIMUM || high > MAXIMUM {
                return None;
            }
        }
    }
    verify_reduce(m, selector, "Integer").ok()?;
    let mut arena = m.expressions.borrow_mut();
    Some(items.iter().fold(initial.clone(), |total, item| {
        match (total.small(), item.small()) {
            (Ok(a), Ok(b)) => Value::int(a + b),
            (Ok(0), _) => item.clone(),
            _ => arena.apply(PureOp::Add, vec![total, item.clone()], Types::INT),
        }
    }))
}


pub(crate) fn verify_reduce(m: &mut Machine, selector: &str, accumulator: &str) -> Result<(), Failure> {
    let rid = m.world.snapshot["core_methods"][format!("Enumerable#{selector}")].as_u64().ok_or("missing canonical Enumerable reduce body")?;
    let symbol_class = Value::Class("Symbol".into());
    if m.world.resolve_constant(rid, "Symbol", None)? != symbol_class {
        return Err("Enumerable reduce does not resolve the canonical Symbol".into());
    }
    let symbol = m.world.owner(&symbol_class, &m.state)?;
    // Enumerable's Symbol arm pops its rest argument, then calls the
    // selected method for each item using the explicit initial value.
    for (owner, selector, implicit) in [
        ("Array", "length", false), ("Array", "empty?", false), ("Array", "[]", false),
        ("Array", "pop", false), ("Array", "each", true), ("Array", "block_given?", true),
        ("Array", "length", true), ("Array", "[]", true), ("Array", "__svalue", false),
        ("NilClass", "!", false), (symbol.as_str(), "===", false), ("Proc", "call", false),
        (accumulator, "__send__", false), ("Integer", ">", false), ("Integer", "==", false),
        ("Integer", "<", false), (accumulator, "+", false),
    ] {
        verify(m, owner, selector, implicit)?;
    }
    Ok(())
}
