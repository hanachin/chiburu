//! Lazy request-local materialization preserves aliases and cycles from the initialization image.
pub(crate) mod records;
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

// Array#freeze is shallow. A mutable String may be constructed at the
// entry point only if that slot is the unique owner in the initial image.
// The Array itself may have any number of references, including constants.
fn array_seed(m: &Machine, id: u64) -> Option<(expr::ArraySeed, Types)> {
    let world = &m.world;
    let array = world.objects.get(&id)?;
    if array["kind"] != "Array" || !array["frozen"].is_boolean() || !array["singleton_class"].is_null()
        || array.get("class").is_some_and(|s| s != "Array")
        || !array["ivars"].is_null() && !array["ivars"].as_object().is_some_and(|v| v.is_empty())
    { return None; }
    let items = array["elements"].as_array()?;
    if items.is_empty() { return None; }
    crate::load_hints::inputs::opaque();
    let mut owned = BTreeSet::new();
    let mut values = Vec::with_capacity(items.len());
    let mut types = Types(0);
    for raw in items {
        let item = match world.decode(raw).ok()? {
            Value::Saved(child) => {
                let string = world.objects.get(&child)?;
                if string["kind"] != "String" || string["frozen"] != false
                    || string.get("class").is_some_and(|s| s != "String")
                    || !string["singleton_class"].is_null()
                    || !string["ivars"].is_null() && !string["ivars"].as_object().is_some_and(|v| v.is_empty())
                    || !owned.insert(child)
                { return None; }
                let (bytes, mode) = string_content(string).ok()?;
                if mode != Encoding::Utf8 { return None; }
                Value::Bytes(bytes.into())
            }
            value @ (Value::Nil | Value::Bool(_) | Value::Symbol(_)) => value,
            value @ Value::Integer(_) if crate::instance_projection::integer_value(m, &value).is_some() => value,
            _ => return None,
        };
        types = types.union(crate::runtime_hashes::type_with_symbol(&item)?);
        values.push(item);
    }
    if !owned.is_empty() && (records::reaches(&world.snapshot, &owned)
        || world.classes.values().any(|v| records::reaches(v, &owned))
        || world.records.values().any(|v| records::reaches(v, &owned))
        || world.objects.iter().any(|(&other, v)| other != id && records::reaches(v, &owned)))
    { return None; }
    let seed = if array["frozen"] == true {
        expr::ArraySeed::Frozen(values)
    } else {
        expr::ArraySeed::Mutable { items: values }
    };
    Some((seed, types))
}

/// A native allocation of initialized storage would give aliases in other
/// activations a different header. Restart with a request-owned header at
/// every use of that snapshot ID, including uses before the first escape.
pub(crate) fn require_shared_array(m: &Machine, value: &Value) -> Result<(), Failure> {
    require_array_header(m, value, false)
}

// A mutable prefix can already have a local header and a new element
// contract after an in-place walk. Keep that representation until an
// actual zero-trip input needs an address shared with the initial image.
fn require_array_header(m: &Machine, value: &Value, initial: bool) -> Result<(), Failure> {
    let saved = match value {
        Value::Saved(id) if initial => *id,
        Value::Local(id) if m.state.heap.get(id).is_some_and(|object| object.kind == "Array") => {
            let Some(id) = m.state.aliases.iter().find_map(|(k, v)| match k {
                Value::Saved(id) if v == value => Some(*id),
                _ => None,
            }) else { return Ok(()) };
            id
        }
        _ => return Ok(()),
    };
    crate::load_hints::inputs::array_policy();
    if !m.native_admission.borrow().shared_saved_arrays_disabled
        && (empty_plain_array(&m.world, saved)
            || (initial || m.world.objects.get(&saved).is_some_and(|o| o["frozen"] == true))
                && m.world.dispatch_unchanged() && array_seed(m, saved).is_some())
    {
        return Err(Failure::NeedSharedSavedArray(saved));
    }
    Ok(())
}

fn empty_plain_hash(world: &crate::world::World, id: u64) -> bool {
    world.objects.get(&id).is_some_and(|o| {
        o["kind"] == "Hash" && o["frozen"] == false && o["singleton_class"].is_null()
            && o.get("class").is_none_or(|name| name == "Hash")
            && o["default"].is_null() && o["default_proc"].is_null()
            && o["compare_by_identity"] != true && o["ruby2_keywords_hash"] != true
            && (o["ivars"].is_null() || o["ivars"].as_object().is_some_and(|v| v.is_empty()))
            && o["entries"].as_array().is_some_and(Vec::is_empty)
    })
}

