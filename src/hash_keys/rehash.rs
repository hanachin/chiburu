//! Rebuild a private Hash in entry order and preserve the visible prefix on interruption.
use super::{
    bucket_code, buckets_for, clear, equal, find_in_index, key_code, next_capacity, probe_entries,
    probe_guard, rebuilding, save_code, slot, special_key, stable_index_comparison, table_guard,
    verify, Failure, Index, Machine, Rc, Step, Value, R, ENTRY_CAPACITY, INLINE_CAPACITY, KEY_CODES,
    PROBE_INTERRUPTED, REBUILDING, REHASHING, STORED_CODES, USED_ENTRIES, returning, delete,
};

fn rehash_exact(m: &mut Machine, hash: &Value, original: &crate::state::Instance, mut index: Index) -> R<()> {
    // Rebuild in insertion order, but compare only the entries reached in the
    // new index. A callback that reads the target needs the partial native table.
    m.state = m.state.update(hash, |object| {
        object.site.insert(REHASHING.into(), Value::Bool(true));
        object.site.insert(REBUILDING.into(), Value::Bool(true));
    })?;
    let mut rebuilt: Vec<(Value, Value, Option<u32>)> = Vec::new();
    let id = hash.local()?;
    for (at, (key, value)) in original.pairs.iter().enumerate() {
        let lookup = (|| {
            let special = if special_key(key) { key_code(m, key)? } else { None };
            verify_rebuild_active(m, id)?;
            let code = bucket_code(m, key, special).ok_or("rehash key lost its known bucket")?;
            let duplicate = probe_entries(&index, code, |position| {
                let same = equal(m, key, &rebuilt[position].0, "eql?")?;
                verify_rebuild_active(m, id)?;
                m.resolve(&same).truth_known().ok_or("Hash rehash needs known equality".into())
            })?;
            Ok((special, code, duplicate))
        })();
        let (special, code, duplicate) = match lookup {
            Ok(result) => result,
            Err(exit @ (Failure::Ruby(_) | Failure::Control(_))) => {
                if rebuilding(m, hash) {
                    // mruby compacts the visited entries in place. The unvisited
                    // suffix stays enumerable, but has no entries in the new index.
                    m.state = m.state.update(hash, |object| {
                        object.pairs = rebuilt.into_iter().map(|(key, value, _)| (key, value))
                            .chain(original.pairs[at..].iter().cloned()).collect();
                        object.hash_index = Some(Rc::new(index));
                        object.site.shift_remove(REBUILDING);
                        object.site.shift_remove(REHASHING);
                        object.site.insert(PROBE_INTERRUPTED.into(), Value::Bool(true));
                    })?;
                }
                return Err(exit);
            }
            Err(error) => return Err(error),
        };
        if let Some(position) = duplicate {
            rebuilt[position].1 = value.clone();
        } else {
            index.place(code, rebuilt.len());
            rebuilt.push((key.clone(), value.clone(), special));
        }
    }
    commit_rehash(m, hash, original, rebuilt, Some(index))
}

fn commit_rehash(
    m: &mut Machine, hash: &Value, original: &crate::state::Instance,
    rebuilt: Vec<(Value, Value, Option<u32>)>, index: Option<Index>,
) -> R<()> {
    let capacity = slot(original, ENTRY_CAPACITY).ok_or("indexed Hash rehash needs a known entry capacity")?;
    let width = buckets_for(original.pairs.len());
    m.state = m.state.update(hash, |object| {
        object.pairs = rebuilt.iter().map(|(key, value, _)| (key.clone(), value.clone())).collect();
        for field in [REBUILDING, REHASHING, KEY_CODES, STORED_CODES, ENTRY_CAPACITY, USED_ENTRIES] {
            object.site.shift_remove(field);
        }
        let len = object.pairs.len();
        object.hash_indexed = len > INLINE_CAPACITY;
        object.hash_index = index.filter(|_| object.hash_indexed).map(Rc::new);
        if object.hash_indexed {
            object.site.insert(KEY_CODES.into(), Value::int(width as i64));
            object.site.insert(ENTRY_CAPACITY.into(), Value::int(capacity.min(next_capacity(len)) as i64));
            object.site.insert(USED_ENTRIES.into(), Value::int(len as i64));
            for (key, _, code) in &rebuilt {
                if special_key(key) { save_code(object, key, *code); }
            }
        }
    })?;
    Ok(())
}

fn verify_rebuild_active(m: &Machine, id: u64) -> R<()> {
    if m.state.heap[&id].site.contains_key(REHASHING) { return Ok(()); }
    Err(Failure::Ruby(Value::error_with_message("RuntimeError", Value::text("hash modified"))))
}

