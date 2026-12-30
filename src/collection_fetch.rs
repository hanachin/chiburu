//! Static Hash lookup and callbacks for missing entries.
use num_traits::ToPrimitive;
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, PureOp, Types},
    machine::{Call, Machine, Step},
    value::Value,
};

pub(crate) fn absent(
    m: &mut Machine, args: &[Value], block: &Value, destination: usize,
) -> Result<Step, Failure> {
    if *block == Value::Nil {
        return match args.get(1) {
            Some(value) => returned(m, value.clone(), destination),
            None => Err(Failure::Ruby(Value::error("KeyError"))),
        };
    }
    missing_block(m, args[0].clone(), block, destination)
}

pub(crate) fn missing_block(
    m: &mut Machine, key: Value, block: &Value, destination: usize,
) -> Result<Step, Failure> {
    match block {
        Value::Block { rid, receiver, incoming, .. } => Ok(Step::Call(Call {
            rid: *rid, receiver: receiver.as_ref().clone(), args: vec![key],
            closure: block.clone(), block: incoming.as_ref().clone(), entry: None,
            keywords: vec![], destination,
        })),
        Value::Symbol(selector) => {
            verify(m, "Symbol", "to_proc", false)?;
            m.call(key, selector, vec![], Value::Nil, false, vec![], destination)
        }
        block => {
            if m.world.owner(block, &m.state)? == "Method" {
                verify(m, "Method", "to_proc", false)?;
            }
            m.call(block.clone(), "call", vec![key], Value::Nil, false, vec![], destination)
        }
    }
}

fn returned(m: &mut Machine, value: Value, destination: usize) -> Result<Step, Failure> {
    crate::arrays::returning(m, value, destination)?.ok_or("Hash fetch continuation".into())
}

pub(crate) fn arity(args: &[Value]) -> Result<(), Failure> {
    if matches!(args, [_] | [_, _]) {
        Ok(())
    } else {
        Err(Failure::Ruby(Value::error("ArgumentError")))
    }
}

pub(crate) fn local(
    m: &mut Machine, receiver: &Value, class: &str, name: &str, args: &[Value], block: &Value,
    implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let Value::Local(id) = receiver else { return Ok(None) };
    let Some(object) = m.state.heap.get(id).filter(|object| object.kind == "Hash").cloned() else {
        return Ok(None);
    };
    if m.state.runtime_hashes.contains_key(id) {
        return Ok(None);
    }
    verify(m, class, name, implicit)?;
    let deleting = matches!(name, "delete" | "__delete");
    if deleting {
        if args.len() != 1 {
            return Err(Failure::Ruby(Value::error("ArgumentError")));
        }
        if m.state.frozen.contains(id) {
            return Err(Failure::Ruby(Value::error_with_message(
                "FrozenError", Value::text("can't modify frozen Hash"),
            )));
        }
    } else {
        arity(args)?;
    }
    let search = m.resolve(&args[0]);
    verify_key(m, &search)?;
    for (index, (candidate, value)) in object.pairs.iter().enumerate() {
        let candidate = m.materialize(candidate)?;
        verify_key(m, &candidate)?;
        let test = equal(m, &search, &candidate)?;
        match crate::branch_facts::known(m, &test) {
            Some(true) => {
                if deleting {
                    verify(m, class, "__delete", true)?;
                    m.state = m.state.update(receiver, |hash| crate::hash_keys::delete(hash, index))?;
                }
                return returned(m, m.resolve(value), destination).map(Some);
            }
            Some(false) => {}
            None => return Ok(Some(Step::Refine { value: test, nil_test: false })),
        }
    }
    match name {
        "__delete" => returned(m, Value::Nil, destination).map(Some),
        "delete" if *block == Value::Nil => returned(m, Value::Nil, destination).map(Some),
        "delete" => missing_block(m, args[0].clone(), block, destination).map(Some),
        _ => absent(m, args, block, destination).map(Some),
    }
}

