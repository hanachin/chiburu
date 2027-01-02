//! Analyze key comparison in local Hashes, including indexed key callbacks.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    expr::{self, Types},
    hash_index::{Bucket, Index},
    machine::{Call, Machine, Step},
    value::Value,
};
use num_traits::ToPrimitive;
use std::rc::Rc;

mod rehash;
pub(crate) use rehash::protected_send;
use rehash::rehash;

type R<T> = Result<T, Failure>;

/// Prove that the only observation of a fresh Hash or nil is `&.[](key)`.
/// Both a missing key and an absent receiver yield nil. A producer can thus
/// supply a single-entry Hash containing the projected value, even when nil.
/// Execute the actual guard and send so exception and join PCs stay intact.
pub(crate) fn optional_lookup_key(m: &mut Machine, destination: usize) -> Option<Value> {
    use crate::opcode::Opcode::*;
    let frame = m.stack.last()?;
    let start = frame.pc + 1;
    let join = start + 4;
    let rows = frame.record.instructions.get(start..join)?;
    let [copy, guard, key, send] = rows else { return None };
    let (Move, [temp, result]) = (&copy.op, copy.args.as_ref()) else { return None };
    let (JumpNil, [test, _]) = (&guard.op, guard.args.as_ref()) else { return None };
    let (Send, [base, selector, 1]) = (&send.op, send.args.as_ref()) else { return None };
    if !frame.flow.valid || destination < frame.record.nlocals
        || *result as usize != destination || base != result || test != temp
        || result.checked_add(1)? != *temp || frame.flow.targets[start + 1] != Some(join)
        || frame.record.symbols.get(*selector as usize)? != "[]"
        || rows.iter().any(|row| row.core_fixed.is_some() || row.core_operation.is_some()
            || row.aot_jump_target.is_some())
        || m.register_liveness(frame)?.before.get(join)?.bit(*temp as u64)
    { return None; }
    let value = match (&key.op, key.args.as_ref()) {
        (LoadSymbol, [dest, index]) if dest == temp =>
            Value::Symbol(frame.record.symbols.get(*index as usize)?.as_str().into()),
        (Move, [dest, source]) if dest == temp && source != temp && source != result =>
            m.resolve(frame.registers.get(*source as usize)?),
        _ => return None,
    };
    for name in ["[]", "default"] {
        if m.world.lookup("Hash", name, false, true, false, None).ok()?.is_some() {
            return None;
        }
        verify(m, "Hash", name, false).ok()?;
    }
    Some(value)
}

// mruby's inline table compares the lookup key against entries in order.
pub(crate) const INLINE_CAPACITY: usize = 16;
const KEY_CODES: &str = "$key_codes";
const ENTRY_CAPACITY: &str = "$entry_capacity";
const USED_ENTRIES: &str = "$used_entries";
const CLEAR_EPOCH: &str = "$hash_clear_epoch";
const REPLACE_EPOCH: &str = "$hash_replace_epoch";
pub(crate) const PROBE_INTERRUPTED: &str = "$interrupted_hash_index";
const REHASHING: &str = "$hash_rehash_active";
pub(crate) const REBUILDING: &str = "$hash_index_rebuilding";

// These numeric slots describe the physical Hash table, without Ruby references.
fn table_counter(name: &str, value: &Value) -> bool {
    matches!(name, ENTRY_CAPACITY | USED_ENTRIES | CLEAR_EPOCH | REPLACE_EPOCH)
        && matches!(value, Value::Integer(_))
}

pub(crate) fn stable_table_metadata(object: &crate::state::Instance) -> bool {
    object.site.iter().all(|(name, value)| table_counter(name, value))
}

pub(crate) fn rebuilding(m: &Machine, receiver: &Value) -> bool {
    receiver.local().ok().and_then(|id| m.state.heap.get(&id))
        .is_some_and(|object| object.site.contains_key(REHASHING))
}

pub(crate) fn clear(object: &mut crate::state::Instance) {
    let epoch = object.site.get(CLEAR_EPOCH).and_then(|value| value.small().ok()).unwrap_or(0);
    object.site.insert(CLEAR_EPOCH.into(), Value::int(epoch + 1));
    for field in [PROBE_INTERRUPTED, REHASHING, REBUILDING, STORED_CODES] { object.site.shift_remove(field); }
    object.site.shift_remove(KEY_CODES);
    object.site.shift_remove(STORED_CODES);
    object.site.shift_remove(ENTRY_CAPACITY);
    object.site.shift_remove(USED_ENTRIES);
    object.hash_indexed = false;
    object.hash_index = None;
    object.pairs.clear();
}

pub(crate) fn delete(object: &mut crate::state::Instance, pos: usize) {
    let (key, _) = object.pairs.remove(pos);
    if let Some(index) = &mut object.hash_index { Rc::make_mut(index).delete(pos); }
    if object.site.contains_key(KEY_CODES) {
        if let Some(Value::Sequence(codes)) = object.site.get_mut(STORED_CODES) {
            Rc::make_mut(codes).retain(|code| !matches!(code, Value::Record(_, fields) if fields[0] == key));
        }
    }
}

