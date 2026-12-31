//! Lazy request-local materialization preserves aliases and cycles from the initialization image.
use crate::{
    builtins::Failure,
    expr::{self, Encoding, PureOp, Types},
    machine::{Machine, Step},
    state::Instance,
    value::Value,
};
use indexmap::IndexMap;
use std::{borrow::Cow, collections::BTreeSet, rc::Rc};

fn empty_plain_array(world: &crate::world::World, id: u64) -> bool {
    world.objects.get(&id).is_some_and(|object| {
        object["kind"] == "Array" && object["frozen"] == false
            && object.get("class").is_none_or(|class| class == "Array")
            && object["singleton_class"].is_null()
            && (object["ivars"].is_null() || object["ivars"].as_object().is_some_and(|fields| fields.is_empty()))
            && object["elements"].as_array().is_some_and(Vec::is_empty)
    })
}

/// A native allocation of initialized storage would give aliases in other
/// activations a different header. Restart with a request-owned header at
/// every use of that snapshot ID, including uses before the first escape.
pub(crate) fn require_shared_array(m: &Machine, value: &Value) -> Result<(), Failure> {
    let Value::Local(id) = value else { return Ok(()) };
    if m.state.heap.get(id).is_some_and(|object| object.kind == "Array") {
        for (saved, alias) in m.state.aliases.iter() {
            if alias != value { continue; }
            let Value::Saved(id) = saved else { continue };
            if empty_plain_array(&m.world, *id) && !m.native_admission.borrow().shared_saved_arrays_disabled {
                return Err(Failure::NeedSharedSavedArray(*id));
            }
        }
    }
    Ok(())
}

pub(crate) fn bind_shared_arrays(m: &mut Machine, ids: &BTreeSet<u64>) {
    let mut arena = m.expressions.borrow_mut();
    m.shared_saved_arrays = Rc::new(ids.iter().map(|&id| {
        debug_assert!(empty_plain_array(&m.world, id));
        let array = arena.intern(expr::Expr::SavedArray(id), Types::ARRAY);
        arena.set_heap_regions(&array, crate::heap_regions::Regions::shared_scalar_array());
        m.array_facts.set_shape(&array, crate::array_facts::Shape::default());
        (id, array)
    }).collect());
}

#[derive(Debug, Eq, Hash, PartialEq)]
enum Key {
    // No HashIndex is built for a table containing nil. A nil probe
    // can therefore only miss, after checking the default contract.
    Nil,
    Symbol(Rc<str>),
    Ascii(Vec<u8>),
}

#[derive(Debug)]
pub(crate) struct HashIndex {
    entries: std::collections::HashMap<Key, Value>,
    default: Value,
    string_keys: Vec<u64>,
}

impl HashIndex {
    fn from_snapshot(world: &crate::world::World, hash: &serde_json::Value) -> Option<Self> {
        let entries = hash["entries"].as_array()?;
        let hashes = match hash.get("key_hashes") {
            Some(value) if !value.is_null() => Some(value.as_array()?),
            _ => None,
        };
        if entries.len() > 1024 || hashes.is_some_and(|hashes| hashes.len() != entries.len()) {
            return None;
        }
        let mut index = std::collections::HashMap::with_capacity(entries.len());
        let mut string_keys = Vec::new();
        for (position, row) in entries.iter().enumerate() {
            let [key, value] = row.as_array()?.as_slice() else { return None };
            let (key, hash) = match world.decode(key).ok()? {
                Value::Symbol(name) => (Key::Symbol(name), (key["symbol"].as_u64()? << 3) | 3),
                Value::Saved(id) => {
                    let object = world.objects.get(&id)?;
                    if object["kind"] != "String" || object["frozen"] != true
                        || object.get("class").is_some_and(|class| class != "String")
                        || !object["singleton_class"].is_null()
                    {
                        return None;
                    }
                    let bytes = crate::value::unhex(object["bytes"].as_str()?).ok()?;
                    if bytes.len() > 256 || !bytes.is_ascii() { return None; }
                    // The snapshot's cached String insertion hash, reduced to int60.
                    let hash = bytes.iter().fold(2_166_136_261u64, |hash, byte| {
                        (hash ^ u64::from(*byte)).wrapping_mul(16_777_619)
                    });
                    string_keys.push(id);
                    (Key::Ascii(bytes), hash)
                }
                _ => return None,
            };
            if hashes.is_some_and(|hashes| hashes[position].as_u64() != Some(hash & ((1 << 60) - 1))) {
                return None;
            }
            let value = world.decode(value).ok()?;
            index.entry(key).or_insert(value);
        }
        Some(Self { entries: index, default: world.decode(&hash["default"]).ok()?, string_keys })
    }

    fn valid_keys(&self, m: &Machine) -> bool {
        for &id in &self.string_keys { crate::load_hints::inputs::object(id); }
        !self.string_keys.iter().any(|&id| {
            let key = Value::Saved(id);
            m.state.forbidden_saved_reads.contains(&key)
                || m.state.world_ivars.contains_key(&key)
                // A frozen key may also be a value returned by the table.
                // Reading that value materializes it without changing its hash.
                || (m.resolve(&key) != key && !m.saved_unchanged(id))
        })
    }

