//! Lower the legacy flatten and Hash comparison routines on checked shapes.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    expr::{self, Expr, PureOp, Types},
    machine::{Machine, Step},
    runtime_hashes,
    value::Value,
};

pub(crate) fn send(
    m: &mut Machine, owner: &str, receiver: &Value, name: &str, args: &[Value],
    implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    match (owner, name) {
        // A String key is a valid substring or Hash lookup, but neither an
        // Array index nor an Integer bit position. Keep the exceptional edge
        // in the same rescue/ensure region as the original send.
        ("Array" | "Integer", "[]") if matches!(args, [key] if expr::types(key) == Some(Types::BYTES))
            && !crate::reflection::presence(&m.world, "String", "to_int")?.0 => {
            verify(m, owner, name, implicit)?;
            Err(crate::array_core::error("TypeError", "no implicit conversion of String into Integer"))
        }
        (_, "inspect" | "to_s") if args.is_empty() && runtime_hashes::collection_origin(m, receiver)
            && matches!(expr::types(receiver), Some(Types::ARRAY | Types::HASH | Types::QUERY_PARAMS | Types::INDIFFERENT_HASH)) =>
            crate::collection_text::runtime(m, owner, name, receiver, implicit, destination),
        ("Array", "==" | "eql?" | "!=") =>
            crate::collection_equality::shared_send(m, receiver, name, args, implicit, destination),
        ("Hash", "to_a" | "flatten") | ("Array", "flatten" | "flatten!") =>
            flatten(m, owner, receiver, name, args, owner == "Hash", implicit, destination),
        (_, "to_a" | "flatten") if crate::collection_equality::known_kind(m, receiver)? == Some("Hash") =>
            flatten(m, owner, receiver, name, args, true, implicit, destination),
        ("Hash", "==" | "!=" | "eql?" | "<" | "<=" | ">" | ">=") =>
            compare(m, receiver, name, args, implicit, destination),
        _ => Ok(None),
    }
}

pub(crate) fn hash_members(
    m: &mut Machine, owner: &str, hash: &Value, name: &str, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    verify(m, owner, name, implicit)?;
    if !args.is_empty() {
        return Err(crate::exceptions::wrong_arguments(args.len(), 0));
    }
    if m.iterator_hash_reads.bound(hash).is_some_and(|keys| keys.is_empty()) {
        let (array, state) = m.state.allocate("Array", "Array", Default::default(), vec![]);
        m.state = state;
        return returning(m, array, destination);
    }
    let result = {
        let mut arena = m.expressions.borrow_mut();
        let keys = name == "keys";
        let values = if keys { runtime_hashes::key_domain(&arena, hash) } else { runtime_hashes::value_domain(&arena, hash) };
        let result = arena.fresh(Expr::HashValues { hash: hash.clone(), values, keys }, Types::ARRAY);
        if !keys {
            if let Some(regions) = arena.heap_regions(hash) {
                let members = regions.hash_values();
                arena.set_heap_regions(&result, members);
            }
        }
        let slot = crate::heap_strings::hash_slot(&arena, hash);
        crate::heap_strings::annotate(&mut arena, &result, slot);
        result
    };
    ordered(m, result, destination)
}

