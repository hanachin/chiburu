//! Immutable Data instances share the native member storage used by Struct.
use crate::{
    arrays::returning, builtins::Failure, dynamic::verify, machine::{Call, Machine, Step},
    struct_values as records, value::Value,
};

type R<T> = Result<T, Failure>;

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, method: &str, args: &[Value],
    block: &Value, kw: &[(Value, Value)], implicit: bool, dest: usize,
) -> R<Option<Step>> {
    if let Value::Class(target) = receiver {
        if !matches!(method, "new" | "allocate" | "define" | "members")
            || !m.world.ancestor_chain(target)?.iter().any(|name| name == "Data") {
            return Ok(None);
        }
        verify(m, owner, method, implicit)?;
        match (target.as_ref(), method) {
            ("Data", "define") => {
                let fields = member_names(m, args, kw)?;
                return records::define(m, "Data", fields, None, block, dest);
            }
            ("Data", "new" | "members") | (_, "define") => {
                return crate::reflection::invoke_missing(m, receiver.clone(), owner, method,
                    args.to_vec(), block.clone(), kw.to_vec(), dest).map(Some);
            }
            ("Data", "allocate") => return Err(records::error("TypeError", "allocator undefined for Data")),
            _ => {}
        }
        let fields = records::names(m, target)?;
        if matches!(method, "members" | "allocate") {
            let count = args.len() + usize::from(!kw.is_empty());
            if count != 0 { return Err(crate::exceptions::wrong_arguments(count, 0)); }
            let value = if method == "members" { records::array(m, fields) }
                else { allocate(m, target, vec![])? };
            return returning(m, value, dest);
        }
        let value = construct(m, target, &fields, args, kw)?;
        return returning(m, value, dest);
    }
    if !is_data(m, receiver)? { return Ok(None); }
    if method == "with" {
        verify(m, owner, method, implicit)?;
        if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
        if kw.is_empty() { return returning(m, receiver.clone(), dest); }
        let class = records::class(m, receiver)?.ok_or("missing Data class")?;
        let fields = records::names(m, &class)?;
        let mut values = records::elements(m, receiver)?;
        validate(&fields, &values)?;
        for (field, value) in kw {
            let Some(index) = fields.iter().position(|name| name == field) else {
                let key = member_name(field)?;
                return Err(records::error("ArgumentError", &format!("unknown keyword: {key}")));
            };
            values[index] = value.clone();
        }
        // Like mruby, copy the slots directly, bypassing a custom initializer.
        let copy = allocate(m, &class, values)?;
        m.state = m.state.freeze(&copy)?;
        return returning(m, copy, dest);
    }
    if matches!(method, "deconstruct" | "deconstruct_keys" | "hash") {
        return Err("Data operation needs its native implementation".into());
    }
    let arity = match method {
        "members" | "inspect" | "to_s" | "to_h" => 0,
        "==" | "eql?" | "initialize_copy" | "initialize" => 1,
        _ => return Ok(None),
    };
    verify(m, owner, method, implicit)?;
    let class = records::class(m, receiver)?.ok_or("missing Data class")?;
    if method == "initialize" {
        let fields = records::names(m, &class)?;
        let previous = records::elements(m, receiver)?;
        validate(&fields, &previous)?;
    }
    let count = args.len() + usize::from(!kw.is_empty());
    if count != arity { return Err(crate::exceptions::wrong_arguments(count, arity)); }
    let value = match method {
        "members" => {
            let fields = records::names(m, &class)?;
            records::array(m, fields)
        }
        "inspect" | "to_s" => records::inspect(m, receiver, &class, &mut vec![], &mut 8192)?,
        "to_h" => {
            let fields = records::names(m, &class)?;
            let values = records::elements(m, receiver)?;
            validate(&fields, &values)?;
            let capacity = fields.len();
            crate::hash_keys::build(m, "Hash", fields.into_iter().zip(values).collect(), capacity)?
        }
        "==" | "eql?" => crate::collection_equality::known(m, receiver, &args[0], method)?,
        "initialize_copy" => {
            if receiver != &args[0] {
                if records::class(m, &args[0])?.as_ref() != Some(&class) {
                    return Err(records::error("TypeError", "wrong argument class"));
                }
                let values = records::elements(m, &args[0])?;
                records::replace_values(m, receiver, values)?;
                m.state = m.state.freeze(receiver)?;
            }
            receiver.clone()
        }
        "initialize" => {
            let fields = records::names(m, &class)?;
            if let Some(value) = args.first() {
                if crate::collection_equality::known_kind(m, value)? != Some("Hash") {
                    return Err("Data initialize needs native Hash conversion".into());
                }
            }
            let len = if kw.is_empty() { m.state.object(&args[0])?.pairs.len() } else { kw.len() };
            if len != fields.len() { return Err(records::error("ArgumentError", "wrong number of arguments")); }
            records::writable(m, receiver)?;
            return Err("Data initialize needs native member assignment".into());
        }
        _ => unreachable!(),
    };
    returning(m, value, dest)
}