    fn symbol_lookup(&self, m: &Machine, probe: &Value) -> Option<Value> {
        let mut entries = Vec::with_capacity(self.entries.len());
        for (key, value) in &self.entries {
            let (Key::Ascii(bytes), Value::Symbol(_)) = (key, value) else { return None };
            entries.push((bytes.clone(), value.clone()));
        }
        if entries.is_empty() { return Some(Value::Nil); }
        entries.sort_unstable_by(|a, b| a.0.cmp(&b.0));
        Some(m.expressions.borrow_mut().intern(expr::Expr::FiniteStringLookup {
            key: probe.clone(), entries: Rc::new(entries), encoding: None,
        }, Types::SYMBOL.union(Types::NIL)))
    }

}

impl Machine {
    pub(crate) fn saved_symbol_entries(&self, id: u64, key: &Value) -> Option<Value> {
        let index = HashIndex::from_snapshot(&self.world, &self.world.objects[&id])?;
        if !index.valid_keys(self) { return None; }
        index.symbol_lookup(self, key)
    }

    // When a value has a Ruby identity, a finite selection must return
    // the original object. Branch on the key, leaving materialization and
    // the caller's exclusions to the consumer of the selected value.
    fn saved_string_dispatch(&mut self, receiver: &Value, key: &Value, implicit: bool, destination: usize)
        -> Result<Option<Step>, Failure>
    {
        let Value::Saved(id) = self.resolve(receiver) else { return Ok(None) };
        if !self.native_frame.as_ref().is_some_and(|f| f.projection.is_some())
            || self.contracts.is_none() || self.state.forbidden_saved_reads.contains(&Value::Saved(id))
            || self.state.world_ivars.contains_key(&Value::Saved(id)) { return Ok(None); }
        let hash = &self.world.objects[&id];
        if hash["kind"] != "Hash" || hash.get("class").is_some_and(|c| c != "Hash")
            || !hash["singleton_class"].is_null() || !hash["default_proc"].is_null()
            || hash.get("default_mode").is_some_and(|mode| mode != "value")
            || hash["compare_by_identity"] == true || !hash["default"].is_null()
            || !hash["entries"].as_array().is_some_and(|a| (1..=8).contains(&a.len()))
        { return Ok(None); }
        let Some(index) = HashIndex::from_snapshot(&self.world, hash) else { return Ok(None) };
        if !index.valid_keys(self) { return Ok(None); }
        let mut entries = Vec::new();
        for (k, value) in index.entries {
            let (Key::Ascii(bytes), Value::Saved(saved)) = (k, value) else { return Ok(None) };
            entries.push((bytes, saved));
        }
        self.generated_code.borrow_mut().staging.observe(id)?;
        for (class, method, internal) in [("Hash", "[]", implicit), ("Hash", "default", false),
            ("String", "hash", false), ("String", "eql?", false)]
        { crate::dynamic::verify(self, class, method, internal)?; }
        entries.sort_unstable();
        for (bytes, saved) in entries {
            let test = self.expressions.borrow_mut().apply(
                PureOp::Equal, vec![key.clone(), Value::Bytes(Rc::new(bytes))], Types::BOOL,
            );
            match crate::branch_facts::known(self, &test) {
                Some(true) => return crate::arrays::returning(self, Value::Saved(saved), destination),
                Some(false) => {}
                None => return Ok(Some(Step::Refine { value: test, nil_test: false })),
            }
        }
        crate::arrays::returning(self, Value::Nil, destination)
    }