fn flatten(
    m: &mut Machine, owner: &str, receiver: &Value, name: &str, args: &[Value],
    hash: bool, implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let mutating = name == "flatten!";
    let depth = match (name, args) {
        ("to_a", []) => Value::int(0),
        ("to_a", _) | (_, [_, _, ..]) =>
            return Err(Failure::Ruby(Value::error("ArgumentError"))),
        (_, []) => Value::int(if hash { 1 } else { -1 }),
        (_, [value]) if expr::types(value) == Some(Types::INT) => value.clone(),
        _ => return Ok(None),
    };
    let local = crate::collection_equality::known_kind(m, receiver)?.is_some();
    if mutating && !local {
        return Ok(None);
    }
    verify(m, owner, name, implicit)?;
    if hash && name == "flatten" {
        verify(m, owner, "to_a", true)?;
        verify(m, "Array", "flatten", false)?;
    }
    if name != "to_a" {
        verify(m, "Integer", "__to_int", false)?;
        for (selector, implicit) in [("__array_flatten_into", true), ("each", false), ("<<", false)] {
            verify(m, "Array", selector, implicit)?;
        }
    }
    if mutating {
        for selector in ["__core_frozen", "__core_array_replace"] {
            verify(m, "Array", selector, true)?;
        }
        crate::array_edits::mutable(m, receiver)?;
    }

    if local {
        let Ok(depth) = depth.small() else { return Ok(None); };
        if mutating && depth == 0 {
            return returning(m, Value::Nil, destination);
        }
        let source = if hash {
            let entries = m.state.object(receiver)?.pairs.clone();
            let pairs = entries.into_iter().map(|(key, value)| new_array(m, vec![key, value])).collect();
            new_array(m, pairs)
        } else {
            receiver.clone()
        };
        if depth != 0 && !m.pure_array_callback {
            if let Some(step) = flatten_shared_child(m, &source, depth, mutating, destination)? {
                return Ok(Some(step));
            }
        }
        let mut items = Vec::new();
        let changed = crate::arrays::flatten(m, &source, depth, &mut Vec::new(), &mut items)?;
        let value = if mutating {
            if !changed {
                return returning(m, Value::Nil, destination);
            }
            m.state = m.state.replace_data(receiver, items)?;
            receiver.clone()
        } else {
            new_array(m, items)
        };
        return returning(m, value, destination);
    }

    let source = if hash {
        let Some((_, storage)) = runtime_hashes::identity(m, receiver) else { return Ok(None) };
        let mut arena = m.expressions.borrow_mut();
        let values = runtime_hashes::value_domain(&arena, &storage);
        if !values.subset(Types(15)) {
            return Ok(None);
        }
        let keys = runtime_hashes::key_domain(&arena, &storage);
        arena.fresh(Expr::HashPairs { hash: storage, values, keys }, Types::ARRAY)
    } else if let Some(storage) = runtime_hashes::shared_array(m, receiver) {
        storage
    } else if expr::types(receiver) == Some(Types::ARRAY) {
        receiver.clone()
    } else {
        return Ok(None);
    };

    let (element, pair) = {
        let arena = m.expressions.borrow();
        let pair = arena.element_pair(&source);
        (arena.element(&source), pair)
    };
    if !element.is_some_and(|(types, _)| types.subset(Types(15))) &&
        !pair.is_some_and(|[a,b]| a.0.union(b.0).subset(Types(15))) {
        return Ok(None);
    }
    let depth = if pair.is_none() {
        // A scalar Array has the same result for every Integer depth.
        0
    } else if let Ok(n) = depth.small() {
        u8::from(n != 0)
    } else {
        let zero = m.expressions.borrow_mut().apply(PureOp::Equal, vec![depth, Value::int(0)], Types::BOOL);
        match crate::branch_facts::known(m, &zero) {
            Some(zero) => u8::from(!zero),
            None => return Ok(Some(Step::Refine { value: zero, nil_test: false })),
        }
    };
    if depth != 0 || pair.is_none() {
        let scalars = pair.map_or_else(|| element.unwrap().0, |[a,b]| a.0.union(b.0));
        for (domain, _, class) in m.world.runtime_classes.clone().iter() {
            if scalars.contains(domain) && crate::reflection::presence(&m.world, class, "to_ary")?.0 {
                return Ok(None);
            }
        }
    }
    let result = if hash && depth == 0 {
        source
    } else {
        m.expressions.borrow_mut().fresh(Expr::Flatten { value: source, depth }, Types::ARRAY)
    };
    ordered(m, result, destination)
}

/// A one-element wrapper around a shared Array can flatten to a shallow copy.
/// Snapshot its current elements together before later writes through any alias.
fn flatten_shared_child(m: &mut Machine, source: &Value, depth: i64, mutating: bool, destination: usize)
    -> Result<Option<Step>, Failure>
{
    let [child] = m.state.object(source)?.data.as_slice() else { return Ok(None) };
    let child = m.resolve(child);
    let Some(array) = runtime_hashes::shared_array(m, &child) else { return Ok(None) };
    if m.world.owner(&child, &m.state)? != "Array" { return Ok(None); }
    let elements = runtime_hashes::array_domain(m, &array);
    if depth != 1 && elements == Types::INSTANCE {
        let class = crate::arrays::objects::live::element_class(m, &array)?;
        verify(m, &class, "__array_try_to_ary", true)?;
        if m.world.ancestors(&class)?.iter().any(|name| name == "Array")
            || crate::reflection::presence(&m.world, &class, "to_ary")?.0 { return Ok(None); }
    } else if depth != 1 {
        if !elements.subset(Types(15)) { return Ok(None); }
        for (domain, _, class) in m.world.runtime_classes.clone().iter() {
            if elements.contains(domain) {
                verify(m, class, "__array_try_to_ary", true)?;
                if crate::reflection::presence(&m.world, class, "to_ary")?.0 { return Ok(None); }
            }
        }
    }
    if mutating || elements == Types::INSTANCE {
        // One nested Array always changes flatten!, even if it was empty.
        // Promote the original outer header so that aliases follow the edit.
        let (copy, action) = runtime_hashes::copy_shared_array(m, array);
        let result = if mutating {
            m.state.runtime_arrays.insert(source.local()?, copy);
            source.clone()
        } else { copy };
        return crate::arrays::returning_with_action(m, result, destination, Some(action));
    }
    if let Some(count) = m.array_facts.length(&array).filter(|n| *n <= usize::from(u8::MAX) + 1) {
        let (items, read) = runtime_hashes::destructure(m, array, count);
        let copy = new_array(m, items);
        return crate::arrays::returning_with_action(m, copy, destination, Some(read));
    }
    let copy = m.expressions.borrow_mut().fresh(Expr::Flatten { value: array, depth: 0 }, Types::ARRAY);
    ordered(m, copy, destination)
}