pub(crate) fn table_guard(m: &Machine, receiver: &Value, original: &crate::state::Instance) -> R<()> {
    let current = m.state.object(receiver)?;
    if std::ptr::eq(current, original) { return Ok(()); }
    if current.site.get(CLEAR_EPOCH) != original.site.get(CLEAR_EPOCH) {
        if !original.pairs.is_empty() && current.pairs.is_empty() {
            return Err(Failure::Ruby(Value::error_with_message("RuntimeError", Value::text("hash modified"))));
        }
        return Err("Hash comparison may have replaced the active storage".into());
    }
    if current.pairs != original.pairs || current.hash_indexed != original.hash_indexed {
        return Err("Hash comparison changed the active table".into());
    }
    Ok(())
}

pub(crate) fn special_key(key: &Value) -> bool {
    matches!(key, Value::Local(_) | Value::Float(_))
}

pub(crate) fn custom(object: &crate::state::Instance) -> bool {
    object.site.contains_key(KEY_CODES) || object.pairs.iter().any(|(key, _)| special_key(key))
}

pub(crate) fn copy_layout(target: &mut crate::state::Instance, source: &crate::state::Instance) {
    if target.hash_index.is_some() {
        let epoch = target.site.get(REPLACE_EPOCH).and_then(|value| value.small().ok()).unwrap_or(0);
        target.site.insert(REPLACE_EPOCH.into(), Value::int(epoch + 1));
    }
    for field in [KEY_CODES, STORED_CODES, ENTRY_CAPACITY, USED_ENTRIES] {
        target.site.shift_remove(field);
        if let Some(value) = source.site.get(field) { target.site.insert(field.into(), value.clone()); }
    }
    target.hash_indexed = source.hash_indexed;
    target.hash_index = source.hash_index.clone();
}

pub(crate) fn literal_key(m: &Machine, value: &Value) -> Option<Vec<u8>> {
    let value = m.resolve(value);
    if let Value::Saved(id) = value {
        let object = m.world.objects.get(&id)?;
        if object["kind"] != "String" || object["frozen"] != true || !object["singleton_class"].is_null()
            || object.get("class").is_some_and(|class| class != "String")
            || m.state.world_ivars.contains_key(&Value::Saved(id))
            || m.state.forbidden_saved_reads.contains(&Value::Saved(id))
        {
            return None;
        }
        return crate::value::unhex(object["bytes"].as_str()?).ok();
    }
    m.expressions.borrow().literal_bytes(&value)
}

/// A plain Hash compares String contents and copies an unfrozen String on
/// insertion. Neither operation can expose the caller's key when comparison
/// and default callbacks are absent. Record the snapshot read so a caller
/// that already changed the key cannot reuse this recursive specialization.
pub(crate) fn snapshot_string_key(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value], implicit: bool,
) -> Option<Value> {
    let key @ Value::Saved(id) = (match (name, args) {
        ("[]", [key]) | ("[]=", [key, _]) => key,
        _ => return None,
    }) else { return None };
    let string = m.world.objects.get(id)?;
    if string["kind"] != "String" || string["frozen"] != false
        || string.get("class").is_some_and(|class| class != "String")
        || !string["singleton_class"].is_null()
        || !string["ivars"].is_null() && !string["ivars"].as_object().is_some_and(|a| a.is_empty())
        || m.state.world_ivars.contains_key(key) || m.state.aliases.contains_key(key)
        || m.state.forbidden_saved_reads.contains(key)
    {
        return None;
    }
    let (bytes, mode) = crate::saved::string_content(string).ok()?;
    if mode != expr::Encoding::Utf8 { return None; }
    if let Value::Local(id) = receiver {
        // A promoted Hash retains its original dispatch and default metadata,
        // while its entries can only be accessed through runtime operations.
        let table = if m.state.runtime_hashes.contains_key(id) {
            m.state.heap.get(id)?
        } else {
            m.state.object_ref(receiver).ok()?
        };
        if table.kind != "Hash" || table.class != "Hash" || table.default != Value::Nil
            || table.site.contains_key(crate::class_objects::SINGLETON_SLOT) || custom(table) {
            return None;
        }
    } else if crate::runtime_hashes::identity(m, receiver)?.0 != "Hash" {
        return None;
    }
    if m.world.owner(receiver, &m.state).ok()? != "Hash" { return None; }
    for (class, method, visibility) in [
        ("Hash", name, implicit), ("Hash", "default", false),
        ("String", "hash", false), ("String", "eql?", false),
    ] {
        if !crate::exception_union::intrinsic(m, class, method, visibility).ok()? { return None; }
    }
    Some(Value::Bytes(bytes.into()))
}

