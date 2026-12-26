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
    if matches!(name, "deconstruct_keys" | "__pat_values")
        && m.world.ancestor_chain(owner)?.iter().any(|scope| scope == "Hash")
    {
        arity(args, keywords, 1)?;
        verify(m, owner, name, implicit)?;
        if name == "deconstruct_keys" {
            return returning(m, receiver.clone(), destination);
        }
        // Pass the deconstructed hash as an argument so core linking keeps
        // the virtual key? and [] calls, even for a runtime Hash subclass.
        let entry = "SingletonClass:Hash#__pattern_values";
        let rid = m.world.snapshot["core_methods"][entry].as_u64()
            .ok_or("missing Hash pattern helper")?;
        if let Some(contracts) = &mut m.contracts {
            contracts.source_variant(&m.world, rid, entry)?;
        }
        return Ok(Some(Step::Call(Call {
            rid, receiver: Value::Class("Hash".into()), args: vec![receiver.clone(), args[0].clone()],
            closure: Value::Nil, block: Value::Nil, entry: Some(entry.into()), keywords: vec![], destination,
        })));
    }
    if kind != Some("Hash") || name != "__except" {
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
