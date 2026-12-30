//! Initialized Hashes whose default is a captured Ruby block.
//! A verified initial symbol table supplies a candidate write domain.
//! Otherwise the first reachable store proposes a layout and restarts
//! analysis. Every store must fit, including stores in recursive calls.
//! The RubyState owns the table. A miss enters the original block, so its
//! writes, return value and exceptions have the usual Ruby control flow.
use super::*;
use crate::arrays::objects::tree;

#[derive(Clone, Debug, PartialEq)]
pub struct Layout {
    key: Types,
    value: Types,
    rows: Option<(usize, tree::Schema)>,
}

impl Layout {
    fn observe(m: &Machine, key: Types, value: &Value) -> Result<Self, Failure> {
        if let Some(ty) = type_with_symbol(value).filter(|ty| ty.subset(COPY_SCALAR_VALUES) || *ty == Types::SYMBOL) {
            return Ok(Self { key, value: ty, rows: None });
        }
        let object = m.state.object(value)?;
        if object.kind != "Array" || object.class != "Array" || object.data.is_empty() {
            return Err("saved Hash needs a represented value".into());
        }
        let mut rows = tree::Schema::default();
        for item in &object.data { rows.observe(m, &m.state, 0, item); }
        Ok(Self { key, value: Types::ARRAY, rows: Some((object.data.len(), rows)) })
    }

    fn annotate(&self, m: &Machine, owner: u64, value: &Value) -> Result<(), Failure> {
        if let Some((_, rows)) = &self.rows {
            let prior = m.expressions.borrow().tuple_layouts.iter()
                .find_map(|(&id, &hash)| (hash == owner).then_some(id));
            if let Some(rows) = prior {
                let shape = crate::arrays::objects::live::Shape { rows, member: 0 };
                crate::arrays::objects::live::bind(&mut m.expressions.borrow_mut(), value, shape);
            } else {
                rows.clone().install(m, value)?;
                let Value::Dynamic { id, .. } = value else { unreachable!() };
                m.expressions.borrow_mut().tuple_layouts.insert(*id, owner);
            }
            m.expressions.borrow_mut().set_heap_regions(value,
                crate::heap_regions::Regions::writable_array(Types::INSTANCE));
        }
        Ok(())
    }

    // A closed tuple is exposed to splat only. Never give a mutating
    // Array operation access to its backing storage under this proof.
    fn expose(&self, value: Value) -> Value {
        if let Some((length, _)) = &self.rows {
            Value::Record(TUPLE.into(), vec![value, Value::int(*length as i64)].into())
        } else { value }
    }

    fn store(&self, m: &mut Machine, owner: u64, hash: &Value, value: &Value, allocations: &mut Vec<Allocation>)
        -> Result<Value, Failure>
    {
        if self.rows.is_none() {
            if !type_with_symbol(value).is_some_and(|ty| ty.subset(self.value)) {
                return Err("saved Hash value changed its layout".into());
            }
            if self.value.contains(Types::BYTES) {
                check_string_value(m, hash, value)?;
                heap_strings::store(m, Slot::Hash, value);
                mark_escape(m, value);
            }
            return Ok(value.clone());
        }
        let id = value.local()?;
        let object = m.state.object(value)?.clone();
        if self.rows.as_ref().is_none_or(|(length, _)| object.data.len() != *length)
            || object.kind != "Array" || object.class != "Array" || !object.ivars.is_empty()
            || !object.site.is_empty() || m.state.frozen.contains(&id) || m.state.runtime_arrays.contains_key(&id)
        {
            return Err("saved Hash requires a fresh plain Array".into());
        }
        // Branch scheduling can reach a cache miss with different field
        // types or encodings before the first hit. The saved Hash owns the
        // layout, not the temporary array allocated by this store. Accumulate
        // observations before packing, then recheck all earlier readers.
        let mut proposal = self.clone();
        let (_, schema) = proposal.rows.as_mut().unwrap();
        for item in &object.data { schema.observe(m, &m.state, 0, item); }
        if proposal != *self {
            return Err(Failure::NeedSharedSavedHash(owner, Box::new(proposal)));
        }
        let (event, array) = collection_slot(m, Types::ARRAY, Some(Types::INSTANCE));
        self.annotate(m, owner, &array)?;
        let mut items = Vec::new();
        for item in &object.data {
            items.push(tree::pack(m, &array, item, allocations, 0)?);
        }
        m.state = m.state.put_alias(Value::Local(id), self.expose(array.clone()))?;
        allocations.push(Allocation::Array { event, items, frozen: false });
        Ok(array)
    }
}