    /// Keep the initialized values (which may include Ruby blocks or
    /// classes), and branch only on the finite set of Integer or Symbol keys.
    pub(crate) fn finite_hash_lookup(
        &mut self, receiver: &Value, name: &str, key: &Value, implicit: bool, destination: usize,
    ) -> Result<Option<Step>, Failure> {
        let membership = name != "[]";
        let key = self.resolve(key);
        let types = match &key {
            Value::Dynamic { types, .. } => *types,
            // Iterator guards can turn a runtime key into a literal.
            // Keep the same snapshot checks on both paths.
            Value::Symbol(_) if matches!(receiver, Value::Saved(_))
                && self.native_frame.is_some() => Types::SYMBOL,
            _ => return Ok(None),
        };
        if membership && types != Types::SYMBOL { return Ok(None); }
        if types == Types::BYTES {
            return self.saved_string_dispatch(receiver, &key, implicit, destination);
        }
        let symbols = types == Types::SYMBOL;
        if !symbols && (!types.contains(Types::INT) || !types.subset(Types::INT.union(Types::NIL))) {
            return Ok(None);
        }
        let receiver = self.resolve(receiver);
        if let Value::Saved(id) = receiver {
            let saved = &self.world.objects[&id];
            if saved["kind"] != "Hash" || !saved["singleton_class"].is_null()
                || saved.get("default_mode").is_some_and(|mode| mode != "value")
                || self.state.world_ivars.contains_key(&Value::Saved(id))
            {
                return Ok(None);
            }
        }
        if let Value::Saved(id) = receiver {
            self.generated_code.borrow_mut().staging.observe(id)?;
        }
        // A finite Symbol probe never materializes the table. The
        // snapshot exclusion check in activation_collection still runs,
        // and the selected value keeps its own read/write barriers.
        let mutable_saved = symbols || self.native_frame.as_ref().is_none_or(|frame| frame.environment);
        let Ok(table) = activation_collection(&self.state, &self.world, &receiver, "Hash", mutable_saved) else {
            return Ok(None);
        };
        if table.class != "Hash" || crate::hash_defaults::callback(&table.default).is_some()
            || table.site.contains_key(crate::class_objects::SINGLETON_SLOT)
            || table.pairs.len() > 128
            || table.pairs.iter().any(|(candidate, _)| !matches!(
                candidate, Value::Integer(_) | Value::Class(_) | Value::Symbol(_) | Value::Nil | Value::Bool(_)
            ) || matches!(candidate, Value::Integer(value) if value < &crate::integer_limits::MINIMUM.into()
                || value > &crate::integer_limits::MAXIMUM.into()))
        {
            return Ok(None);
        }
        if let Value::Saved(id) = receiver {
            if let Some(hashes) = self.world.objects[&id]["key_hashes"].as_array() {
                if hashes.len() != table.pairs.len() || table.pairs.iter().zip(hashes).any(|((key, _), hash)| {
                    matches!(key, Value::Integer(_)) && key.small().is_ok_and(|key| {
                        let encoded = ((key as u64).wrapping_shl(3) | 1) & ((1_u64 << 60) - 1);
                        hash.as_u64() != Some(encoded)
                    })
                }) {
                    return Ok(None);
                }
            }
        }
        let default = if membership { Value::Bool(false) } else { table.default.clone() };
        let owners = table.pairs.iter().map(|(candidate, _)| self.world.owner(candidate, &self.state))
            .collect::<Result<std::collections::BTreeSet<_>, _>>()?;
        let owner = if symbols { "Symbol" } else { "Integer" };
        let pairs = table.pairs.iter().filter(|(candidate, _)| if symbols {
            matches!(candidate, Value::Symbol(_))
        } else { expr::types(candidate) == Some(Types::INT) })
            .cloned().collect::<Vec<_>>();
        for (owner, selector, internal) in [
            ("Hash", name, implicit), ("Hash", "default", false),
            (owner, "hash", false), (owner, "eql?", false),
        ] {
            if crate::dynamic::verify(self, owner, selector, internal).is_err() {
                return Ok(None);
            }
        }
        for owner in owners {
            if crate::dynamic::verify(self, &owner, "eql?", false).is_err() {
                return Ok(None);
            }
        }
        if matches!(key, Value::Symbol(_)) {
            let result = pairs.into_iter().find(|(candidate, _)| *candidate == key)
                .map(|(_, value)| if membership { Value::Bool(true) } else { value })
                .unwrap_or(default);
            return crate::arrays::returning(self, result, destination);
        }
        if membership && pairs.len() > 1 {
            // Key presence is one Boolean. Only a subsequent read of
            // different values has to split by the identity of the key.
            let mut present = Value::Bool(false);
            for (candidate, _) in pairs.into_iter().rev() {
                let test = self.expressions.borrow_mut().apply(
                    PureOp::Equal, vec![key.clone(), candidate], Types::BOOL,
                );
                match crate::branch_facts::known(self, &test) {
                    Some(true) => { present = Value::Bool(true); break; }
                    Some(false) => {}
                    None => present = self.expressions.borrow_mut().select(test, Value::Bool(true), present)?,
                }
            }
            return crate::arrays::returning(self, present, destination);
        }
        if types.contains(Types::NIL) {
            return Ok(Some(Step::Refine { value: key, nil_test: true }));
        }
        if symbols && pairs.len() > 1 {
            if let Some(choices) = crate::branch_facts::symbol_choices(self, &key) {
                if let [(test, name)] = choices.as_slice() {
                    self.state.assume(test.clone(), true);
                    let result = pairs.into_iter().find(|(candidate, _)| matches!(candidate, Value::Symbol(s) if s == name))
                        .map(|(_, value)| value).unwrap_or(default);
                    return crate::arrays::returning(self, result, destination);
                }
            }
        }
        for (candidate, value) in pairs {
            let value = if membership { Value::Bool(true) } else { value };
            let test = self.expressions.borrow_mut().apply(
                PureOp::Equal, vec![key.clone(), candidate], Types::BOOL,
            );
            match crate::branch_facts::known(self, &test) {
                Some(true) => return crate::arrays::returning(self, value, destination),
                Some(false) => {}
                None => return Ok(Some(Step::Refine { value: test, nil_test: false })),
            }
        }
        crate::arrays::returning(self, default, destination)
    }

