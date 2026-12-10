//! Select, remove, or reverse entries in a source-known Hash.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    hash_constructor::{self, Key},
    machine::{Call, Machine, Step},
    value::Value,
};
use std::collections::{HashMap, HashSet};

type R<T> = Result<T, Failure>;

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value],
    block: &Value, implicit: bool, destination: usize,
) -> R<Option<Step>> {
    if matches!(name, "select" | "reject" | "select!" | "reject!") && args.is_empty()
        && matches!(block, Value::Block { .. }) && crate::collection_equality::known_kind(m, receiver)? == Some("Hash")
    {
        verify(m, owner, name, implicit)?;
        return filter(m, receiver, owner, name, block, destination);
    }
    if !matches!(name, "compact" | "compact!" | "__compact" | "invert" | "slice" | "slice!" | "except")
        || crate::collection_equality::known_kind(m, receiver)? != Some("Hash")
    {
        return Ok(None);
    }
    verify(m, owner, name, implicit)?;
    if matches!(name, "compact" | "compact!") {
        let entry = format!("Hash#{name}");
        let rid = m.world.snapshot["core_methods"][&entry].as_u64()
            .ok_or("missing canonical Hash compact body")?;
        return Ok(Some(Step::Call(Call {
            rid, receiver: receiver.clone(), args: args.to_vec(), closure: Value::Nil,
            block: block.clone(), entry: Some(entry), keywords: vec![], destination,
        })));
    }
    let object = m.state.object(receiver)?.clone();
    let result = match name {
        "__compact" => {
            if !args.is_empty() {
                return Err(Failure::Ruby(Value::error("ArgumentError")));
            }
            crate::runtime_hashes::mutable(m, receiver)?;
            let mut removed = Vec::new();
            for (position, (_, value)) in object.pairs.iter().enumerate() {
                let value = m.resolve(value);
                match value.nil_known() {
                    Some(false) => {}
                    Some(true) => removed.push(position),
                    None => return Ok(Some(Step::Refine { value, nil_test: true })),
                }
            }
            if removed.is_empty() {
                Value::Nil
            } else {
                m.state = m.state.update(receiver, |hash| {
                    for position in removed.into_iter().rev() { crate::hash_keys::delete(hash, position); }
                })?;
                receiver.clone()
            }
        }
        "invert" => {
            if !args.is_empty() {
                return Err(Failure::Ruby(Value::error("ArgumentError")));
            }
            verify(m, owner, "class", false)?;
            verify(m, owner, "each", false)?;
            let class = Value::Class(object.class.as_str().into());
            let constructor = m.world.owner(&class, &m.state)?;
            verify(m, &constructor, "new", false)?;
            verify(m, &object.class, "initialize", true)?;
            verify(m, &object.class, "[]=", false)?;
            crate::saved_instance::plain_layout(&m.world, &object.class, "Hash")?;
            let entries = object.pairs.into_iter().map(|(key, value)| (value, key)).collect();
            hash_constructor::build(m, &object.class, entries, 0)?
        }
        "slice" => {
            let mut by_key = HashMap::with_capacity(object.pairs.len());
            for (key, value) in object.pairs {
                let (_, token, _) = hash_constructor::checked_key(m, &key)?;
                by_key.insert(token, value);
            }
            let mut entries = Vec::with_capacity(args.len());
            for key in args {
                let (key, token, _) = hash_constructor::checked_key(m, key)?;
                if let Some(value) = by_key.get(&token) {
                    entries.push((key, value.clone()));
                }
            }
            hash_constructor::build(m, "Hash", entries, args.len())?
        }
        "except" | "slice!" => {
            let keys = args.iter().map(|key| {
                hash_constructor::checked_key(m, key).map(|(_, token, _)| token)
            }).collect::<R<HashSet<Key>>>()?;
            let mut kept = Vec::with_capacity(object.pairs.len());
            let mut removed = Vec::new();
            for (key, value) in &object.pairs {
                let keep = if keys.is_empty() {
                    name == "except"
                } else {
                    let (_, token, _) = hash_constructor::checked_key(m, key)?;
                    keys.contains(&token) == (name == "slice!")
                };
                if keep {
                    kept.push((key.clone(), value.clone()));
                } else {
                    removed.push((key.clone(), value.clone()));
                }
            }
            if name == "except" {
                let (copy, state) = m.state.allocate(&object.class, "Hash", Default::default(), vec![]);
                m.state = state.update(&copy, |target| {
                    crate::hash_keys::copy_layout(target, &object);
                    target.pairs = kept;
                    target.default = object.default;
                })?;
                copy
            } else {
                if !removed.is_empty() {
                    crate::runtime_hashes::mutable(m, receiver)?;
                    // Hash#slice! deletes with the stored keys, then inserts
                    // them into a fresh, plain Hash in their original order.
                    for (key, _) in &removed {
                        hash_constructor::checked_key(m, key)?;
                    }
                    m.state = m.state.update(receiver, |hash| hash.pairs = kept)?;
                }
                let capacity = removed.len();
                hash_constructor::build(m, "Hash", removed, capacity)?
            }
        }
        _ => unreachable!("selected Hash operation"),
    };
    returning(m, result, destination)
}

fn filter(m: &mut Machine, receiver: &Value, owner: &str, name: &str, block: &Value, destination: usize) -> R<Option<Step>> {
    let Value::Block { rid, receiver: block_self, .. } = block else { return Ok(None) };
    for selector in ["each", "keys", "values", "size"] { verify(m, owner, selector, false)?; }
    verify(m, "Array", "[]", false)?;
    let pairs = m.state.object(receiver)?.pairs.clone();
    let mutating = name.ends_with('!');
    let select = name.starts_with("select");
    let result = if mutating {
        verify(m, owner, "delete", false)?;
        verify(m, owner, "__delete", false)?;
        receiver.clone()
    } else {
        verify(m, "Hash", "[]=", false)?;
        let (value, state) = m.state.allocate("Hash", "Hash", Default::default(), vec![]);
        m.state = state;
        value
    };
    let mut removed = Vec::new();
    for (key, value) in pairs {
        let (pair, state) = m.state.allocate("Array", "Array", Default::default(), vec![key.clone(), value.clone()]);
        m.state = state;
        let call = Call {
            rid: *rid, receiver: block_self.as_ref().clone(), args: vec![pair], closure: block.clone(),
            block: Value::Nil, entry: None, keywords: vec![], destination: 0,
        };
        let value_selected = match m.known_callback(call) {
            Err(Failure::Control(_)) => return Err("Hash filter block needs a nonlocal continuation".into()),
            result => result?,
        };
        let matched = m.resolve(&value_selected).truth_known().ok_or("Hash filter needs a source-known predicate")?;
        if matched == select {
            if !mutating { crate::hash_keys::insert(m, &result, &key, value)?; }
        } else if mutating {
            removed.push(key);
        }
    }
    if mutating && removed.is_empty() { return returning(m, Value::Nil, destination); }
    for key in removed {
        crate::runtime_hashes::mutable(m, receiver)?;
        if let Some(position) = crate::hash_keys::find(m, receiver, &key)? {
            m.state = m.state.update(receiver, |hash| crate::hash_keys::delete(hash, position))?;
        }
    }
    returning(m, result, destination)
}
