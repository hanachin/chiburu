//! Pattern matching uses ordinary Ruby dispatch and the native collection hooks.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    expr::{self, Types},
    machine::{Call, Machine, Step},
    value::Value,
};

type R<T> = Result<T, Failure>;

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value],
    keywords: &[(Value, Value)], implicit: bool, destination: usize,
) -> R<Option<Step>> {
    if name == "__case_eqq" {
        let entry = "Kernel#__case_eqq";
        let Some(rid) = m.world.snapshot["core_methods"][entry].as_u64() else { return Ok(None) };
        if !m.world.ancestor_chain(owner)?.iter().any(|scope| scope == "Kernel") { return Ok(None); }
        arity(args, keywords, 1)?;
        verify(m, owner, name, implicit)?;
        return Ok(Some(Step::Call(Call {
            rid, receiver: receiver.clone(), args: args.to_vec(), closure: Value::Nil, block: Value::Nil,
            entry: Some(entry.into()), keywords: vec![], destination,
        })));
    }
    let kind = crate::collection_equality::known_kind(m, receiver)?;
    if name == "deconstruct" && (kind == Some("Array") || expr::types(receiver) == Some(Types::ARRAY)) {
        arity(args, keywords, 0)?;
        verify(m, owner, name, implicit)?;
        return returning(m, receiver.clone(), destination);
    }
    if name == "deconstruct_keys" && (kind == Some("Hash") || expr::types(receiver) == Some(Types::HASH)) {
        arity(args, keywords, 1)?;
        verify(m, owner, name, implicit)?;
        return returning(m, receiver.clone(), destination);
    }
    if kind != Some("Hash") || !matches!(name, "__pat_values" | "__except") {
        return Ok(None);
    }
    arity(args, keywords, 1)?;
    verify(m, owner, name, implicit)?;
    let keys = m.materialize(&args[0])?;
    if crate::collection_equality::known_kind(m, &keys)? != Some("Array") {
        if expr::types(&keys).is_some_and(|ty| ty.contains(Types::ARRAY)) {
            return Err("pattern matching needs represented keys".into());
        }
        return Err(crate::conversions::type_error(m, &keys, "Array")?);
    }
    let keys = m.state.object(&keys)?.data.clone();
    if name == "__pat_values" {
        let mut values = Vec::with_capacity(keys.len());
        for key in &keys {
            let key = m.materialize(key)?;
            let Some(index) = crate::hash_keys::find(m, receiver, &key)? else {
                return returning(m, Value::Bool(false), destination);
            };
            values.push(m.state.object(receiver)?.pairs[index].1.clone());
        }
        let (value, state) = m.state.allocate("Array", "Array", Default::default(), values);
        m.state = state;
        return returning(m, value, destination);
    }

    let original = m.state.object(receiver)?.clone();
    let (value, state) = m.state.allocate("Hash", "Hash", Default::default(), vec![]);
    m.state = state;
    for (stored, item) in &original.pairs {
        let mut excluded = false;
        for key in &keys {
            let equal = crate::hash_keys::equal(m, stored, key, "==")?;
            crate::hash_keys::table_guard(m, receiver, &original)?;
            if equal == Value::Bool(true) { excluded = true; break; }
            if equal != Value::Bool(false) {
                return Err("hash pattern rest needs known key comparisons".into());
            }
        }
        if !excluded {
            crate::hash_keys::insert(m, &value, stored, item.clone())?;
            crate::hash_keys::table_guard(m, receiver, &original)?;
        }
    }
    returning(m, value, destination)
}

fn arity(args: &[Value], keywords: &[(Value, Value)], expected: usize) -> R<()> {
    if keywords.is_empty() && args.len() == expected {
        Ok(())
    } else if !keywords.is_empty() {
        Err("pattern matching helper needs positional arguments".into())
    } else {
        Err(crate::exceptions::wrong_arguments(args.len(), expected))
    }
}