    /// Read the original table only while the branch has no local replacement.
    pub(crate) fn saved_hash_lookup(
        &mut self,
        receiver: &Value,
        key: &Value,
        implicit: bool,
    ) -> Result<Option<Value>, String> {
        let Value::Saved(id) = self.resolve(receiver) else { return Ok(None) };
        let reference = Value::Saved(id);
        if self.contracts.is_none() || self.state.forbidden_saved_reads.contains(&reference)
            || self.state.world_ivars.contains_key(&reference)
        {
            return Ok(None);
        }
        let hash = &self.world.objects[&id];
        if hash["kind"] == "Hash" {
            self.generated_code.borrow_mut().staging.observe(id)?;
        }
        let probe = self.resolve(key);
        // A table of immediate results can be read without creating an
        // activation-local copy. Mutable tables still need the saved-read
        // guards above and a representation proof for every key.
        // Both finite lookup implementations reject non-String tags
        // before reading any bytes. A scalar union therefore needs no
        // branch expansion when the entire index consists of ASCII keys.
        // Check the key methods on all possible probes below.
        let scalar = Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT).union(Types::SYMBOL);
        let dynamic_table = matches!(probe, Value::Dynamic { types, .. }
            if types.subset(Types::OPTIONAL_BYTES) || types.contains(Types::BYTES) && types.subset(scalar))
            && (hash["default"].is_boolean() || hash["default"].is_null());
        if hash["kind"] != "Hash"
            || hash.get("class").is_some_and(|class| class != "Hash")
            || !hash["singleton_class"].is_null() || !hash["default_proc"].is_null()
            || hash.get("default_mode").is_some_and(|mode| mode != "value")
            || hash["compare_by_identity"] == true
            // A projected activation records the permission check on
            // the original table above. Reuse must still exclude callers
            // with a changed table, including when the read folds away.
            || !dynamic_table && hash["frozen"] != true && self.native_frame.as_ref().is_some_and(|frame| {
                frame.projection.is_none() && !frame.environment && !frame.string_producer && !frame.value_producer
            })
        {
            return Ok(None);
        }
        let key = match key {
            _ if dynamic_table => None,
            _ if probe == Value::Nil => Some(Key::Nil),
            Value::Symbol(name) => Some(Key::Symbol(name.clone())),
            _ => {
                let Some(bytes) = self.expressions.borrow().literal_bytes(&probe)
                    .filter(|bytes| bytes.len() <= 256 && bytes.is_ascii()) else { return Ok(None) };
                Some(Key::Ascii(bytes))
            }
        };
        let (value, miss, string_key) = {
            let mut cache = self.pure_summaries.borrow_mut();
            if cache.saved_hashes.len() >= 128 && !cache.saved_hashes.contains_key(&id) {
                return Ok(None);
            }
            let Some(index) = cache.saved_hashes.entry(id)
                .or_insert_with(|| HashIndex::from_snapshot(&self.world, hash)) else { return Ok(None) };
            if !index.valid_keys(self) { return Ok(None); }
            if let Some(key) = key {
                let (value, miss) = match index.entries.get(&key) {
                    Some(value) => (value.clone(), false),
                    None => (index.default.clone(), true),
                };
                (value, miss, matches!(key, Key::Ascii(_)))
            } else if index.default == Value::Nil {
                let Some(value) = index.symbol_lookup(self, &probe) else { return Ok(None) };
                (value, true, true)
            } else {
                // Only keys whose value differs from the default affect
                // this predicate. Neither the table nor a key can escape.
                let Value::Bool(default) = index.default else { return Ok(None) };
                let mut keys = BTreeSet::new();
                for (key, value) in &index.entries {
                    let (Key::Ascii(bytes), Value::Bool(flag)) = (key, value) else { return Ok(None) };
                    if *flag != default { keys.insert(bytes.clone()); }
                }
                (self.string_membership(&probe, keys, default), true, true)
            }
        };
        let contracts = self.contracts.as_mut().unwrap();
        if contracts.intrinsic(&mut self.world, "Hash", "[]", implicit).is_err()
            || miss && contracts.intrinsic(&mut self.world, "Hash", "default", false).is_err()
            || (dynamic_table || probe == Value::Nil) && expr::types(&probe).is_some_and(|types|
                expr::CLASS_DOMAINS.into_iter().any(|(kind, _, owner)|
                    kind != Types::BYTES && types.contains(kind)
                        && (contracts.intrinsic(&mut self.world, owner, "hash", false).is_err()
                            || contracts.intrinsic(&mut self.world, owner, "eql?", false).is_err())))
            || string_key && (contracts.intrinsic(&mut self.world, "String", "hash", false).is_err()
                || contracts.intrinsic(&mut self.world, "String", "eql?", false).is_err())
        {
            return Ok(None);
        }
        Ok(Some(value))
    }

    fn string_membership(&self, key: &Value, keys: BTreeSet<Vec<u8>>, default: bool) -> Value {
        if keys.is_empty() { return Value::Bool(default); }
        // A private, truthy hit value and a nil miss reuse the existing
        // string index. No entry needs a new Ruby identity.
        let hit = Value::Bytes(Rc::new(Vec::new()));
        let entries = keys.into_iter().map(|bytes| (bytes, hit.clone())).collect();
        let mut arena = self.expressions.borrow_mut();
        let found = arena.intern(expr::Expr::FiniteStringLookup {
            key: key.clone(), entries: Rc::new(entries), encoding: Some(Encoding::Utf8),
        }, Types::OPTIONAL_BYTES);
        arena.apply(if default { PureOp::Not } else { PureOp::Truth }, vec![found], Types::BOOL)
    }

    // A membership predicate exposes neither the array nor its entries.
    // Check every snapshot owner (including the strings) so a later call
    // with a changed alias cannot reuse a folded read from this body.
    pub(crate) fn saved_array_member(&mut self, receiver: &Value, key: &Value, implicit: bool)
        -> Result<Option<Value>, Failure>
    {
        let Value::Saved(id) = receiver else { return Ok(None) };
        let strings = expr::types(key).is_some_and(|t| t.subset(Types::OPTIONAL_BYTES))
            && self.native_frame.is_some();
        if !strings && expr::types(key) != Some(Types::SYMBOL) { return Ok(None); }
        let untouched = |value: &Value| self.resolve(value) == *value
            && !self.state.forbidden_saved_reads.contains(value) && !self.state.world_ivars.contains_key(value);
        if !untouched(receiver) { return Ok(None); }
        let Some(object) = self.world.objects.get(id) else { return Ok(None) };
        if object["kind"] != "Array" || !object["singleton_class"].is_null()
            || object.get("class").is_some_and(|c| c != "Array")
            || !strings && object["frozen"] != true
        { return Ok(None); }
        let items = saved_contents(&self.world, object, "Array")?.data;
        if strings {
            if items.is_empty() || items.len() > 1024 { return Ok(None); }
            let mut keys = BTreeSet::new();
            for item in &items {
                let Value::Saved(child) = item else { return Ok(None) };
                if !untouched(item) { return Ok(None); }
                let Some(entry) = self.world.objects.get(child) else { return Ok(None) };
                if entry["kind"] != "String" || !entry["singleton_class"].is_null()
                    || entry.get("class").is_some_and(|c| c != "String")
                { return Ok(None); }
                let (bytes, _) = string_content(entry)?;
                if !bytes.is_ascii() { return Ok(None); }
                keys.insert(bytes);
            }
            crate::dynamic::verify(self, "Array", "include?", implicit)?;
            crate::dynamic::verify(self, "String", "==", false)?;
            if *key == Value::Nil { return Ok(Some(Value::Bool(false))); }
            if expr::types(key).is_some_and(|t| t.contains(Types::NIL)) {
                let test = self.expressions.borrow_mut().apply(PureOp::IsNil, vec![key.clone()], Types::BOOL);
                match crate::branch_facts::known(self, &test) {
                    Some(true) => return Ok(Some(Value::Bool(false))),
                    Some(false) => {}
                    None => return Err(Failure::Refine(test)),
                }
            }
            return Ok(Some(self.string_membership(key, keys, false)));
        }
        if !items.iter().all(|v| matches!(v, Value::Symbol(_))) { return Ok(None); }
        crate::dynamic::verify(self, "Array", "include?", implicit)?;
        crate::dynamic::verify(self, "Symbol", "==", false)?;
        let mut arena = self.expressions.borrow_mut();
        let mut result = Value::Bool(false);
        for item in items.into_iter().rev() {
            let test = arena.apply(PureOp::Equal, vec![item, key.clone()], Types::BOOL);
            result = arena.select(test, Value::Bool(true), result)?;
        }
        Ok(Some(result))
    }

    pub(crate) fn materialize(&mut self, value: &Value) -> Result<Value, String> {
        self.materialize_value(value, false)
    }

    pub(crate) fn materialize_readonly_string(&mut self, value: &Value) -> Result<Value, String> {
        self.materialize_value(value, true)
    }

    fn materialize_value(&mut self, value: &Value, readonly_string: bool) -> Result<Value, String> {
        let value = self.resolve(value);
        let Value::Saved(id) = value else {
            return Ok(value);
        };
        if self.state.forbidden_saved_reads.contains(&value) {
            return Err("recursive saved value needs an argument or state contract".into());
        }
        let object = self
            .world
            .objects
            .get(&id)
            .ok_or("saved object missing")?
            .clone();
        let kind = object["kind"].as_str().ok_or("saved kind")?;
        if kind == "Hash" {
            self.generated_code.borrow_mut().staging.observe(id)?;
        }
        if !matches!(kind, "Array" | "Hash" | "String" | "Range") {
            return Ok(value);
        }
        if self.native_frame.as_ref().is_some_and(|frame| !frame.environment && !frame.string_producer && !frame.value_producer)
            && object["frozen"] != true && !(readonly_string && kind == "String")
        {
            return Err(format!("recursive mutable saved {kind} #{id} needs a shared state contract"));
        }
        if object.get("singleton_class").is_some_and(|x| !x.is_null()) {
            return Ok(value);
        }
        if kind == "String" {
            if object.get("class").is_some_and(|c| c != "String") {
                return Ok(value);
            }
            let (bytes, encoding) = string_content(&object)?;
            let mut arena = self.expressions.borrow_mut();
            let mut v = arena.fresh_copy(Value::Bytes(Rc::new(bytes)));
            if let Value::Dynamic { id, .. } = &v {
                arena.saved_strings.insert(*id);
            }
            if encoding != Encoding::Utf8 {
                v = arena.encoded(v, encoding, Types::BYTES);
            }
            drop(arena);
            self.state.aliases.insert(value, v.clone());
            if object["frozen"] == true {
                crate::string_mutability::intrinsically_frozen(self, &v);
            }
            crate::return_region::record_materialization(self, id, &v, object["frozen"] == true);
            return Ok(v);
        }
        if kind == "Hash"
            && (object["compare_by_identity"] == true || !object["default_proc"].is_null())
        {
            return Err("saved Hash identity/default proc requires specialized dispatch".into());
        }
        let initial = saved_contents(&self.world, &object, kind)?;
        let (v, state) = self.state.allocate(&initial.class, kind, IndexMap::new(), vec![]);
        self.state = state;
        self.state.aliases.insert(value, v.clone());
        self.state = self.state.update(&v, |o| *o = initial)?;
        if object["frozen"] == true {
            self.state = self.state.freeze(&v)?
        }
        crate::return_region::record_materialization(self, id, &v, object["frozen"] == true);
        Ok(v)
    }

    pub(crate) fn saved_weak_lookup(&self, map: u64, key: &Value) -> Result<Value, Failure> {
        let object = &self.world.objects[&map];
        if !object["singleton_class"].is_null() || self.state.forbidden_saved_reads.contains(&Value::Saved(map)) {
            return Err("WeakMap needs a visible saved receiver".into());
        }
        let entries = object["weak_entries"].as_array()
            .ok_or("missing captured WeakMap entries")?;
        for pair in entries {
            let Some([reference, value]) = pair.as_array().map(Vec::as_slice) else {
                return Err("invalid captured WeakMap entry".into());
            };
            // Follow request-local aliases, including a key obtained from
            // another WeakMap. Only immediate integers have value identity.
            let candidate = self.resolve(&self.world.decode(reference)?);
            if &candidate == key && (matches!(key, Value::Saved(_) | Value::Local(_)
                    | Value::Class(_) | Value::Symbol(_) | Value::Nil | Value::Bool(_))
                || matches!(key, Value::Integer(n) if n.bits() < 63)
                || crate::string_identity::allocation(&self.expressions.borrow(), key).is_some())
            {
                return Ok(self.world.decode(value)?);
            }
        }
        Err("WeakMap requires a captured identity hit".into())
    }

    pub(crate) fn saved_unchanged(&self, id: u64) -> bool {
        let saved = &self.world.objects[&id];
        let resolved = self.resolve(&Value::Saved(id));
        let frozen = saved["frozen"] == true;
        match saved["kind"].as_str() {
            Some("String") => {
                let arena = self.expressions.borrow();
                let Some((bytes, mode)) = arena.literal_content(&resolved) else { return false };
                let mode_matches = match saved["string_mode"].as_str().unwrap_or("utf8") {
                    "utf8" => mode == Encoding::Utf8,
                    "binary" => mode == Encoding::Binary,
                    "us_ascii" | "usascii" | "ascii" => mode == Encoding::Ascii,
                    _ => false,
                };
                mode_matches
                    && saved["bytes"].as_str().and_then(|hex| crate::value::unhex(hex).ok()) == Some(bytes)
                    && self.state.frozen_bytes.contains(&resolved) == frozen
            }
            Some(kind @ ("Array" | "Hash" | "Range")) => {
                let Ok(id) = resolved.local() else { return false };
                let Ok(current) = self.state.object(&resolved) else { return false };
                !self.state.escaped_arrays.contains(&id)
                    && self.state.frozen.contains(&id) == frozen
                    && saved_contents(&self.world, saved, kind).as_ref() == Ok(current)
            }
            _ => false,
        }
    }

}