/// Reduce a checked source accessor to the key passed to Hash itself.
/// The value in an assignment is opaque to the verified key normalizer.
pub(crate) fn access_key(m: &mut Machine, class: &str, key: Value, selector: &str) -> Option<Value> {
    match class {
        "Hash" => {
            verify(m, class, selector, false).ok()?;
            Some(key)
        }
        _ => crate::hash_delegate_prefix::access_key(m, class, selector, &key),
    }
}

/// A small plain Hash lookup can stay in the current analysis step if
/// every possible key has the same result. Dispatch still runs the send.
pub(crate) fn read_ready(m: &mut Machine, receiver: &Value, key: &Value, implicit: bool) -> bool {
    if m.contracts.is_none() || m.native_frame.is_some() || m.projection_capture.is_some()
        || !m.world.dispatch_unchanged()
        || matches!(receiver, Value::Local(id) if m.iterator_append_target == Some(*id))
    {
        return false;
    }
    let scalar = |value: &Value| matches!(
        value, Value::Class(_) | Value::Integer(_) | Value::Symbol(_),
    );
    let alternatives = crate::class_union::read(key);
    if alternatives.is_none() && !scalar(key) {
        return false;
    }
    if let Value::Saved(id) = receiver {
        let Some(object) = m.world.objects.get(id) else { return false };
        if !m.fresh_strings || !object["singleton_class"].is_null()
            || object["entries"].as_array().is_none_or(|entries| entries.len() > 16)
        {
            return false;
        }
    }
    if m.world.owner(receiver, &m.state).ok().as_deref() != Some("Hash") {
        return false;
    }
    let Ok(table) = crate::saved::activation_collection(&m.state, &m.world, receiver, "Hash", true)
        else { return false };
    if table.class != "Hash" || table.default != Value::Nil || table.pairs.len() > 16
        || custom(&table) || !table.pairs.iter().all(|(key, _)| scalar(key))
    {
        return false;
    }
    if let Some(alternatives) = alternatives {
        let variants = alternatives.possible(m);
        if !variants.iter().all(|(_, key)| scalar(key)) { return false; }
        let mut results = variants.iter().map(|(_, key)| {
            table.pairs.iter().find(|(candidate, _)| candidate == *key)
                .map_or(&table.default, |(_, value)| value)
        });
        let Some(first) = results.next() else { return false };
        if !results.all(|value| value == first) { return false; }
    }
    matches!(m.world.lookup("Hash", "[]", implicit, true, false, None), Ok(None))
        && verify(m, "Hash", "[]", implicit).is_ok()
        && matches!(m.world.lookup("Hash", "default", false, true, false, None), Ok(None))
        && verify(m, "Hash", "default", false).is_ok()
}

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value], block: &Value,
    implicit: bool, destination: usize,
) -> R<Option<Step>> {
    if name == "rehash" && crate::collection_equality::known_kind(m, receiver)? == Some("Hash") {
        verify(m, owner, name, implicit)?;
        if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
        rehash(m, receiver)?;
        return returning(m, receiver.clone(), destination);
    }
    if !matches!(name, "[]" | "[]=" | "store" | "fetch" | "delete" | "__delete"
        | "key?" | "has_key?" | "include?" | "member?")
        || crate::collection_equality::known_kind(m, receiver)? != Some("Hash")
    {
        return Ok(None);
    }
    let Some(key) = args.first() else { return Ok(None) };
    let object = m.state.object(receiver)?;
    let track_growth = matches!(name, "store" | "[]=") && object.pairs.len() == INLINE_CAPACITY
        && !object.hash_indexed && supported_key(m, key);
    let dispatch_default = name == "[]" && (object.class != "Hash" || object.site.contains_key(crate::class_objects::SINGLETON_SLOT))
        && m.world.lookup(owner, "default", true, true, true, None)?.is_some_and(|(rid, _, entry)|
            m.world.snapshot["core_methods"][entry].as_u64() != Some(rid));
    // A second store can raise before it publishes the Array. Publish at
    // the first assignment to a carried slot, so both normal and exceptional
    // successors observe the same reference, even through other aliases.
    let carried = matches!((name, args), ("[]=" | "store", [_, Value::Dynamic { types: Types::ARRAY, .. }]))
        && m.iterator_local_start.is_some_and(|start| matches!(receiver, Value::Local(id) if *id < start))
        && crate::symbolic::join::field_table(object)
        && crate::branch_facts::symbol(m, key).is_some_and(|name|
            object.pairs.iter().any(|(k, v)| matches!(k, Value::Symbol(key) if key == &name)
                && matches!(m.expressions.borrow().ordered_result(v), Some(expr::Expr::HandlerValue {
                    shared_heap_read: true, element: Some(_), ..
                }))));
    // A small Hash has no index. Give a dynamic Symbol the same
    // equality proof as an indexed lookup before dispatching the store.
    let known_entry = matches!(name, "[]=" | "store")
        && matches!(key, Value::Dynamic { types: Types::SYMBOL, .. })
        && crate::branch_facts::symbol(m, key).is_some()
        && crate::symbolic::join::field_table(object);
    if !known_entry && !carried && !track_growth && !dispatch_default && !special_key(key) && !custom(object) {
        return Ok(None);
    }
    let literal = crate::branch_facts::checked_symbol(m, key)?.map(Value::Symbol);
    let key = literal.as_ref().unwrap_or(key);
    verify(m, owner, name, implicit)?;
    // These Ruby methods can compare the same key twice. Keep the calls to
    // their predicates, lookups, and fallback blocks in source order.
    if matches!(name, "fetch" | "delete") {
        let entry = format!("Hash#{name}");
        let rid = m.world.snapshot["core_methods"][&entry].as_u64()
            .ok_or("missing canonical Hash access body")?;
        return Ok(Some(Step::Call(Call {
            rid, receiver: receiver.clone(), args: args.to_vec(), closure: Value::Nil,
            block: block.clone(), entry: Some(entry), keywords: vec![], destination,
        })));
    }
    let set = matches!(name, "[]=" | "store");
    let delete = name == "__delete";
    if args.len() != if set { 2 } else { 1 } {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    }
    if set || delete {
        crate::runtime_hashes::mutable(m, receiver)?;
    }
    if set {
        let value = args[1].clone();
        if carried {
            if let Some((shared, allocation)) = crate::structured_lower::stored_split(m, &value)
                .or_else(|| crate::structured_lower::mapped_items(m, &value)
                    .map(|items| crate::structured_lower::share_map(m, value.clone(), items)))
            {
                insert(m, receiver, key, shared.clone())?;
                returning(m, shared, destination)?;
                return Ok(Some(Step::IteratorHash(crate::runtime_hashes::Action::Materialize {
                    allocations: vec![allocation],
                })));
            }
        }
        insert(m, receiver, key, value.clone())?;
        return returning(m, value, destination);
    }
    let pos = find(m, receiver, key)?;
    if matches!(name, "key?" | "has_key?" | "include?" | "member?") {
        return returning(m, Value::Bool(pos.is_some()), destination);
    }
    if let Some(pos) = pos {
        let value = m.state.object(receiver)?.pairs[pos].1.clone();
        if delete {
            crate::runtime_hashes::mutable(m, receiver)?;
            m.state = m.state.update(receiver, |hash| self::delete(hash, pos))?;
        }
        return returning(m, value, destination);
    }
    match name {
        "[]" => m.call(receiver.clone(), "default", vec![key.clone()], Value::Nil, false, vec![], destination).map(Some),
        _ => returning(m, Value::Nil, destination),
    }
}

