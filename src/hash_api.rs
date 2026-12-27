//! Ordered Hash access and updates over the compiler's two storage layouts.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    expr::{self, Expr, HashLookupKind as Lookup, Types},
    machine::{Machine, Step},
    value::Value,
};

type R<T> = Result<T, Failure>;

impl Lookup {
    fn selector(self) -> &'static str {
        if matches!(self, Self::Assoc | Self::Rassoc) { "eql?" } else { "==" }
    }
}

pub(crate) fn local(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value],
    implicit: bool, destination: usize,
) -> R<Option<Step>> {
    if name == "values_at" && owner == "Hash"
        && crate::collection_equality::known_kind(m, receiver)? == Some("Hash")
    {
        verify(m, owner, name, implicit)?;
        verify(m, owner, "[]", false)?;
        if args.len() > 4096 { return Err(Failure::Budget("Hash values_at exceeds static budget".into())); }
        let mut values = Vec::with_capacity(args.len());
        let caller = m.stack.last().ok_or("Hash values_at caller missing")?.pc;
        for key in args {
            let value = match m.call(receiver.clone(), "[]", vec![key.clone()], Value::Nil, false, vec![], destination)? {
                Step::Call(call) => m.known_callback(call)?,
                Step::Continue => {
                    let frame = m.stack.last_mut().ok_or("Hash values_at caller missing")?;
                    frame.pc = caller;
                    frame.registers[destination].clone()
                }
                _ => return Err("Hash values_at needs source-known lookups".into()),
            };
            values.push(value);
        }
        let array = crate::method_value::array(m, values);
        return returning(m, array, destination);
    }
    let Some(lookup) = lookup(name) else {
        if !matches!(name, "shift" | "rehash" | "replace" | "initialize_copy") {
            return Ok(None);
        }
        if crate::collection_equality::known_kind(m, receiver)? != Some("Hash") {
            return Ok(None);
        }
        verify(m, owner, name, implicit)?;
        return match (name, args) {
            ("shift", []) => {
                crate::runtime_hashes::mutable(m, receiver)?;
                let Some((key, value)) = m.state.object(receiver)?.pairs.first().cloned() else {
                    return returning(m, Value::Nil, destination);
                };
                crate::hash_keys::shift(m, receiver, &key)?;
                let pair = new_pair(m, key, value);
                returning(m, pair, destination)
            }
            ("rehash", []) => {
                crate::runtime_hashes::mutable(m, receiver)?;
                // Scalar keys preserve their equality during the Hash's lifetime.
                // Other keys may need Ruby callbacks and a different order.
                for (key, _) in m.state.object(receiver)?.pairs.clone() {
                    crate::hash_constructor::checked_key(m, &key)?;
                }
                returning(m, receiver.clone(), destination)
            }
            ("replace" | "initialize_copy", [source]) => {
                // On an empty plain Hash a shallow merge copies the ordered
                // entries without changing the identity of the receiver.
                if let Value::Local(id) = source {
                    if owner == "Hash" && m.state.runtime_hashes.contains_key(id)
                        && m.state.heap[id].class == "Hash"
                        && m.state.heap[id].default == Value::Nil
                        && m.state.object(receiver)?.pairs.is_empty()
                        && m.state.object(receiver)?.default == Value::Nil
                    {
                        return crate::runtime_hashes::merge(m, receiver, args, destination);
                    }
                }
                if crate::collection_equality::known_kind(m, source)? != Some("Hash") {
                    if crate::runtime_hashes::identity(m, source).is_some() || matches!(source, Value::Saved(_)) {
                        return Ok(None);
                    }
                    return Err(error("TypeError"));
                }
                crate::runtime_hashes::mutable(m, receiver)?;
                if source != receiver {
                    let source = m.state.object(source)?.clone();
                    m.state = m.state.update(receiver, |target| {
                        target.pairs = source.pairs.clone();
                        target.default = source.default.clone();
                        crate::hash_keys::copy_layout(target, &source);
                    })?;
                }
                returning(m, receiver.clone(), destination)
            }
            _ => Err(error("ArgumentError")),
        };
    };
    if crate::collection_equality::known_kind(m, receiver)? != Some("Hash") {
        return Ok(None);
    }
    verify(m, owner, name, implicit)?;
    let [query] = args else { return Err(error("ArgumentError")) };
    let table = m.state.object(receiver)?.clone();
    for (key, value) in &table.pairs {
        let (left, right) = match lookup {
            Lookup::Assoc => (key, query),
            Lookup::Rassoc | Lookup::Key => (value, query),
            Lookup::HasValue => (query, value),
        };
        let equal = if matches!(left, Value::Local(_)) || matches!(right, Value::Local(_)) {
            let equal = crate::hash_keys::equal(m, left, right, lookup.selector())?;
            if lookup != Lookup::HasValue || m.resolve(&equal).truth_known() != Some(true) {
                crate::hash_keys::table_guard(m, receiver, &table)?;
            }
            equal
        } else {
            crate::collection_equality::known(m, left, right, lookup.selector())?
        };
        match m.resolve(&equal).truth_known() {
            Some(true) => {
                let result = match lookup {
                    Lookup::Assoc | Lookup::Rassoc => new_pair(m, key.clone(), value.clone()),
                    Lookup::Key => key.clone(),
                    Lookup::HasValue => Value::Bool(true),
                };
                return returning(m, result, destination);
            }
            Some(false) => {}
            None => return Ok(Some(Step::Refine { value: equal, nil_test: false })),
        }
    }
    returning(m, if lookup == Lookup::HasValue { Value::Bool(false) } else { Value::Nil }, destination)
}