/// Lower a String lookup across a fixed set of keys and frozen results.
pub(crate) fn finite_string_lookup(m: &mut Machine, key: &Value, pairs: &[(Value, Value)]) -> Option<Value> {
    if !(8..=1024).contains(&pairs.len()) { return None; }
    let mut probe = m.clone();
    let mut entries = Vec::with_capacity(pairs.len());
    let mut keys = std::collections::HashSet::new();
    let mut encoding = None;
    for (candidate, value) in pairs {
        let candidate = probe.materialize(candidate).ok()?;
        let bytes = probe.expressions.borrow().literal_bytes(&candidate)?;
        if !bytes.is_ascii() || !keys.insert(bytes.clone()) { return None; }
        let value = probe.materialize(value).ok()?;
        if expr::types(&value) != Some(Types::BYTES) || !crate::string_mutability::frozen(&probe, &value) {
            return None;
        }
        let mode = probe.expressions.borrow().encoding(&value)?;
        if encoding.is_some_and(|prior| prior != mode) { return None; }
        encoding = Some(mode);
        entries.push((bytes, value));
    }
    let candidates = crate::native_postconditions::Key::candidates(&probe.expressions.borrow(), key);
    let mut types = Types::OPTIONAL_BYTES;
    if let Some(candidates) = candidates {
        entries.retain(|(bytes, _)| candidates.contains(&crate::native_postconditions::Key::Bytes(bytes.clone())));
        if entries.is_empty() {
            *m = probe;
            return Some(Value::Nil);
        }
        if entries.len() == candidates.len() { types = Types::BYTES; }
    }
    let result = probe.expressions.borrow_mut().intern(expr::Expr::FiniteStringLookup {
        key: key.clone(), entries: Rc::new(entries), encoding,
    }, types);
    // All of the table's values are already frozen. The lookup observes
    // that property without mutating the caller's String state.
    *m = probe;
    Some(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escaped_snapshot_array_has_one_header_across_activations() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "ireps": [], "objects": [
                {"id": 1, "kind": "Array", "frozen": false, "elements": []},
                {"id": 2, "kind": "Array", "frozen": false, "elements": []},
                {"id": 3, "kind": "Array", "frozen": true, "elements": []},
                {"id": 4, "kind": "Array", "frozen": false, "elements": [null]}
            ]
        })).unwrap();
        let mut first_pass = Machine::new(world.clone()).unwrap();
        let local = first_pass.materialize(&Value::Saved(1)).unwrap();
        assert!(matches!(crate::request_environment::represented(&mut first_pass, &local),
            Err(Failure::NeedSharedSavedArray(1))));
        for id in [3, 4] {
            let local = first_pass.materialize(&Value::Saved(id)).unwrap();
            assert!(require_shared_array(&first_pass, &local).is_ok());
        }

        let mut caller = Machine::new(world).unwrap();
        bind_shared_arrays(&mut caller, &BTreeSet::from([1, 2]));
        let mut callee = caller.clone();
        callee.state = Default::default();
        let caller_array = caller.materialize(&Value::Saved(1)).unwrap();
        let callee_array = callee.materialize(&Value::Saved(1)).unwrap();
        assert_eq!(caller_array, callee_array);
        assert_ne!(caller_array, callee.materialize(&Value::Saved(2)).unwrap());
        assert!(callee.state.aliases.is_empty());
        let (represented, allocations) = crate::request_environment::represented(&mut callee, &callee_array).unwrap();
        assert_eq!(represented, caller_array);
        assert!(allocations.is_empty());
    }

    #[test]
    fn membership_observes_both_the_original_table_and_its_keys() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {"String": {"id": 1}, "Hash": {"id": 2}}, "methods": {}, "ireps": [],
            "objects": [
                {"id": 10, "kind": "Hash", "entries": [[{"ref": 11}, true]], "default": false},
                {"id": 11, "kind": "String", "frozen": true, "bytes": "6162"}
            ]
        })).unwrap();
        let mut m = Machine::new(world.clone()).unwrap();
        m.contracts = Some(crate::admission::Contracts::new(world));
        let query = m.expressions.borrow_mut().fresh(expr::Expr::TextParameter(0), Types::BYTES);
        let lookup = |m: &mut Machine| m.saved_hash_lookup(&Value::Saved(10), &query, false).unwrap();
        let reads = crate::state::snapshot::Reads::default();
        m.state.forbidden_saved_reads = crate::state::snapshot::Exclusions::tracking(Default::default(), reads.clone());
        assert_eq!(expr::types(&lookup(&mut m).unwrap()), Some(Types::BOOL));
        for id in [10, 11] {
            assert!(!reads.permits(&Default::default(), &im_rc::hashset![Value::Saved(id)]));
            let mut excluded = m.clone();
            excluded.state.forbidden_saved_reads.insert(Value::Saved(id));
            assert_eq!(lookup(&mut excluded), None);
        }
        m.materialize(&Value::Saved(10)).unwrap();
        assert_eq!(lookup(&mut m), None);
    }

    #[test]
    fn a_string_index_can_reject_other_scalar_tags_without_loading_the_hash() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {"String":{"id":1},"Hash":{"id":2},"Integer":{"id":3},"Symbol":{"id":4},
                "TrueClass":{"id":5},"FalseClass":{"id":6},"NilClass":{"id":7}},
            "methods": {}, "ireps": [], "objects": [
                {"id":10,"kind":"Hash","entries":[[{"ref":11},true]],"default":false},
                {"id":11,"kind":"String","frozen":true,"bytes":"6162"}
            ]
        })).unwrap();
        let mut m = Machine::new(world.clone()).unwrap();
        m.contracts = Some(crate::admission::Contracts::new(world));
        let types = Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT).union(Types::SYMBOL);
        let key = m.expressions.borrow_mut().fresh(expr::Expr::HashReadSlot {
            event: 0, types, encoding: None, environment_string: false, owned_string: false,
        }, types);
        let hit = m.saved_hash_lookup(&Value::Saved(10), &key, false).unwrap().unwrap();
        assert_eq!(expr::types(&hit), Some(Types::BOOL));
        assert!(!m.state.aliases.contains_key(&Value::Saved(10)));
        m.state.forbidden_saved_reads.insert(Value::Saved(11));
        assert_eq!(m.saved_hash_lookup(&Value::Saved(10), &key, false).unwrap(), None);
    }

    #[test]
    fn indexed_lookup_accepts_an_unchanged_materialized_string_key() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {"String": {"id": 1}, "Hash": {"id": 2}}, "methods": {}, "ireps": [],
            "objects": [
                {"id": 10, "kind": "Hash", "entries": [[{"ref": 11}, {"ref": 11}]], "default": 3},
                {"id": 11, "kind": "String", "frozen": true, "bytes": "6162", "string_mode": "utf8"}
            ]
        })).unwrap();
        let mut m = Machine::new(world.clone()).unwrap();
        m.contracts = Some(crate::admission::Contracts::new(world));
        let hash = Value::Saved(10);
        let key = Value::Saved(11);
        let get = |m: &mut Machine| m.saved_hash_lookup(&hash, &Value::text("ab"), false).unwrap();
        let original = get(&mut m).unwrap();
        assert_eq!(original, key);
        let local = m.materialize(&original).unwrap();
        assert_ne!(local, key);
        assert_eq!(get(&mut m), Some(key.clone()));
        assert_eq!(m.saved_hash_lookup(&hash, &Value::text("absent"), false).unwrap(), Some(Value::int(3)));

        let mut forbidden = m.clone();
        forbidden.state.forbidden_saved_reads.insert(key.clone());
        assert_eq!(get(&mut forbidden), None);
        let mut shadowed = m.clone();
        shadowed.state.world_ivars.insert(key.clone(), IndexMap::new());
        assert_eq!(get(&mut shadowed), None);
        let mut thawed = m.clone();
        thawed.state.frozen_bytes.remove(&local);
        assert_eq!(get(&mut thawed), None);
        let mut changed = m.clone();
        let different = Value::text("ac");
        changed.state.aliases.insert(key.clone(), different.clone());
        changed.state.frozen_bytes.insert(different);
        assert_eq!(get(&mut changed), None);
        let mut retagged = m.clone();
        let binary = retagged.expressions.borrow_mut().encoded(local, Encoding::Binary, Types::BYTES);
        retagged.state.aliases.insert(key, binary.clone());
        retagged.state.frozen_bytes.insert(binary);
        assert_eq!(get(&mut retagged), None);
        m.materialize(&hash).unwrap();
        assert_eq!(get(&mut m), None);
    }

    #[test]
    fn lookup_observes_frozen_values_without_changing_state() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "objects": [], "ireps": []
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let key = machine.expressions.borrow_mut().fresh(expr::Expr::Field(b"X".to_vec()), Types::BYTES);
        let pairs = (0..8).map(|index| {
            let value = Value::text(&format!("value{index}"));
            machine.state.frozen_bytes.insert(value.clone());
            (Value::text(&format!("key{index}")), value)
        }).collect::<Vec<_>>();
        let before = machine.state.clone();
        let result = finite_string_lookup(&mut machine, &key, &pairs).unwrap();
        assert!(machine.state == before);
        assert!(crate::string_mutability::frozen(&machine, &result));
        assert!(crate::return_region::frozen_result(&machine.expressions.borrow(), &result, &machine.state));
    }
}