pub(crate) fn require_initial_collection(m: &Machine, value: &Value, types: Types) -> Result<(), Failure> {
    if types == Types::ARRAY {
        return require_array_header(m, value, true);
    }
    let saved = match value {
        Value::Saved(id) => Some(*id),
        // A previous trip may have added entries. Initial emptiness is
        // a property of the saved object, not of this local version.
        Value::Local(id) if m.state.heap.get(id).is_some_and(|object| object.kind == "Hash")
            && !m.state.frozen.contains(id) =>
            m.state.aliases.iter().find_map(|(k, v)| match k {
                Value::Saved(id) if v == value => Some(*id),
                _ => None,
            }),
        _ => None,
    };
    if let Some(id) = saved.filter(|&id| empty_plain_hash(&m.world, id) && m.world.dispatch_unchanged()) {
        return Err(Failure::NeedSharedSavedHash(id, Box::new(crate::runtime_hashes::snapshot::Layout::Empty)));
    }
    Ok(())
}

// All headers required by one join are known before allocating its
// operands. Publish the complete demand in one restart. Each header
// still goes through the ordinary snapshot and dispatch checks.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Headers {
    arrays: BTreeSet<u64>,
    hashes: BTreeSet<u64>,
}

impl Headers {
    pub(crate) fn require<'a>(m: &Machine, fields: impl Iterator<Item = &'a crate::symbolic::join::Field>)
        -> Result<(), Failure>
    {
        let mut headers = Self::default();
        for field in fields.filter(|f| f.domain.collection.is_some()) {
            match require_initial_collection(m, &field.initial, field.domain.types) {
                Err(Failure::NeedSharedSavedArray(id)) => { headers.arrays.insert(id); }
                Err(Failure::NeedSharedSavedHash(id, layout))
                    if matches!(*layout, crate::runtime_hashes::snapshot::Layout::Empty) =>
                { headers.hashes.insert(id); }
                other => other?,
            }
        }
        if headers.arrays.is_empty() && headers.hashes.is_empty() { return Ok(()); }
        Err(Failure::NeedSharedSavedCollections(Box::new(headers)))
    }

    pub(crate) fn install(&self, pass: &mut crate::native_admission::Pass) -> bool {
        let count = pass.shared_saved_arrays.len() + pass.shared_saved_hashes.len();
        pass.shared_saved_arrays.extend(&self.arrays);
        let hashes = pass.shared_saved_hashes.len();
        for &id in &self.hashes {
            pass.shared_saved_hashes.entry(id).or_insert(crate::runtime_hashes::snapshot::Layout::Empty);
        }
        if pass.shared_saved_hashes.len() != hashes { pass.revision += 1; }
        pass.shared_saved_arrays.len() + pass.shared_saved_hashes.len() != count
    }
}

pub(crate) fn bind_shared_collections(m: &mut Machine, ids: &BTreeSet<u64>) -> Result<(), Failure> {
    let mut bindings = std::collections::BTreeMap::new();
    for &id in ids {
        let array = m.expressions.borrow_mut().intern(expr::Expr::SavedArray(id), Types::ARRAY);
        let regions = if empty_plain_array(&m.world, id) {
            m.array_facts.set_shape(&array, crate::array_facts::Shape::default());
            crate::heap_regions::Regions::shared_scalar_array()
        } else {
            let (seed, types) = array_seed(m, id).ok_or("saved Array has an unrepresented initial alias")?;
            let frozen = seed.frozen();
            if frozen && !m.expressions.borrow().shared_collection_freeze {
                return Err(Failure::NeedSharedCollectionFreeze);
            }
            if types.contains(Types::BYTES) {
                crate::heap_strings::store_unfrozen(m, crate::heap_strings::Slot::Array, Some(Encoding::Utf8));
            }
            m.expressions.borrow_mut().saved_array_seeds.insert(id, seed);
            let mut regions = crate::heap_regions::Regions::writable_array(types);
            if frozen { regions.whole.levels[0].array_writes = 0; }
            regions
        };
        m.expressions.borrow_mut().set_heap_regions(&array, regions);
        bindings.insert(id, array);
    }
    // A snapshot object can appear under multiple constants or fields.
    // Allocate one header per RubyState, including when a loop runs zero times.
    for (&id, layout) in &m.native_admission.borrow().shared_saved_hashes {
        if !matches!(layout, crate::runtime_hashes::snapshot::Layout::Empty) { continue; }
        if !empty_plain_hash(&m.world, id) { return Err("saved Hash is no longer empty".into()); }
        let hash = m.expressions.borrow_mut().intern(expr::Expr::SavedHash(expr::HashPartition::Whole(id)), Types::HASH);
        m.expressions.borrow_mut().set_heap_regions(&hash, crate::heap_regions::Regions::writable_hash(Types::OPTIONAL_BYTES));
        // This is a fact at RubyState creation, not a property of the
        // shared header. Aliases and backedges can add keys later.
        m.iterator_hash_reads.set_bound(hash.clone(), Default::default());
        bindings.insert(id, hash);
    }
    m.shared_saved_collections = Rc::new(bindings);
    Ok(())
}