/// Build a literal whose keys use scalar comparison, preserving insertion order and key identity.
pub(crate) fn build_scalar_literal(m: &mut Machine, inputs: Vec<(Value, Value)>) -> R<Value> {
    debug_assert!(inputs.iter().all(|(key, _)| !special_key(key)));
    let capacity = inputs.len();
    let indexed = inputs.len() > INLINE_CAPACITY;
    let mut pairs: Vec<(Value, Value)> = vec![];
    for (key, value) in inputs {
        let content = m.expressions.borrow().literal_content(&key);
        let key = if content.is_some() && !crate::string_mutability::frozen(m, &key) {
            let key = m.expressions.borrow_mut().fresh_copy(key);
            m.state.frozen_bytes.insert(key.clone());
            key
        } else {
            key
        };
        if let Some(p) = pairs.iter_mut().find(|(k, _)| {
            k == &key
                || content.as_ref().is_some_and(|(b, e)| {
                    m.expressions.borrow().literal_content(k).is_some_and(
                        |(other, mode)| other == *b && (b.is_ascii() || mode == *e),
                    )
                })
        }) {
            p.1 = value
        } else {
            pairs.push((key, value))
        }
    }
    let (v, s) = m.state.allocate("Hash", "Hash", Default::default(), vec![]);
    m.state = s.update(&v, |o| {
        o.pairs = pairs;
        o.hash_indexed = indexed;
    })?;
    finish_scalar_table(m, &v, capacity)?;
    Ok(v)
}

pub(crate) fn build(m: &mut Machine, owner: &str, pairs: Vec<(Value, Value)>, capacity: usize) -> R<Value> {
    let (hash, state) = m.state.allocate(owner, "Hash", Default::default(), vec![]);
    m.state = state;
    if capacity > INLINE_CAPACITY {
        seed(m, &hash, buckets_for(capacity), capacity)?;
    }
    for (key, value) in pairs {
        let key = m.materialize(&key)?;
        insert(m, &hash, &key, value)?;
    }
    Ok(hash)
}