/// An interrupted index covers only a prefix of the insertion-order entries.
/// Keep arbitrary consumers from treating all the enumerable keys as reachable.
pub(crate) fn protected_send(
    m: &mut Machine, hash: &Value, name: &str, args: &[Value], implicit: bool, destination: usize,
) -> R<Step> {
    let owner = m.world.owner(hash, &m.state)?;
    verify(m, &owner, name, implicit)?;
    let original = m.state.heap[&hash.local()?].clone();
    let value = match (name, args) {
        ("clear", []) => {
            crate::runtime_hashes::mutable(m, hash)?;
            m.state = m.state.update(hash, clear)?;
            hash.clone()
        }
        ("rehash", []) => {
            crate::runtime_hashes::mutable(m, hash)?;
            m.state = m.state.update(hash, |object| { object.site.shift_remove(PROBE_INTERRUPTED); })?;
            rehash(m, hash)?;
            hash.clone()
        }
        ("[]" | "key?" | "include?" | "has_key?" | "member?", [key]) => {
            let index = original.hash_index.as_ref().ok_or("interrupted Hash lost its index")?;
            let special = if special_key(key) { key_code(m, key)? } else { None };
            probe_guard(m, hash, &original)?;
            let code = bucket_code(m, key, special).ok_or("interrupted Hash query needs a known bucket")?;
            let pos = find_in_index(m, hash, key, &original, index, code)?;
            match (name, pos) {
                ("[]", Some(pos)) => original.pairs[pos].1.clone(),
                ("[]", None) => return m.call(hash.clone(), "default", vec![key.clone()], Value::Nil, false, vec![], destination),
                (_, found) => Value::Bool(found.is_some()),
            }
        }
        ("default", keys) => {
            return crate::hash_defaults::return_default(m, hash, keys, original.default.clone(), destination)?
                .ok_or("Hash default lost its continuation".into());
        }
        ("to_a" | "entries", []) => {
            // Hash#to_a and Enumerable#entries enumerate through #each.
            // Use the checked Ruby body so Array#push and splat semantics
            // follow the same method dispatch as ordinary enumeration.
            verify(m, "Enumerable", name, implicit)?;
            let entry = format!("Enumerable#{name}");
            let rid = m.world.snapshot["core_methods"][&entry].as_u64()
                .ok_or("interrupted Hash enumeration needs the canonical Enumerable body")?;
            return Ok(Step::Call(crate::machine::Call {
                rid, receiver: hash.clone(), args: vec![], closure: Value::Nil, block: Value::Nil,
                entry: Some(entry), keywords: vec![], destination,
            }));
        }
        ("size" | "length", []) => Value::int(original.pairs.len() as i64),
        ("empty?", []) => Value::Bool(original.pairs.is_empty()),
        ("keys" | "values", []) => {
            let items = original.pairs.iter().map(|(key, value)| {
                if name == "keys" { key.clone() } else { value.clone() }
            }).collect();
            let (array, state) = m.state.allocate("Array", "Array", Default::default(), items);
            m.state = state;
            array
        }
        _ => return Err("operation needs an interrupted Hash index".into()),
    };
    returning(m, value, destination)?.ok_or("Hash rebuild lost its continuation".into())
}

pub(super) fn rehash(m: &mut Machine, hash: &Value) -> R<()> {
    crate::runtime_hashes::mutable(m, hash)?;
    let initial = m.state.object_ref(hash)?.clone();
    let indexed = initial.hash_indexed && initial.pairs.len() > INLINE_CAPACITY;
    if indexed && initial.hash_index.is_some() {
        if let Some(index) = Index::new(buckets_for(initial.pairs.len())) {
            return rehash_exact(m, hash, &initial, index);
        }
    }
    if indexed {
        // Prove the reordered comparisons before updating observable state. If
        // bucket traversal could run a callback, the original layout is needed.
        m.state = m.state.update(hash, |object| { object.site.insert(REHASHING.into(), Value::Bool(true)); })?;
        let mut rebuilt = Vec::<(Value, Value, Option<u32>)>::new();
        for (key, value) in &initial.pairs {
            let code = if special_key(key) {
                match key_code(m, key) {
                    Err(Failure::Ruby(_)) => return Err("interrupted indexed Hash rehash needs the native table".into()),
                    result => result?,
                }
            } else {
                None
            };
            table_guard(m, hash, &initial).map_err(|_| Failure::from("modified indexed Hash rehash needs the native table"))?;
            let mut duplicate = None;
            for (index, (earlier, _, saved)) in rebuilt.iter().enumerate() {
                if !stable_index_comparison(m, key, earlier)? { continue; }
                if (special_key(key) || special_key(earlier))
                    && !matches!((code, *saved), (Some(a), Some(b)) if a == b) {
                    return Err("Hash rehash needs a known bucket comparison".into());
                }
                duplicate.get_or_insert(index);
            }
            if let Some(index) = duplicate { rebuilt[index].1 = value.clone(); }
            else { rebuilt.push((key.clone(), value.clone(), code)); }
        }
        return commit_rehash(m, hash, &initial, rebuilt, None);
    }

    // Inline tables compare the current key with the already visited keys.
    // Commit each deletion before advancing so a Ruby exception keeps earlier
    // overwrites, while unrelated defaults and instance fields remain intact.
    m.state = m.state.update(hash, |object| {
        object.hash_indexed = false;
        object.hash_index = None;
        for field in [KEY_CODES, STORED_CODES, ENTRY_CAPACITY, USED_ENTRIES] { object.site.shift_remove(field); }
    })?;
    let mut next = 0;
    while next < m.state.object(hash)?.pairs.len() {
        let old = m.state.object_ref(hash)?.clone();
        let (key, value) = &old.pairs[next];
        let mut duplicate = None;
        for (index, (earlier, _)) in old.pairs[..next].iter().enumerate() {
            let equal = equal(m, key, earlier, "eql?")?;
            let same = m.resolve(&equal).truth_known().ok_or("Hash rehash needs known equality")?;
            table_guard(m, hash, &old)?;
            if same {
                duplicate = Some(index);
                break;
            }
        }
        if let Some(index) = duplicate {
            m.state = m.state.update(hash, |object| {
                object.pairs[index].1 = value.clone();
                delete(object, next);
            })?;
        } else {
            next += 1;
        }
    }
    Ok(())
}