fn compare(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value],
    implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let [other] = args else { return Ok(None) };
    let relation = match name {
        "<" | ">" => 2,
        "<=" | ">=" => 1,
        _ => 0,
    };
    let (left, right) = if matches!(name, ">" | ">=") { (other, receiver) } else { (receiver, other) };
    if relation != 0 && crate::collection_equality::known_kind(m, left)? == Some("Hash")
        && crate::collection_equality::known_kind(m, right)? == Some("Hash")
        && m.world.owner(other, &m.state)? == "Hash"
    {
        verify_comparison(m, name, implicit)?;
        let equal = crate::collection_equality::known_subset(m, left, right, relation == 2)?;
        return returning(m, equal, destination);
    }
    let l = runtime_hashes::identity(m, left);
    let r = runtime_hashes::identity(m, right);
    if l.is_none() && r.is_none() {
        return Ok(None);
    }
    let Some((left, left_types)) = comparison_storage(m, left, l)? else {
        return Ok(None);
    };
    let Some((right, right_types)) = comparison_storage(m, right, r)? else {
        return Ok(None);
    };
    let values = left_types.union(right_types);
    verify_comparison(m, name, implicit)?;
    let comparison = if name == "eql?" { "eql?" } else { "==" };
    for (domain, _, class) in m.world.runtime_classes.clone().iter() {
        if values.contains(domain) {
            verify(m, class, comparison, false)?;
        }
    }
    for owner in ["String", "NilClass"] {
        verify(m, owner, "hash", false)?;
        verify(m, owner, "eql?", false)?;
    }
    let mut arena = m.expressions.borrow_mut();
    let result = arena.apply(PureOp::HashCompare { mode: relation }, vec![left, right], Types::BOOL);
    let result = if name == "!=" {
        arena.apply(PureOp::Not, vec![result], Types::BOOL)
    } else {
        result
    };
    drop(arena);
    ordered(m, result, destination)
}

fn comparison_storage(
    m: &mut Machine, value: &Value, runtime: Option<(String, Value)>,
) -> Result<Option<(Value, Types)>, Failure> {
    if let Some((owner, storage)) = runtime {
        let values = runtime_hashes::value_domain(&m.expressions.borrow(), &storage);
        return Ok((owner == "Hash" && values.subset(Types(15))).then_some((storage, values)));
    }
    if crate::collection_equality::known_kind(m, value)? != Some("Hash")
        || m.world.owner(value, &m.state)? != "Hash"
    {
        return Ok(None);
    }
    let entries = m.state.object(value)?.pairs.clone();
    let mut pairs = Vec::with_capacity(entries.len());
    let mut types = Types(0);
    for (key, value) in entries {
        let key = m.materialize(&key)?;
        let value = m.materialize(&value)?;
        let Some(value_types) = expr::types(&value).filter(|types| types.subset(Types(15))) else {
            return Ok(None);
        };
        if !expr::types(&key).is_some_and(|types| types.subset(Types::OPTIONAL_BYTES)) {
            return Ok(None);
        }
        types = types.union(value_types);
        let pair = m.expressions.borrow_mut().intern(
            Expr::ArrayLiteral { items: vec![key, value] }, Types::ARRAY,
        );
        pairs.push(pair);
    }
    let mut arena = m.expressions.borrow_mut();
    let entries = arena.intern(Expr::ArrayLiteral { items: pairs }, Types::ARRAY);
    let table = arena.fresh(Expr::HashFromPairs { pairs: entries }, Types::HASH);
    Ok(Some((table, types)))
}

fn verify_comparison(m: &mut Machine, name: &str, implicit: bool) -> Result<(), Failure> {
    verify(m, "Hash", name, implicit)?;
    if name == "!=" {
        verify(m, "Hash", "==", false)?;
    }
    if matches!(name, "<" | ">" | "<=" | ">=") {
        verify(m, "Hash", "__core_hash_size", true)?;
        verify(m, "Hash", "__core_hash_subset?", true)?;
        verify(m, "Integer", name, false)?;
        if m.contracts.is_some() {
            let entry = format!("Hash#{name}");
            let rid = m.world.snapshot["core_methods"][entry].as_u64()
                .ok_or("canonical Hash comparison body missing")?;
            let expected = Value::Class("Hash".into());
            if m.world.resolve_constant(rid, "Hash", None)? != expected {
                return Err("Hash comparison constant changed".into());
            }
            let owner = m.world.owner(&expected, &m.state)?;
            verify(m, &owner, "===", false)?;
        }
    }
    Ok(())
}

fn new_array(m: &mut Machine, items: Vec<Value>) -> Value {
    let (value, state) = m.state.allocate("Array", "Array", Default::default(), items);
    m.state = state;
    value
}

fn ordered(m: &mut Machine, result: Value, destination: usize) -> Result<Option<Step>, Failure> {
    if m.pure_array_callback {
        return returning(m, result, destination);
    }
    let (value, action) = crate::predicate_values::snapshot(m, result)?;
    crate::arrays::returning_with_action(m, value, destination, Some(action))
}