fn supported_key(m: &Machine, key: &Value) -> bool {
    special_key(key)
        || matches!(key, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Symbol(_) | Value::Class(_))
        || m.expressions.borrow().literal_content(key).is_some()
}

pub(crate) fn find(m: &mut Machine, receiver: &Value, key: &Value) -> R<Option<usize>> {
    let literal = crate::branch_facts::symbol(m, key).map(Value::Symbol);
    let key = literal.as_ref().unwrap_or(key);
    let code = lookup_code(m, receiver, key)?;
    find_with_code(m, receiver, key, code)
}

/// Read and rebuild use exactly the same bucket walk. A tombstone never ends
/// a search; an empty bucket does, without invoking the Ruby comparator.
fn probe_entries(index: &Index, code: u32, mut matches: impl FnMut(usize) -> R<bool>) -> R<Option<usize>> {
    for (_, bucket) in index.probes(code) {
        match bucket {
            Bucket::Empty => return Ok(None),
            Bucket::Entry(pos) if matches(pos)? => return Ok(Some(pos)),
            _ => {}
        }
    }
    Err("Hash index has no empty bucket".into())
}

fn find_in_index(
    m: &mut Machine, hash: &Value, key: &Value, object: &crate::state::Instance, index: &Index, code: u32,
) -> R<Option<usize>> {
    probe_entries(index, code, |pos| {
        let same = equal(m, key, &object.pairs[pos].0, "eql?")?;
        if matches!(key, Value::Local(_)) { probe_guard(m, hash, object)?; }
        m.resolve(&same).truth_known().ok_or("Hash key needs known equality".into())
    })
}

fn find_with_code(m: &mut Machine, receiver: &Value, key: &Value, code: Option<u32>) -> R<Option<usize>> {
    if !supported_key(m, key) {
        return Err(format!("inline Hash key requires a modeled Ruby value ({:?})", expr::types(key)).into());
    }
    let object = m.state.object_ref(receiver)?.clone();
    if let (Some(index), Some(code)) = (&object.hash_index, code) {
        return find_in_index(m, receiver, key, &object, index, code);
    }
    for (pos, (stored, _)) in object.pairs.iter().enumerate() {
        let same = if object.hash_indexed && special_key(key) {
            let same = stable_index_comparison(m, key, stored)?;
            if same && !matches!((code, stored_code(&object, stored)?),
                (Some(query), Some(existing)) if query == existing) {
                return Err("Hash key comparison depends on bucket collisions".into());
            }
            same
        } else {
            let same = equal(m, key, stored, "eql?")?;
            let same = m.resolve(&same).truth_known().ok_or("Hash key needs known equality")?;
            table_guard(m, receiver, &object)?;
            same
        };
        if same {
            return Ok(Some(pos));
        }
    }
    Ok(None)
}

pub(crate) fn insert(m: &mut Machine, receiver: &Value, key: &Value, value: Value) -> R<()> {
    crate::runtime_hashes::mutable(m, receiver)?;
    let literal = crate::branch_facts::symbol(m, key).map(Value::Symbol);
    let key = literal.as_ref().unwrap_or(key);
    prepare_insert(m, receiver)?;
    let mut code = lookup_code(m, receiver, key)?;
    let mut pos = find_with_code(m, receiver, key, code)?;
    let object = m.state.object(receiver)?;
    if pos.is_none() && !object.hash_indexed && object.pairs.len() == INLINE_CAPACITY {
        seed(m, receiver, buckets_for(INLINE_CAPACITY + 1), INLINE_CAPACITY)?;
        code = lookup_code(m, receiver, key)?;
        pos = find_with_code(m, receiver, key, code)?;
    }
    if let Some(pos) = pos {
        m.state = m.state.update(receiver, |hash| hash.pairs[pos].1 = value)?;
        return Ok(());
    }
    let key = m.materialize(key)?;
    let literal = m.expressions.borrow().literal_content(&key).is_some();
    let key = if literal && !crate::string_mutability::frozen(m, &key) {
        let copy = m.expressions.borrow_mut().fresh_copy(key);
        crate::string_mutability::intrinsically_frozen(m, &copy);
        copy
    } else {
        key
    };
    m.state = m.state.update(receiver, |hash| {
        if let Some(used) = slot(hash, USED_ENTRIES) {
            let capacity = slot(hash, ENTRY_CAPACITY).unwrap();
            if capacity == used {
                hash.site.insert(ENTRY_CAPACITY.into(), Value::int(next_capacity(used) as i64));
            }
            hash.site.insert(USED_ENTRIES.into(), Value::int((used + 1) as i64));
        }
        if let (Some(index), Some(code)) = (&mut hash.hash_index, bucket_code(m, &key, code)) {
            Rc::make_mut(index).place(code, hash.pairs.len());
        } else {
            hash.hash_index = None;
        }
        if hash.hash_indexed && special_key(&key) { save_code(hash, &key, code); }
        hash.pairs.push((key, value));
    })?;
    Ok(())
}