#[derive(Debug, Eq, Hash, PartialEq)]
enum Key {
    // No HashIndex is built for a table containing nil. A nil probe
    // can therefore only miss, after checking the default contract.
    Nil,
    Symbol(Rc<str>),
    Integer(i64),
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
        let partitioned = !hash["default_proc"].is_null();
        // Bound each generated index independently. Default-proc Hashes
        // can have one index per key domain.
        const LIMIT: usize = 1024;
        let capacity = if partitioned { 2 * LIMIT } else { LIMIT };
        if entries.len() > capacity || hashes.is_some_and(|hashes| hashes.len() != entries.len()) {
            return None;
        }
        let mut index = std::collections::HashMap::with_capacity(entries.len());
        let mut string_keys = Vec::new();
        for (position, row) in entries.iter().enumerate() {
            let [key, value] = row.as_array()?.as_slice() else { return None };
            let (key, hash) = match world.decode(key).ok()? {
                number @ Value::Integer(_) if partitioned => {
                    let n = number.small().ok()?;
                    (Key::Integer(n), ((n as u64) << 3) | 1)
                }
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
        if string_keys.len() > LIMIT || entries.len() - string_keys.len() > LIMIT { return None; }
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

    fn symbol_lookup(&self, m: &Machine, probe: &Value, partition: Option<expr::HashPartition>) -> Option<Value> {
        use expr::HashPartition::*;
        let mut entries = Vec::with_capacity(self.entries.len());
        for (key, value) in &self.entries {
            // Check the entire value domain even when this read only
            // observes one partition. Both share a single write layout.
            if !matches!(value, Value::Symbol(_)) { return None; }
            let bytes = match (key, partition) {
                (Key::Ascii(bytes), None | Some(Strings(_))) => bytes.clone(),
                (Key::Integer(n), Some(Integers(_))) => n.to_string().into_bytes(),
                (Key::Ascii(_), Some(Integers(_))) | (Key::Integer(_), Some(Strings(_))) => continue,
                _ => return None,
            };
            entries.push((bytes, value.clone()));
        }
        if entries.is_empty() { return Some(Value::Nil); }
        entries.sort_unstable_by(|a, b| a.0.cmp(&b.0));
        Some(m.expressions.borrow_mut().intern(expr::Expr::FiniteStringLookup {
            key: probe.clone(), entries: Rc::new(entries), encoding: None,
        }, Types::SYMBOL.union(Types::NIL)))
    }

}

impl Machine {
    pub(crate) fn saved_symbol_entries(&self, partition: expr::HashPartition, key: &Value) -> Option<Value> {
        let (expr::HashPartition::Integers(id) | expr::HashPartition::Strings(id)) = partition else { return None };
        let index = HashIndex::from_snapshot(&self.world, &self.world.objects[&id])?;
        if !index.valid_keys(self) { return None; }
        index.symbol_lookup(self, key, Some(partition))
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
            Value::Nil if matches!(receiver, Value::Saved(_))
                && self.native_frame.is_some() => Types::NIL,
            _ => return Ok(None),
        };
        if membership && types != Types::SYMBOL { return Ok(None); }
        if types == Types::BYTES {
            return self.saved_string_dispatch(receiver, &key, implicit, destination);
        }
        // A nullable tag can select an actual nil key. Split at the read
        // and preserve the saved table's own default on either miss.
        let nil_key = key == Value::Nil;
        let symbols = nil_key || types == Types::SYMBOL || types == Types::SYMBOL.union(Types::NIL);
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
        let owner = if nil_key { "NilClass" } else if symbols { "Symbol" } else { "Integer" };
        let pairs = table.pairs.iter().filter(|(candidate, _)| if nil_key {
            *candidate == Value::Nil
        } else if symbols {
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
        if nil_key || matches!(key, Value::Symbol(_)) {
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
            if types.subset(Types::OPTIONAL_BYTES)
                || types.contains(Types::BYTES) && types.subset(scalar.union(Types::INSTANCE)))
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
                let Some(value) = index.symbol_lookup(self, &probe, None) else { return Ok(None) };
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
        // A represented row can share a field with a String. The
        // String index rejects non-String tags before loading any bytes.
        // It is safe to take that miss only for ordinary identity keys:
        // a user-defined hash or equality method could have effects.
        if dynamic_table && expr::types(&probe).is_some_and(|t| t.contains(Types::INSTANCE)) {
            let Ok(owner) = crate::arrays::objects::live::class(self, &probe) else { return Ok(None) };
            for selector in ["hash", "eql?"] {
                if self.world.lookup(&owner, selector, false, true, false, None)?
                    != self.world.lookup("Object", selector, false, true, false, None)?
                    || self.contracts.as_mut().unwrap().intrinsic(&mut self.world, &owner, selector, false).is_err()
                {
                    return Ok(None);
                }
            }
        }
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
        let strings = expr::types(key).is_some_and(|t|
            t.subset(Types::OPTIONAL_BYTES.union(Types::SYMBOL).union(Types::INSTANCE)))
            && (self.native_frame.is_some() || self.array_callback_depth != 0
                && self.world.objects.get(id).is_some_and(|o| o["frozen"] == true));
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
        let symbols = expr::types(key) == Some(Types::SYMBOL) && object["frozen"] == true
            && items.iter().all(|v| matches!(v, Value::Symbol(_)));
        if strings && !symbols {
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
            // Array#include? dispatches == on the elements. The saved
            // Strings can only match a non-String via implicit conversion.
            // Test that protocol before ruling out other variants of a row.
            if let Value::Dynamic { id, types } = key {
                if types.contains(Types::INSTANCE) {
                    let class = crate::arrays::objects::live::class(self, key)?;
                    if crate::reflection::presence(&self.world, &class, "to_str")?.0
                        || crate::reflection::response_hook(&mut self.world, &class)?.is_some()
                    { return Ok(None); }
                }
                for (tag, owner) in [(Types::SYMBOL, "Symbol"), (Types::NIL, "NilClass")] {
                    if types.contains(tag) && crate::reflection::presence(&self.world, owner, "to_str")?.0 {
                        return Ok(None);
                    }
                }
                if !types.subset(Types::OPTIONAL_BYTES) {
                    if !types.contains(Types::BYTES) { return Ok(Some(Value::Bool(false))); }
                    let test = self.expressions.borrow_mut().intern(expr::Expr::TypeTest {
                        value: key.clone(), accepted: 8,
                    }, Types::BOOL);
                    match crate::branch_facts::known(self, &test) {
                        Some(false) => return Ok(Some(Value::Bool(false))),
                        Some(true) => return Ok(Some(self.string_membership(
                            &Value::Dynamic { id: *id, types: Types::BYTES }, keys, false))),
                        None => return Err(Failure::Refine(test)),
                    }
                }
            }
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
        if !symbols { return Ok(None); }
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
    fn only_empty_plain_hashes_can_share_a_whole_snapshot_header() {
        use crate::runtime_hashes::snapshot::Layout;
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "ireps": [], "objects": [
                {"id": 1, "kind": "Hash", "frozen": false, "entries": []},
                {"id": 2, "kind": "Hash", "frozen": false, "entries": []},
                {"id": 3, "kind": "Hash", "frozen": true, "entries": []},
                {"id": 4, "kind": "Hash", "frozen": false, "entries": [[null, null]]},
                {"id": 5, "kind": "Hash", "frozen": false, "entries": [], "default": true},
                {"id": 6, "kind": "Hash", "frozen": false, "entries": [], "compare_by_identity": true},
                {"id": 7, "kind": "Hash", "frozen": false, "entries": [], "default_proc": {"ref": 8}}
            ]
        })).unwrap();
        let mut caller = Machine::new(world).unwrap();
        caller.world.cache_analysis();
        for id in 3..=7 {
            assert!(!empty_plain_hash(&caller.world, id));
        }
        for id in [1, 2] {
            let Err(Failure::NeedSharedSavedHash(owner, layout)) =
                require_initial_collection(&caller, &Value::Saved(id), Types::HASH) else { panic!("missing header") };
            assert_eq!(id, owner);
            assert_eq!(*layout, Layout::Empty);
        }
        use crate::symbolic::join::{Domain, Field};
        let fields = [1, 1, 2, 3].map(|id| Field {
            initial: Value::Saved(id), presence: None,
            domain: Domain { types: Types::HASH, modes: crate::heap_strings::Modes::EMPTY,
                shape: None, collection: Some(Default::default()) },
        });
        let Err(Failure::NeedSharedSavedCollections(headers)) = Headers::require(&caller, fields.iter())
            else { panic!("missing combined header demand") };
        assert_eq!(headers.hashes, BTreeSet::from([1, 2]));
        assert!(headers.install(&mut caller.native_admission.borrow_mut()));
        assert!(!headers.install(&mut caller.native_admission.borrow_mut()));
        bind_shared_collections(&mut caller, &BTreeSet::new()).unwrap();
        let mut callee = caller.clone();
        callee.state = Default::default();
        let hash = caller.materialize(&Value::Saved(1)).unwrap();
        assert_eq!(expr::types(&hash), Some(Types::HASH));
        assert_eq!(hash, callee.materialize(&Value::Saved(1)).unwrap());
        assert_ne!(hash, callee.materialize(&Value::Saved(2)).unwrap());
    }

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
        bind_shared_collections(&mut caller, &BTreeSet::from([1, 2])).unwrap();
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
    fn initial_elements_are_independent_of_array_freeze_and_write_bounds() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {"Array":{"id":1}}, "methods": {}, "ireps": [],
            "objects":[
                {"id":10,"kind":"Array","frozen":false,"elements":[true,false]},
                {"id":11,"kind":"Array","frozen":true,"elements":[true,false]}
            ]
        })).unwrap();
        let mut caller = Machine::new(world).unwrap();
        caller.world.cache_analysis();
        let initialized = Value::Saved(10);
        let mut local_owner = caller.clone();
        let local = local_owner.materialize(&initialized).unwrap();
        assert!(require_shared_array(&local_owner, &local).is_ok());
        assert!(matches!(require_initial_collection(&local_owner, &local, Types::ARRAY),
            Err(Failure::NeedSharedSavedArray(10))));
        assert!(matches!(require_initial_collection(&caller, &initialized, Types::ARRAY),
            Err(Failure::NeedSharedSavedArray(10))));
        bind_shared_collections(&mut caller, &BTreeSet::from([10])).unwrap();
        let mutable = caller.resolve(&initialized);
        caller.expressions.borrow_mut().shared_collection_freeze = true;
        bind_shared_collections(&mut caller, &BTreeSet::from([10, 11])).unwrap();
        let frozen = caller.resolve(&Value::Saved(11));
        let arena = caller.expressions.borrow();
        let seeds = &arena.saved_array_seeds;
        assert_eq!(seeds[&10].items(), seeds[&11].items());
        assert!(!seeds[&10].frozen());
        assert!(seeds[&11].frozen());
        assert_eq!(arena.heap_regions(&mutable).unwrap().whole.writes(Types::ARRAY), Types::BOOL);
        assert_eq!(arena.heap_regions(&frozen).unwrap().whole.writes(Types::ARRAY), Types(0));
        for seed in seeds.values() {
            let encoded = serde_json::to_vec(seed).unwrap();
            assert_eq!(&serde_json::from_slice::<expr::ArraySeed>(&encoded).unwrap(), seed);
        }
    }

    #[test]
    fn frozen_array_seeds_preserve_the_identity_of_each_mutable_element() {
        let mut image = serde_json::json!({
            "classes": {"String":{"id":1},"Array":{"id":2}}, "methods": {}, "ireps": [],
            "objects":[
                {"id":10,"kind":"Array","frozen":true,"elements":[{"ref":11},{"ref":12}]},
                {"id":11,"kind":"String","frozen":false,"bytes":"6162"},
                {"id":12,"kind":"String","frozen":false,"bytes":"6162"}
            ]
        });
        let machine = |snapshot| Machine::new(crate::world::World::new(snapshot).unwrap()).unwrap();
        let mut first = machine(image.clone());
        first.world.cache_analysis();
        let saved = Value::Saved(10);
        let local = first.materialize(&saved).unwrap();
        assert!(matches!(require_shared_array(&first, &local), Err(Failure::NeedSharedSavedArray(10))));
        let mut caller = machine(image.clone());
        caller.expressions.borrow_mut().shared_collection_freeze = true;
        bind_shared_collections(&mut caller, &BTreeSet::from([10])).unwrap();
        let mut callee = caller.clone();
        callee.state = Default::default();
        let header = caller.resolve(&saved);
        assert_eq!(callee.resolve(&saved), header);
        let arena = caller.expressions.borrow();
        assert_eq!(arena.saved_array_seeds[&10].items().len(), 2);
        assert!(arena.saved_array_seeds[&10].frozen());
        assert_eq!(arena.heap_regions(&header).unwrap().whole.writes(Types::ARRAY), Types(0));
        image["objects"][0]["elements"][1]["ref"] = 11.into();
        assert!(array_seed(&machine(image.clone()), 10).is_none());
        image["objects"][0]["elements"][1]["ref"] = 12.into();
        image["classes"]["Array"]["constants"] = serde_json::json!({"EXTERNAL": {"ref":11}});
        assert!(array_seed(&machine(image), 10).is_none());
    }

    #[test]
    fn the_non_string_arm_of_a_membership_test_stays_a_miss() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {"String":{"id":1},"Array":{"id":2},"Symbol":{"id":3},"NilClass":{"id":4}},
            "methods": {}, "ireps": [], "objects": [
                {"id":10,"kind":"Array","frozen":true,"elements":[{"ref":11}]},
                {"id":11,"kind":"String","frozen":true,"bytes":"6162"}
            ]
        })).unwrap();
        let mut m = Machine::new(world.clone()).unwrap();
        m.contracts = Some(crate::admission::Contracts::new(world));
        m.array_callback_depth = 1;
        for types in [Types::SYMBOL.union(Types::NIL), Types::SYMBOL] {
            let key = m.expressions.borrow_mut().fresh(expr::Expr::HashReadSlot {
                event: 0, types, encoding: None, environment_string: false, owned_string: false,
            }, types);
            assert_eq!(m.saved_array_member(&Value::Saved(10), &key, false).unwrap(), Some(Value::Bool(false)));
        }
        assert!(m.state.aliases.is_empty());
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
    fn a_string_index_only_rejects_rows_with_checked_key_methods() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {"String":{"id":1},"Hash":{"id":2},"Object":{"id":3},"Symbol":{"id":4},
                "NilClass":{"id":5},"Item":{"id":6,"superclass":"Object"}},
            "methods": {}, "ireps": [], "objects": [
                {"id":10,"kind":"Hash","entries":[[{"ref":11},true]],"default":false},
                {"id":11,"kind":"String","frozen":true,"bytes":"6162"}
            ]
        })).unwrap();
        let mut m = Machine::new(world.clone()).unwrap();
        m.contracts = Some(crate::admission::Contracts::new(world));
        let types = Types::OPTIONAL_BYTES.union(Types::SYMBOL).union(Types::INSTANCE);
        let key = m.expressions.borrow_mut().fresh(expr::Expr::HashReadSlot {
            event: 0, types, encoding: None, environment_string: false, owned_string: false,
        }, types);
        let get = |m: &mut Machine| m.saved_hash_lookup(&Value::Saved(10), &key, false).unwrap();
        assert_eq!(get(&mut m), None);
        let rows = m.expressions.borrow_mut().fresh(expr::Expr::TextParameter(0), Types::ARRAY);
        crate::arrays::objects::live::indexed_row(&m, &rows, &key, "Item", []);
        assert_eq!(expr::types(&get(&mut m).unwrap()), Some(Types::BOOL));
        m.state.forbidden_saved_reads.insert(Value::Saved(10));
        assert_eq!(get(&mut m), None);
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