/// Read packed operands without changing their reference or materializing their children.
pub(crate) fn activation_collection<'a>(
    state: &'a crate::state::State,
    world: &crate::world::World,
    value: &Value,
    kind: &str,
    accepts_mutable_saved: bool,
) -> Result<Cow<'a, Instance>, String> {
    if let Value::Saved(id) = value {
        let object = world.objects.get(id).ok_or("saved collection missing")?;
        if object["kind"] != kind {
            return Err(format!("packed operand needs {kind}"));
        }
        if state.forbidden_saved_reads.contains(value)
            || (!accepts_mutable_saved && object["frozen"] != true)
        {
            return Err("recursive saved collection needs a shared state contract".into());
        }
        if kind == "Hash" && (object["compare_by_identity"] == true || !object["default_proc"].is_null()) {
            return Err("saved Hash identity/default proc requires specialized dispatch".into());
        }
        return Ok(Cow::Owned(saved_contents(world, object, kind)?));
    }
    let object = state.object(value)?;
    if object.kind != kind {
        return Err(format!("packed operand needs {kind}"));
    }
    Ok(Cow::Borrowed(object))
}

pub(crate) fn string_content(object: &serde_json::Value) -> Result<(Vec<u8>, Encoding), String> {
    let bytes = crate::value::unhex(object["bytes"].as_str().ok_or("saved String bytes")?)?;
    // The snapshot's encoding field describes its byte transport.
    // Guest String character semantics use string_mode, defaulting to UTF-8.
    let mode = object["string_mode"].as_str().unwrap_or("utf8");
    let encoding = match mode {
        "utf8" => Encoding::Utf8,
        "binary" => Encoding::Binary,
        "us_ascii" | "usascii" | "ascii" => Encoding::Ascii,
        _ => return Err(format!("saved String mode: {mode}")),
    };
    Ok((bytes, encoding))
}