fn slot(object: &crate::state::Instance, name: &str) -> Option<usize> {
    object.site.get(name).and_then(|value| value.small().ok()).map(|value| value as usize)
}

fn next_capacity(size: usize) -> usize {
    (size * 6 / 5 + 6).min(size + u16::MAX as usize)
}

fn prepare_insert(m: &mut Machine, hash: &Value) -> R<()> {
    let object = m.state.object(hash)?;
    let Some(width) = slot(object, KEY_CODES) else { return Ok(()) };
    let capacity = slot(object, ENTRY_CAPACITY).ok_or("indexed Hash entry capacity missing")?;
    let used = slot(object, USED_ENTRIES).ok_or("indexed Hash entry count missing")?;
    let size = object.pairs.len();
    if size >= width / 4 * 3 {
        seed(m, hash, width * 2, capacity)?;
    } else if size != used {
        if used >= width - 2 {
            seed(m, hash, width, capacity.min(next_capacity(size)))?;
        } else if used == capacity {
            if size <= INLINE_CAPACITY {
                m.state = m.state.update(hash, |object| {
                    for field in [KEY_CODES, STORED_CODES, ENTRY_CAPACITY, USED_ENTRIES] {
                        object.site.shift_remove(field);
                    }
                    object.hash_indexed = false;
                    object.hash_index = None;
                })?;
            } else if next_capacity(size) <= capacity {
                seed(m, hash, width, next_capacity(size))?;
            }
        }
    }
    Ok(())
}

pub(crate) fn shift(m: &mut Machine, receiver: &Value, key: &Value) -> R<()> {
    if m.state.object(receiver)?.hash_indexed && special_key(key) {
        let code = lookup_code(m, receiver, key)?;
        let object = m.state.object(receiver)?;
        // Indexed shift scans a full cycle to locate entry zero. Only the
        // fallback without bucket positions needs the old code to match.
        let found = match (&object.hash_index, code) {
            (Some(index), Some(code)) => index.probes(code).any(|(_, bucket)| bucket == Bucket::Entry(0)),
            _ => code.is_some() && stored_code(object, key)? == code,
        };
        if !found {
            return Err("indexed Hash shift needs an unchanged key hash".into());
        }
    }
    m.state = m.state.update(receiver, |hash| delete(hash, 0))?;
    Ok(())
}

const STORED_CODES: &str = "$stored_key_codes";

fn buckets_for(capacity: usize) -> usize {
    let width = capacity.next_power_of_two();
    if capacity > width / 4 * 3 { width * 2 } else { width }
}

fn save_code(object: &mut crate::state::Instance, key: &Value, code: Option<u32>) {
    let codes = object.site.entry(STORED_CODES.into()).or_insert_with(|| Value::Sequence(Rc::new(vec![])));
    let Value::Sequence(codes) = codes else { unreachable!("stored key codes") };
    Rc::make_mut(codes).push(Value::Record(STORED_CODES.into(), Rc::new(vec![key.clone(), code.map_or(Value::Nil, |code| Value::int(code.into()))])));
}

fn stored_code(object: &crate::state::Instance, key: &Value) -> R<Option<u32>> {
    if !special_key(key) {
        return Ok(None);
    }
    if let Some(Value::Sequence(codes)) = object.site.get(STORED_CODES) {
        for row in codes.iter() {
            if let Value::Record(_, fields) = row {
                if fields.first() == Some(key) {
                    return if fields[1] == Value::Nil { Ok(None) } else { Ok(Some(fields[1].small()? as u32)) };
                }
            }
        }
    }
    Err("indexed Hash is missing a stored key hash".into())
}

fn seed(m: &mut Machine, hash: &Value, width: usize, capacity: usize) -> R<()> {
    let original = m.state.object_ref(hash)?.clone();
    let id = hash.local()?;
    m.state = m.state.update(hash, |object| { object.site.insert(REBUILDING.into(), Value::Bool(true)); })?;
    let mut codes = Vec::new();
    let mut index = Index::new(width);
    for (pos, (key, _)) in original.pairs.iter().enumerate() {
        let code = if special_key(key) {
            let code = match key_code(m, key) {
                Err(Failure::Ruby(_)) => return Err("Hash index rebuild exception needs an in-place continuation".into()),
                result => result?,
            };
            let active = m.state.heap.get(&id).ok_or("Hash index rebuild lost its receiver")?;
            if active.pairs != original.pairs || !active.site.contains_key(REBUILDING) {
                return Err("Hash changed during index rebuild".into());
            }
            codes.push((key.clone(), code));
            code
        } else {
            if matches!(key, Value::Class(_)) {
                let owner = m.world.owner(key, &m.state)?;
                verify(m, &owner, "hash", false)?;
            }
            None
        };
        if let Some(table) = &mut index {
            match bucket_code(m, key, code) {
                Some(code) => table.place(code, pos),
                None => index = None,
            }
        }
    }
    m.state = m.state.update(hash, |object| {
        object.site.shift_remove(REBUILDING);
        object.hash_index = index.map(Rc::new);
        object.hash_indexed = true;
        object.site.insert(KEY_CODES.into(), Value::int(width as i64));
        object.site.insert(ENTRY_CAPACITY.into(), Value::int(capacity as i64));
        object.site.insert(USED_ENTRIES.into(), Value::int(object.pairs.len() as i64));
        object.site.shift_remove(STORED_CODES);
        for (key, code) in codes { save_code(object, &key, code); }
    })?;
    Ok(())
}