/// Compare an unknown String key with the finite keys of a local Hash.
/// The inherited Hash operation still has to be selected by the caller.
pub(crate) fn string_membership(
    m: &mut Machine, receiver: &Value, key: &Value,
) -> Result<Option<Value>, Failure> {
    if !matches!(key, Value::Dynamic { types: Types::BYTES | Types::OPTIONAL_BYTES, .. }) {
        return Ok(None);
    }
    let object = m.state.object_ref(receiver)?.clone();
    if object.kind != "Hash" || crate::hash_keys::custom(&object) {
        return Ok(None);
    }
    let mut tests = Vec::with_capacity(object.pairs.len());
    verify_key(m, key)?;
    for (candidate, _) in &object.pairs {
        let candidate = m.materialize(candidate)?;
        if !m.expressions.borrow().literal_bytes(&candidate).is_some_and(|bytes| bytes.is_ascii())
            && !matches!(candidate, Value::Symbol(_) | Value::Integer(_) | Value::Nil | Value::Bool(_))
        {
            return Ok(None);
        }
        verify_key(m, &candidate)?;
        tests.push(equal(m, key, &candidate)?);
    }
    let mut result = Value::Bool(false);
    let mut arena = m.expressions.borrow_mut();
    for test in tests.into_iter().rev() {
        result = arena.select(test, Value::Bool(true), result)?;
    }
    Ok(Some(result))
}

fn verify_key(m: &mut Machine, value: &Value) -> Result<(), Failure> {
    let mut verify = |class| {
        verify(m, class, "hash", false)?;
        verify(m, class, "eql?", false)
    };
    match value {
        Value::Symbol(_) => return verify("Symbol"),
        Value::Integer(_) => return verify("Integer"),
        Value::Class(_) => {
            let owner = m.world.owner(value, &m.state)?;
            crate::dynamic::verify(m, &owner, "hash", false)?;
            return crate::dynamic::verify(m, &owner, "eql?", false);
        }
        _ => {}
    }
    let types = expr::types(value).filter(|types| types.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL)))
        .ok_or("Hash fetch key requires a scalar equality contract")?;
    for (kind, class) in [(Types::NIL, "NilClass"), (Types::BYTES, "String"),
                           (Types::INT, "Integer"), (Types::BOOL, "TrueClass"),
                           (Types::BOOL, "FalseClass")] {
        if types.contains(kind) && !matches!((value, class),
            (Value::Bool(true), "FalseClass") | (Value::Bool(false), "TrueClass")) {
            verify(class)?;
        }
    }
    Ok(())
}

fn equal(m: &Machine, search: &Value, candidate: &Value) -> Result<Value, Failure> {
    if search == candidate || matches!(search, Value::Class(_) | Value::Symbol(_))
        || matches!(candidate, Value::Class(_) | Value::Symbol(_))
    {
        return Ok(Value::Bool(search == candidate));
    }
    let mut arena = m.expressions.borrow_mut();
    if let (Some((left, left_mode)), Some((right, right_mode))) =
        (arena.literal_content(search), arena.literal_content(candidate))
    {
        return Ok(Value::Bool(left == right && (left.is_ascii() || left_mode == right_mode)));
    }
    let types = |value| expr::types(value).ok_or("Hash fetch key type is unavailable");
    let left = types(search)?;
    let right = types(candidate)?;
    if !left.contains(right) {
        return Ok(Value::Bool(false));
    }
    if let (Value::Integer(left), Value::Integer(right)) = (search, candidate) {
        return Ok(Value::Bool(left == right));
    }
    if [search, candidate].iter().any(|value| matches!(value, Value::Integer(n) if n.to_i64().is_none())) {
        return Err("Hash fetch dynamic Integer equality requires bounded keys".into());
    }
    Ok(arena.apply(PureOp::Equal, vec![search.clone(), candidate.clone()], Types::BOOL))
}