pub(crate) fn saved_contents(
    world: &crate::world::World,
    object: &serde_json::Value,
    kind: &str,
) -> Result<Instance, String> {
    let data = if kind == "Range" {
        vec![
            world.decode(object.get("begin").ok_or("saved Range begin")?)?,
            world.decode(object.get("end").ok_or("saved Range end")?)?,
            Value::Bool(object["exclude_end"].as_bool().ok_or("saved Range exclusion flag")?),
        ]
    } else if kind == "Array" {
        object["elements"]
            .as_array()
            .ok_or("saved Array elements")?
            .iter()
            .map(|x| world.decode(x))
            .collect::<Result<Vec<_>, _>>()?
    } else {
        vec![]
    };
    let pairs = if kind == "Hash" {
        object["entries"]
            .as_array()
            .ok_or("saved Hash entries")?
            .iter()
            .map(|p| Ok((world.decode(&p[0])?, world.decode(&p[1])?)))
            .collect::<Result<Vec<_>, String>>()?
    } else {
        vec![]
    };
    let ivars = object["ivars"]
        .as_object()
        .map(|m| {
            m.iter()
                .map(|(k, v)| Ok((k.clone(), world.decode(v)?)))
                .collect::<Result<IndexMap<_, _>, String>>()
        })
        .transpose()?
        .unwrap_or_default();
    let default = world.decode(&object["default"])?;
    Ok(Instance {
        class: object["class"].as_str().unwrap_or(kind).to_owned(),
        kind: kind.to_owned(), ivars, data, pairs, default, site: IndexMap::new(),
        hash_indexed: kind == "Hash",
        hash_index: None,
    })
}