/// A newly built scalar table has no tombstones or user-defined key callbacks.
pub(crate) fn finish_scalar_table(m: &mut Machine, receiver: &Value, capacity: usize) -> R<()> {
    if capacity > INLINE_CAPACITY { seed(m, receiver, buckets_for(capacity), capacity)?; }
    Ok(())
}

fn lookup_code(m: &mut Machine, hash: &Value, key: &Value) -> R<Option<u32>> {
    if !m.state.object(hash)?.hash_indexed {
        return Ok(None);
    }
    if !special_key(key) {
        if matches!(key, Value::Class(_)) {
            let owner = m.world.owner(key, &m.state)?;
            verify(m, &owner, "hash", false)?;
        }
        return Ok(bucket_code(m, key, None));
    }
    let original = m.state.object_ref(hash)?.clone();
    if !original.site.contains_key(KEY_CODES) {
        return Err("indexed Hash needs a known insertion history".into());
    }
    let code = key_code(m, key)?;
    if original.hash_index.is_some() {
        probe_guard(m, hash, &original)?;
    } else {
        table_guard(m, hash, &original)?;
    }
    Ok(code)
}

fn probe_guard(m: &Machine, receiver: &Value, original: &crate::state::Instance) -> R<()> {
    let current = m.state.heap.get(&receiver.local()?).ok_or("Hash callback lost its receiver")?.as_ref();
    if std::ptr::eq(current, original) { return Ok(()); }
    if current.site.get(REPLACE_EPOCH) != original.site.get(REPLACE_EPOCH)
        || current.site.get(CLEAR_EPOCH) != original.site.get(CLEAR_EPOCH) && current.pairs.is_empty()
    {
        return Err(Failure::Ruby(Value::error_with_message("RuntimeError", Value::text("hash modified"))));
    }
    if current.hash_index != original.hash_index || current.site != original.site
        || current.pairs.len() != original.pairs.len()
        || current.pairs.iter().zip(&original.pairs).any(|(a, b)| a.0 != b.0)
    {
        return Err("Hash callback changed the known index layout".into());
    }
    Ok(())
}

fn mix_code(code: u32) -> u32 {
    code ^ (code << 2) ^ (code >> 2)
}

// mruby 4 stores the symbol id at bit 32. After conversion and mixing
// it can affect only bits 29 and 31. Every supported index uses at most
// the low 12 bits. This is a bucket projection, never a Ruby hash.
pub(crate) fn symbol_bucket() -> u32 { mix_code(0x1c >> 1) }

/// A projection by name is valid only if probing really sees every key
/// before the first empty bucket. Deleted buckets do not stop the walk.
pub(crate) fn covers_symbol_entries(object: &crate::state::Instance) -> bool {
    let Some(index) = &object.hash_index else { return stable_table_metadata(object) };
    if !object.hash_indexed || !object.site.iter().all(|(key, value)|
        table_counter(key, value) || key == KEY_CODES && matches!(value, Value::Integer(_)))
    { return false; }
    let entries = object.pairs.len();
    let mut seen = vec![false; entries];
    for (_, bucket) in index.probes(symbol_bucket()) {
        match bucket {
            Bucket::Empty => return seen.into_iter().all(|present| present),
            Bucket::Deleted => {}
            Bucket::Entry(i) if i < entries && !seen[i] => seen[i] = true,
            Bucket::Entry(_) => return false,
        }
    }
    false
}

fn bucket_code(m: &Machine, key: &Value, special: Option<u32>) -> Option<u32> {
    if special_key(key) { return special; }
    let raw = match key {
        Value::Integer(number) => {
            let n = number.to_i64()?;
            // Restrict to the fixnum range common to the reference layouts.
            if !(-0x4000_0000..0x4000_0000).contains(&n) { return None; }
            n as u32
        }
        Value::Nil => 0,
        Value::Bool(value) => if *value { 12 >> 1 } else { 4 >> 1 },
        Value::Symbol(_) => return Some(symbol_bucket()),
        _ => crate::collection_hash::bytes_hash(&m.expressions.borrow().literal_content(key)?.0),
    };
    Some(mix_code(raw))
}