// mruby converts every member before checking for duplicate names.
fn member_names(m: &mut Machine, args: &[Value], kw: &[(Value, Value)]) -> R<Vec<String>> {
    let mut fields = Vec::with_capacity(args.len());
    for arg in args {
        if matches!(arg, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_))
            || crate::collection_equality::known_kind(m, arg)?.is_some()
        {
            let rendered = crate::collection_text::known_inspection(m, arg)?;
            let bytes = m.expressions.borrow().literal_bytes(&rendered)
                .ok_or("Data member diagnostics need a known value")?;
            let text = String::from_utf8(bytes).map_err(|_| "Data member diagnostic has unknown encoding")?;
            return Err(records::error("TypeError", &format!("{text} is not a symbol nor a string")));
        }
        fields.push(records::member_name(m, arg)?);
    }
    if !kw.is_empty() {
        return Err("Data.define keyword arguments need a represented Hash diagnostic".into());
    }
    let mut seen = std::collections::HashSet::new();
    for field in &fields {
        if !seen.insert(field) {
            return Err(records::error("ArgumentError", &format!("duplicate member: {field}")));
        }
    }
    Ok(fields)
}

pub(crate) fn is_data(m: &Machine, value: &Value) -> R<bool> {
    let Some(class) = records::class(m, value)? else { return Ok(false); };
    Ok(m.world.ancestor_chain(&class)?.iter().any(|name| name == "Data"))
}

fn allocate(m: &mut Machine, class: &str, fields: Vec<Value>) -> R<Value> {
    crate::saved_instance::plain_layout(&m.world, class, "Data")?;
    let slots = records::array(m, fields);
    let (value, state) = m.state.allocate(class, "Data", Default::default(), vec![slots]);
    m.state = state;
    Ok(value)
}

fn construct(
    m: &mut Machine, class: &str, fields: &[Value], args: &[Value], kw: &[(Value, Value)],
) -> R<Value> {
    let values = if kw.is_empty() {
        if args.len() != fields.len() {
            return Err(records::error("ArgumentError", "wrong number of arguments"));
        }
        args.to_vec()
    } else {
        if !args.is_empty() {
            return Err(crate::exceptions::wrong_arguments(args.len(), 0));
        }
        let mut values = Vec::with_capacity(fields.len());
        for field in fields {
            let key = member_name(field)?;
            let value = kw.iter().find(|(name, _)| name == field)
                .ok_or_else(|| records::error("ArgumentError", &format!("missing keyword: {key}")))?;
            values.push(value.1.clone());
        }
        if let Some((field, _)) = kw.iter().find(|(key, _)| !fields.contains(key)) {
            let key = member_name(field)?;
            return Err(records::error("ArgumentError", &format!("unknown keyword: {key}")));
        }
        values
    };
    let initializer = m.world.lookup(class, "initialize", true, true, true, None)?
        .filter(|(rid, _, entry)| m.world.snapshot["core_methods"][entry].as_u64() != Some(*rid));
    let value = if let Some((rid, saved, entry)) = initializer {
        let value = allocate(m, class, vec![])?;
        let capacity = fields.len();
        let hash = crate::hash_keys::build(m, "Hash", fields.iter().cloned().zip(values).collect(), capacity)?;
        let closure = m.saved_closure(&saved, rid, &value, true)?;
        m.known_callback(Call {
            rid, receiver: value.clone(), args: vec![hash], closure, block: Value::Nil,
            entry: Some(entry), keywords: vec![], destination: 0,
        })?;
        value
    } else {
        verify(m, class, "initialize", true)?;
        allocate(m, class, values)?
    };
    m.state = m.state.freeze(&value)?;
    Ok(value)
}

pub(crate) fn validate(fields: &[Value], values: &[Value]) -> R<()> {
    if values.is_empty() { return Err(records::error("TypeError", "corrupted data")); }
    if values.len() != fields.len() {
        return Err(records::error("TypeError", &format!(
            "data size differs ({} required {} given)", fields.len(), values.len())));
    }
    Ok(())
}

fn member_name(field: &Value) -> R<&str> {
    match field {
        Value::Symbol(name) => Ok(name),
        _ => Err("Data members must be symbols".into()),
    }
}