const TUPLE: &str = "shared array tuple";

/// Promotion replaces a local allocation with its runtime reference.
/// Such a mapping is needed only while the old local name is reachable.
pub(crate) fn promoted_row(value: &Value) -> bool {
    matches!(value, Value::Dynamic { types: Types::INSTANCE, .. })
        || matches!(value, Value::Record(tag, _) if tag.as_ref() == TUPLE)
}

pub(crate) fn splat(m: &Machine, value: &Value) -> Option<Vec<Value>> {
    let Value::Record(name, args) = value else { return None };
    if name.as_ref() != TUPLE { return None; }
    let [rows, count] = args.as_slice() else { return None };
    Some((0..count.small().ok()?).map(|index| {
        let item = m.expressions.borrow_mut().apply(PureOp::ArrayAt, vec![rows.clone(), Value::int(index)], Types::INSTANCE);
        crate::arrays::objects::live::root(m, rows, &item);
        item
    }).collect())
}

pub(crate) fn send(m: &mut Machine, id: u64, name: &str, args: &[Value], implicit: bool, destination: usize)
    -> Result<Option<Step>, Failure>
{
    if !matches!((name, args), ("[]" | "key?" | "has_key?" | "include?" | "member?", [_])
        | ("[]=" | "store", [_, _])) { return Ok(None); }
    let receiver = Value::Saved(id);
    let object = &m.world.objects[&id];
    if object["kind"] != "Hash" || object["default_proc"].is_null() || object["frozen"] == true
        || object.get("class").is_some_and(|v| v != "Hash") || object["compare_by_identity"] == true
        || !object["singleton_class"].is_null() || !object["entries"].is_array()
        || m.state.forbidden_saved_reads.contains(&receiver) || m.state.world_ivars.contains_key(&receiver)
    {
        return Ok(None);
    }
    let seeded = !object["entries"].as_array().unwrap().is_empty();
    let callback = m.world.decode(&object["default_proc"])?;
    m.generated_code.borrow_mut().staging.observe(id)?;
    verify(m, "Hash", name, implicit)?;
    let key = m.resolve(&args[0]);
    let key_type = expr::types(&key).ok_or("saved Hash needs a scalar key")?;
    // Keep immutable initial entries in the module. Writes, including
    // those from the default block, shadow this table in RubyState.
    // The operations handled here never delete or enumerate a key.
    let initial = if seeded {
        if !key_type.subset(Types::OPTIONAL_BYTES) { return Ok(None); }
        let Some(lookup) = m.saved_symbol_entries(id, &key) else { return Ok(None) };
        Some(lookup)
    } else { None };
    // The backing table is private to this key domain. Decimal conversion
    // is injective for represented Integers. Ruby still sees the original key.
    let token = if key_type == Types::INT {
        verify(m, "Integer", "hash", false)?;
        verify(m, "Integer", "eql?", false)?;
        m.expressions.borrow_mut().apply(PureOp::ToString, vec![key.clone()], Types::BYTES)
    } else if key_type.subset(Types::OPTIONAL_BYTES) {
        verify_key(m, &key)?;
        key.clone()
    } else {
        return Err("saved Hash needs String or Integer keys".into());
    };
    let key_type = if key_type == Types::INT { Types::INT } else { Types::OPTIONAL_BYTES };
    let learned = m.native_admission.borrow().shared_saved_hashes.get(&id).cloned();
    // saved_symbol_entries checked every initial key and value. Use
    // the same domain on *all* reads, including those before a default
    // block is first reached. A different first write discards the
    // provisional plan and supplies the usual independently checked layout.
    let inferred = learned.is_none() && seeded;
    let layout = learned.or_else(|| seeded.then_some(Layout {
        key: key_type, value: Types::SYMBOL, rows: None,
    }));
    if layout.as_ref().is_some_and(|layout| layout.key != key_type) {
        return Err("saved Hash key changed its layout".into());
    }
    let hash = m.expressions.borrow_mut().intern(Expr::SavedHash(id), Types::HASH);
    let cache_key = Key::new(&m.expressions.borrow(), &key);
    if let [_, value] = args {
        let value = m.resolve(value);
        let Some(layout) = layout.filter(|_| !inferred || type_with_symbol(&value) == Some(Types::SYMBOL)) else {
            return Err(Failure::NeedSharedSavedHash(id, Box::new(Layout::observe(m, key_type, &value)?)));
        };
        let mut allocations = vec![];
        let stored = layout.store(m, id, &hash, &value, &mut allocations)?;
        let pair = pair(m, token, stored.clone());
        m.iterator_hash_reads.edit(hash.clone(), cache_key, stored, true);
        returning(m, value, destination)?;
        return Ok(Some(Step::IteratorHash(Action::Write { hash, pair, current_key: None, allocations })));
    }
    if let Some(layout) = layout {
        let present = match presence(m, &hash, &token, &cache_key) {
            Err(action) => return Ok(Some(Step::IteratorHash(action))),
            Ok(value) => value,
        };
        if name != "[]" && !seeded { return returning(m, present, destination); }
        match crate::branch_facts::known(m, &present) {
            None => return Ok(Some(Step::Refine { value: present, nil_test: false })),
            Some(true) => {
                if name != "[]" { return returning(m, Value::Bool(true), destination); }
                if let Some(value) = m.iterator_hash_reads.get(&hash, &cache_key, false).cloned() {
                    return returning(m, layout.expose(m.resolve(&value)), destination);
                }
                let (value, action) = load_entry(m, hash, &token, cache_key, layout.value, false, None);
                layout.annotate(m, id, &value)?;
                let step = returning(m, layout.expose(value), destination)?;
                return Ok(action.map(Step::IteratorHash).or(step));
            }
            Some(false) => {}
        }
    }
    if let Some(original) = initial {
        let test = m.expressions.borrow_mut().apply(PureOp::Truth, vec![original.clone()], Types::BOOL);
        if name != "[]" { return returning(m, test, destination); }
        match crate::branch_facts::known(m, &test) {
            None => return Ok(Some(Step::Refine { value: test, nil_test: false })),
            Some(true) => {
                let Value::Dynamic { id, .. } = original else { unreachable!() };
                return returning(m, Value::Dynamic { id, types: Types::SYMBOL }, destination);
            }
            Some(false) => {}
        }
    } else if name != "[]" {
        return returning(m, Value::Bool(false), destination);
    }
    verify(m, "Hash", "default", false)?;
    // Hash#default passes the Hash itself. Keep its saved identity when
    // entering the block, including when another activation owns the table.
    let Value::Saved(proc_id) = callback else { return Err("saved Hash default needs a closure".into()) };
    let rid = m.world.objects[&proc_id]["irep"].as_u64().ok_or("missing Hash default block")?;
    let closure = m.saved_closure(&serde_json::json!({"ref": proc_id}), rid, &callback, false)?;
    let Value::Block { receiver: bound, .. } = &closure else { return Err("missing saved Hash block".into()) };
    Ok(Some(Step::Call(Call {
        rid, receiver: bound.as_ref().clone(), args: vec![receiver, key],
        closure, block: Value::Nil, entry: None, keywords: vec![], destination,
    })))
}