fn key_code(m: &mut Machine, key: &Value) -> R<Option<u32>> {
    let code = if let Value::Float(bits) = key {
        if f64::from_bits(*bits) == 0.0 { 0 } else { crate::collection_hash::bytes_hash(&bits.to_le_bytes()) }
    } else {
        let tag = match m.state.object(key)?.kind.as_str() {
            "Instance" => 8, "Hash" => 12, "Array" => 17, "Range" => 19,
            _ => return Err("indexed Hash key needs a known mruby type tag".into()),
        };
        let value = match source_callback(m, key, "hash", vec![])? {
            Some(value) => value,
            None => match crate::collection_hash::known_hash(m, key) {
                Ok(value) => value,
                Err(Failure::Refusal(_)) if crate::collection_hash::prove_private_native_hash(m, key)? => return Ok(None),
                Err(err) => return Err(err),
            },
        };
        let Value::Integer(integer) = value else { return Err("indexed Hash key needs a known Integer hash".into()) };
        tag ^ integer.to_i64().ok_or("indexed Hash key hash is outside the machine Integer range")? as u32
    };
    Ok(Some(mix_code(code)))
}

// Bucket collisions can interleave keys with different full codes. Keep
// their comparisons independent of probe order by checking caller state.
fn stable_index_comparison(m: &Machine, key: &Value, stored: &Value) -> R<bool> {
    let mut probe = m.clone();
    probe.hash_callback = true;
    probe.flush()?;
    let before = probe.state.clone();
    let Ok(Value::Bool(result)) = equal(&mut probe, key, stored, "eql?") else {
        return Err("indexed Hash key equality needs a known successful comparison".into());
    };
    probe.flush()?;
    if probe.effects != m.effects {
        return Err("indexed Hash key equality may have an observable effect".into());
    }
    let mut after = probe.state;
    after.next_id = before.next_id;
    after.heap.retain(|id, _| before.heap.contains_key(id));
    if before != after {
        return Err("indexed Hash key equality may have an observable effect".into());
    }
    Ok(result)
}

pub(crate) fn equal(m: &mut Machine, left: &Value, right: &Value, selector: &str) -> R<Value> {
    let left = m.materialize(left)?;
    let right = m.materialize(right)?;
    if matches!(left, Value::Nil | Value::Bool(_) | Value::Symbol(_))
        && !matches!(right, Value::Dynamic { .. } | Value::Pointer { .. } | Value::Record(..)) {
        let owner = m.world.owner(&left, &m.state)?;
        verify(m, &owner, selector, false)?;
        return Ok(Value::Bool(left == right));
    }
    if matches!(&left, Value::Local(_)) {
        if left == right {
            // Primitive mruby eql? and == recognize object identity first.
            return Ok(Value::Bool(true));
        }
        if let Some(result) = source_callback(m, &left, selector, vec![right.clone()])? {
            let truth = m.resolve(&result).truth_known().ok_or("Hash comparison needs known truthiness")?;
            return Ok(Value::Bool(truth));
        }
        if m.state.object(&left)?.kind == "Instance" {
            let owner = m.world.owner(&left, &m.state)?;
            verify(m, &owner, selector, false)?;
            return Ok(Value::Bool(false));
        }
    } else if matches!(right, Value::Local(_)) && (supported_key(m, &left) || expr::types(&left) == Some(Types::BYTES)) {
        let owner = m.world.owner(&left, &m.state)?;
        verify(m, &owner, selector, false)?;
        return Ok(Value::Bool(false));
    }
    crate::collection_equality::known(m, &left, &right, selector)
}

pub(crate) fn source_callback(m: &mut Machine, receiver: &Value, name: &str, args: Vec<Value>) -> R<Option<Value>> {
    match comparison_call(m, receiver, name, args)? {
        Some(call) => m.known_callback(call).map(Some),
        None => Ok(None),
    }
}

pub(crate) fn comparison_call(m: &mut Machine, receiver: &Value, name: &str, args: Vec<Value>) -> R<Option<Call>> {
    let owner = m.world.owner(receiver, &m.state)?;
    let user = m.world.lookup(&owner, name, true, true, true, None)?.filter(|(rid, _, entry)|
        m.world.snapshot["core_methods"][entry].as_u64() != Some(*rid));
    let (rid, closure, entry) = if let Some(method) = user { method } else {
        if !matches!(name, "==" | "eql?" | "hash") || !m.state.object(receiver).is_ok_and(|o| o.kind == "Instance") {
            return Ok(None);
        }
        let Some((rid, entry)) = crate::reflection::core_instance_body(m, &owner, name, true)? else { return Ok(None) };
        (rid, serde_json::Value::Null, entry)
    };
    let closure = m.saved_closure(&closure, rid, receiver, true)?;
    Ok(Some(Call {
        rid, receiver: receiver.clone(), args, closure, block: Value::Nil,
        entry: Some(entry), keywords: vec![], destination: 0,
    }))
}
