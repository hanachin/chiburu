//! Model class-level Hash construction independently of instance overrides.
use crate::{
    builtins::Failure, dynamic::verify, expr::{self, Types},
    machine::{Machine, Step}, value::Value,
};

#[derive(PartialEq, Eq, Hash)]
pub(crate) enum Key {
    Scalar(Value),
    String(Vec<u8>, Option<expr::Encoding>),
}

pub(crate) fn checked_key(
    m: &mut Machine,
    key: &Value,
) -> Result<(Value, Key, Option<expr::Encoding>), Failure> {
    let key = m.materialize(key)?;
    let class = m.world.owner(&key, &m.state)?;
    let literal = m.expressions.borrow().literal_content(&key);
    let (token, encoding) = if let Some((bytes, encoding)) = literal {
        let tag = (!bytes.is_ascii()).then_some(encoding);
        (Key::String(bytes, tag), Some(encoding))
    } else if matches!(key, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Symbol(_) | Value::Class(_)) {
        (Key::Scalar(key.clone()), None)
    } else {
        return Err("Hash key must be a source-known scalar".into());
    };
    verify(m, &class, "hash", false)?;
    verify(m, &class, "eql?", false)?;
    Ok((key, token, encoding))
}

pub(crate) fn brackets(
    m: &mut Machine, target: &str, owner: &str, args: &[Value], block: &Value,
    implicit: bool, destination: usize,
) -> Result<Step, Failure> {
    verify(m, owner, "[]", implicit)?;
    if *block != Value::Nil {
        return Err("Hash bracket block requires a source contract".into());
    }
    crate::saved_instance::plain_layout(&m.world, target, "Hash")?;
    let error = |message| Failure::Ruby(Value::error_with_message("ArgumentError", Value::text(message)));
    let pairs = if let [source] = args {
        if let Some(step) = crate::runtime_hashes::bracket_copy(
            m, source, target, destination,
        )? {
            return Ok(step);
        }
        match m.state.object(source) {
            Ok(object) if object.kind == "Hash" => object.pairs.clone(),
            Ok(object) if object.kind == "Array" => {
                let items = object.data.clone();
                let mut pairs = Vec::with_capacity(items.len());
                for (index, item) in items.iter().enumerate() {
                    let item = m.materialize(item)?;
                    let pair = m.state.object(&item).ok().filter(|object| object.kind == "Array");
                    let Some(pair) = pair else {
                        let class = m.world.owner(&item, &m.state)?;
                        if crate::reflection::presence(&m.world, &class, "to_ary")?.0
                            || crate::reflection::response_hook(&mut m.world, &class)?.is_some()
                        {
                            return Err("Hash bracket pair needs source to_ary conversion".into());
                        }
                        return Err(error(&format!("wrong element type {class} at {index} (expected array)")));
                    };
                    let (key, value) = match pair.data.as_slice() {
                        [key] => (key.clone(), Value::Nil),
                        [key, value] => (key.clone(), value.clone()),
                        data => return Err(error(&format!("invalid number of elements ({} for 1..2)", data.len()))),
                    };
                    pairs.push((key, value));
                }
                pairs
            }
            _ => {
                if expr::types(source).is_some_and(|types| types.contains(Types::ARRAY.union(crate::heap_regions::COLLECTIONS))) {
                    return Err("Hash bracket needs a represented collection conversion".into());
                }
                let class = m.world.owner(source, &m.state)?;
                for selector in ["to_hash", "to_ary"] {
                    if crate::reflection::presence(&m.world, &class, selector)?.0 {
                        return Err("Hash bracket needs a source conversion".into());
                    }
                }
                if crate::reflection::response_hook(&mut m.world, &class)?.is_some() {
                    return Err("Hash bracket needs a source conversion hook".into());
                }
                return Err(error("odd number of arguments for Hash"));
            }
        }
    } else {
        let chunks = args.chunks_exact(2);
        if !chunks.remainder().is_empty() {
            return Err(error("odd number of arguments for Hash"));
        }
        chunks.map(|pair| (pair[0].clone(), pair[1].clone())).collect()
    };
    let capacity = pairs.len();
    let hash = build(m, target, pairs, capacity)?;
    crate::arrays::returning(m, hash, destination)?.ok_or("Hash bracket continuation".into())
}

pub(crate) fn build(
    m: &mut Machine, target: &str, pairs: Vec<(Value, Value)>, capacity: usize,
) -> Result<Value, Failure> {
    let indexed = capacity > crate::hash_keys::INLINE_CAPACITY;
    if pairs.iter().any(|(key, _)| crate::hash_keys::special_key(key)) {
        return crate::hash_keys::build(m, target, pairs, capacity);
    }
    let mut keys: std::collections::HashMap<Key, usize> = std::collections::HashMap::with_capacity(pairs.len());
    let mut entries: Vec<(Value, Value)> = Vec::with_capacity(pairs.len());
    for (key, value) in pairs {
        let (mut key, token, encoding) = checked_key(m, &key)?;
        let slot = match keys.entry(token) {
            std::collections::hash_map::Entry::Occupied(slot) => {
                entries[*slot.get()].1 = value;
                continue;
            }
            std::collections::hash_map::Entry::Vacant(slot) => slot,
        };
        if let Some(encoding) = encoding.filter(|_| !crate::string_mutability::frozen(m, &key)) {
            let mut arena = m.expressions.borrow_mut();
            key = arena.fresh_copy(key);
            key = arena.encoded(key, encoding, Types::BYTES);
            drop(arena);
            crate::string_mutability::intrinsically_frozen(m, &key);
        }
        slot.insert(entries.len());
        entries.push((key, value));
    }
    let (hash, state) = m.state.allocate(target, "Hash", Default::default(), vec![]);
    m.state = state.update(&hash, |object| {
        object.pairs = entries;
        object.hash_indexed = indexed;
    })?;
    crate::hash_keys::finish_scalar_table(m, &hash, capacity)?;
    Ok(hash)
}