pub(crate) fn runtime(
    m: &mut Machine, receiver: &Value, owner: &str, hash: &Value, name: &str, args: &[Value],
    implicit: bool, destination: usize,
) -> R<Option<Step>> {
    use crate::runtime_hashes;
    if owner != "Hash" || !(name == "shift" || lookup(name).is_some()) {
        return Ok(None);
    }
    let values = runtime_hashes::value_domain(&m.expressions.borrow(), hash);
    let keys = runtime_hashes::key_domain(&m.expressions.borrow(), hash);
    if !values.subset(Types(15)) {
        return Ok(None);
    }
    verify(m, owner, name, implicit)?;
    let slot = crate::heap_strings::hash_slot(&m.expressions.borrow(), hash);
    if name == "shift" {
        if !args.is_empty() { return Err(error("ArgumentError")); }
        runtime_hashes::mutable(m, receiver)?;
        runtime_hashes::check_frozen(m, hash, "Hash")?;
        runtime_hashes::native_write_target(m, hash)?;
        let (event, result) = {
            let mut arena = m.expressions.borrow_mut();
            let event = arena.nodes.len() as u32;
            let result = arena.fresh(Expr::HashShiftSlot { event, values, keys }, Types::ARRAY.union(Types::NIL));
            crate::heap_strings::annotate(&mut arena, &result, slot);
            (event, result)
        };
        m.iterator_hash_reads.clear();
        return crate::arrays::returning_with_action(m, result, destination, Some(
            runtime_hashes::Action::ShiftHash { event, hash: hash.clone() },
        ));
    }
    let [query] = args else { return Err(error("ArgumentError")) };
    let Some(query_types) = expr::types(query).filter(|types| types.subset(Types(15))) else { return Ok(None) };
    let kind = lookup(name).ok_or("Hash search selector")?;
    let compared = match kind {
        Lookup::Assoc => keys,
        Lookup::Rassoc => values,
        Lookup::Key | Lookup::HasValue => query_types,
    };
    for (domain, _, class) in m.world.runtime_classes.clone().iter() {
        if compared.contains(domain) {
            verify(m, class, kind.selector(), false)?;
        }
    }
    let types = match kind {
        Lookup::Assoc | Lookup::Rassoc => Types::ARRAY.union(Types::NIL),
        Lookup::Key => keys.union(Types::NIL),
        Lookup::HasValue => Types::BOOL,
    };
    let result = {
        let mut arena = m.expressions.borrow_mut();
        let result = arena.fresh(
            Expr::HashSearch { hash: hash.clone(), query: query.clone(), kind, values, keys }, types,
        );
        if matches!(kind, Lookup::Assoc | Lookup::Rassoc) {
            crate::heap_strings::annotate(&mut arena, &result, slot);
        }
        result
    };
    if m.pure_array_callback {
        return returning(m, result, destination);
    }
    let (saved, action) = crate::predicate_values::snapshot(m, result)?;
    crate::arrays::returning_with_action(m, saved, destination, Some(action))
}

fn lookup(name: &str) -> Option<Lookup> {
    Some(match name {
        "assoc" => Lookup::Assoc,
        "rassoc" => Lookup::Rassoc,
        "key" => Lookup::Key,
        "has_value?" | "value?" => Lookup::HasValue,
        _ => return None,
    })
}

fn new_pair(m: &mut Machine, key: Value, value: Value) -> Value {
    let (pair, state) = m.state.allocate("Array", "Array", Default::default(), vec![key, value]);
    m.state = state;
    pair
}

fn error(class: &str) -> Failure {
    Failure::Ruby(Value::error(class))
}
