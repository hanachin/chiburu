//! Ordered reads and writes of a request-local, nil-default String-key Hash.
pub(crate) mod snapshot;
pub(crate) mod nested;
mod row_table;

use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    expr::{self, Expr, Expressions, PureOp, Types},
    hash_read_facts::Key,
    heap_strings::{self, Slot},
    machine::{Call, Machine, Step},
    plan::HashInitializer,
    value::Value,
};

pub(crate) const PARAMS_VALUE: Types =
    Types(Types::OPTIONAL_BYTES.0 | Types::ARRAY.0 | Types::QUERY_PARAMS.0);
pub(crate) const NATIVE_COLLECTION_VALUE: Types = Types(PARAMS_VALUE.0 | Types::INDIFFERENT_HASH.0);
pub(crate) const INDIFFERENT_VALUE: Types = Types(Types::OPTIONAL_BYTES.0 | Types::ARRAY.0 | Types::INDIFFERENT_HASH.0);
const PARAMS_ARRAY_ITEM: Types = Types(Types::OPTIONAL_BYTES.0 | Types::QUERY_PARAMS.0);
const COPY_SCALAR_VALUES: Types = Types(Types::OPTIONAL_BYTES.0 | Types::INT.0 | Types::BOOL.0);

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct CopySite {
    record: u64,
    pc: usize,
    kind: CopyDomain,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum CopyDomain {
    Values(u16),
    DecodedKeys,
}

impl CopySite {
    pub(crate) fn relink(self, links: &crate::load_hints::links::Links) -> Result<Self, &'static str> {
        Ok(Self { record: links.current(self.record)?, ..self })
    }
}

// Only the fresh root can change its key set. Nested Hashes retain the
// decoder's original key domain, including through a shallow copy.
pub(crate) fn decoded_tree(m: &Machine, value: &Value, keys: Types) {
    let mut regions = crate::heap_regions::Regions::wire_tree(keys);
    let mut arena = m.expressions.borrow_mut();
    if let (Some(frame), Value::Dynamic { id, .. }) = (m.stack.last(), value) {
        let site = CopySite { record: frame.record.id, pc: frame.pc, kind: CopyDomain::DecodedKeys };
        crate::load_hints::inputs::hash_copy(site);
        if let Some(extra) = m.native_admission.borrow().hash_copy_domains.get(&site) {
            regions.whole.levels[0].hash_keys |= extra.0;
        }
        arena.hash_copy_sites.insert(*id, site);
    }
    arena.set_heap_regions(value, regions);
}

fn check_key_store(m: &Machine, hash: &Value, keys: Types) -> Result<(), Failure> {
    let arena = m.expressions.borrow();
    if keys.subset(key_domain(&arena, hash)) { return Ok(()); }
    if let Value::Dynamic { id, .. } = hash {
        if let Some(&site) = arena.hash_copy_sites.get(id).filter(|s| s.kind == CopyDomain::DecodedKeys) {
            // Replay the producer. An alias or loop backedge may have
            // observed the older key set before this store was reached.
            if m.native_admission.borrow_mut().widen_hash_copy(site, keys) {
                return Err(Failure::NeedHashCopyDomain(site));
            }
        }
    }
    Err("runtime Hash write changes the key type domain".into())
}

fn copy_domain_failure(m: &Machine, hash: &Value, incoming: Types, reason: &str) -> Failure {
    let Value::Dynamic { id, .. } = hash else { return reason.into() };
    let arena = m.expressions.borrow();
    if !value_domain(&arena, hash).union(incoming).subset(COPY_SCALAR_VALUES) {
        return reason.into();
    }
    let site = arena.hash_copy_sites.get(id).copied().filter(|s| matches!(s.kind, CopyDomain::Values(_)));
    drop(arena);
    if let Some(site) = site.filter(|s| m.native_admission.borrow_mut().widen_hash_copy(*s, incoming)) {
        return Failure::NeedHashCopyDomain(site);
    }
    reason.into()
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Allocation {
    Instance { event: u32, fields: Vec<expr::FieldKey>, items: Vec<Value> },
    Array { event: u32, items: Vec<Value>, frozen: bool },
    Binding { event: u32, fields: [Value; 3] },
    Exception { event: u32, fields: [Value; 3] },
    SplitArray { event: u32, source: Value },
    ArrayCopy { event: u32, source: Value, length: Option<usize> },
    HashCopy { event: u32, source: Value },
    Hash { event: u32, pairs: Vec<Value>, types: Types, frozen: bool },
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum MergeInput {
    Hash(Value),
    Pairs(Vec<Value>),
    /// Flat, ordered key/value array. The keys are already the source Hash's stored keys.
    StoredEntries(Value),
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum ArrayEdit { Compact, Flatten }

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Action {
    Scanner { op: crate::string_scanner::Op, event: u32, args: Vec<Value> },
    NativeCall { function: usize, event: u32, receiver: Option<String>, writes_receiver: bool, args: Vec<Value>, trace: Value, allocations: Vec<Allocation> },
    Materialize { allocations: Vec<Allocation> },
    FreshCollection { allocations: Vec<Allocation> },
    HandlerValues { event: u32, values: Vec<Value> },
    ReadBinding { event: u32, binding: Value, presence: bool },
    ReadExceptionBinding { event: u32, binding: Value },
    WriteBinding { binding: Value, value: Value, tag: Option<Value>, allocations: Vec<Allocation> },
    DeleteBinding { event: u32, binding: Value },
    ExceptionCause { target: Value, value: Value, allocations: Vec<Allocation> },
    FreezeString { event: Option<u32>, value: Value },
    FreezeCollection { value: Value },
    ReplaceString { target: Value, source: Value, copy_encoding: bool },
    RetagString { target: Value, encoding: expr::Encoding },
    InspectCollection { event: u32, value: Value },
    JoinArray { event: u32, array: Value, separator: Value },
    Snapshot {
        event: u32,
        value: Value,
    },
    Count {
        event: u32,
        hash: Value,
        empty: bool,
    },
    Read {
        event: u32,
        hash: Value,
        key: Value,
        contains: bool,
    },
    Delete {
        event: u32,
        hash: Value,
        key: Value,
    },
    Clear {
        hash: Value,
    },
    ShiftHash { event: u32, hash: Value },
    Copy {
        event: u32,
        hash: Value,
        types: Types,
    },
    Merge {
        replace: bool,
        hash: Value,
        inputs: Vec<MergeInput>,
        allocations: Vec<Allocation>,
    },
    Write {
        hash: Value,
        pair: Value,
        current_key: Option<crate::ids::ExprId>,
        allocations: Vec<Allocation>,
    },
    ClearArray { array: Value },
    ConcatArray { array: Value, source: Value },
    PushArray {
        array: Value,
        items: Vec<Value>,
        allocations: Vec<Allocation>,
    },
    LastArray {
        event: u32,
        array: Value,
    },
    ArrayAt {
        event: u32,
        array: Value,
        index: Value,
    },
    StoreField { row: Value, field: expr::FieldKey, value: Value, allocations: Vec<Allocation> },
    PopArray {
        event: u32,
        array: Value,
    },
    ShiftArray {
        event: u32,
        array: Value,
    },
    EditArray {
        edit: ArrayEdit,
        event: u32,
        array: Value,
    },
}

pub(crate) fn value_domain(arena: &Expressions, hash: &Value) -> Types {
    let Value::Dynamic { id, types } = hash else { return Types::OPTIONAL_BYTES };
    if matches!(arena.nodes[id.0 as usize], Expr::EachHash { .. })
        || arena.heap_regions(hash).is_some_and(|r| r.columns().is_some()
            || matches!(arena.nodes[id.0 as usize], Expr::CollectionSlot { .. })
                && r.whole.levels[0].hash_key_types() == Types::SYMBOL)
    {
        if let Some(values) = arena.heap_regions(hash).and_then(|regions| regions.whole.values(Types::HASH)) {
            return values;
        }
    }
    if *types == Types::QUERY_PARAMS {
        return PARAMS_VALUE;
    }
    if let Some(crate::host::Scalar::StringMap(map)) = arena.wire_shape(hash) {
        return map.value_types();
    }
    match &arena.nodes[id.0 as usize] {
        Expr::HeapParameter { values }
        | Expr::NativeValue { field: 0, hash_values: Some(values), .. } => *values,
        Expr::EachHash { values: Some(types), .. }
        | Expr::CollectionSlot { values: Some(types), .. } => *types,
        _ if *types == Types::INDIFFERENT_HASH => INDIFFERENT_VALUE,
        _ => arena.heap_regions(hash).and_then(|domains| domains.whole.values(*types)).unwrap_or(Types::OPTIONAL_BYTES),
    }
}

pub(crate) fn empty_collector(state: &crate::state::State, id: u64) -> bool {
    state.heap.get(&id).is_some_and(|obj| obj.kind == "Hash" && obj.class == "Hash"
        && obj.pairs.is_empty() && obj.default == Value::Nil && obj.ivars.is_empty()
        && obj.site.is_empty()) && !state.runtime_hashes.contains_key(&id)
}

// The default lives in the lexical activation. Publish only the entries
// and retain the local receiver for dispatch on a miss.
pub(crate) fn callback_collector(state: &crate::state::State, id: u64) -> bool {
    state.heap.get(&id).is_some_and(|obj| obj.kind == "Hash" && obj.class == "Hash"
        && obj.pairs.is_empty() && crate::hash_defaults::callback(&obj.default).is_some()
        && obj.ivars.is_empty() && obj.site.is_empty()) && !state.runtime_hashes.contains_key(&id)
}

fn local_default(m: &Machine, receiver: &Value) -> Option<Value> {
    // Runtime entries are no longer readable through State::object.
    // The default slot alone is still owned by the lexical receiver.
    let Value::Local(id) = receiver else { return None };
    let hash = m.state.heap.get(id)?;
    (hash.kind == "Hash" && hash.class == "Hash" && hash.default != Value::Nil)
        .then(|| hash.default.clone())
}

pub(crate) fn dictionary(m: &mut Machine, id: u64) -> Result<Action, Failure> {
    collector(m, id, crate::heap_regions::Regions::dictionary())
}

pub(crate) fn collector(m: &mut Machine, id: u64, regions: crate::heap_regions::Regions) -> Result<Action, Failure> {
    let mut allocations = Vec::new();
    allocate_dictionary(m, id, regions, &mut allocations)?;
    Ok(Action::Materialize { allocations })
}

pub(crate) fn object_index(m: &mut Machine, id: u64, rows: crate::ids::ExprId) -> Result<Action, Failure> {
    use crate::arrays::objects::live;
    if !(empty_collector(&m.state, id) || callback_collector(&m.state, id)) || m.state.frozen.contains(&id) {
        return Err("object index requires an empty Hash".into());
    }
    let domain = Types::INSTANCE.union(Types::NIL);
    let (event, hash) = collection_slot(m, Types::HASH, Some(domain));
    let mut arena = m.expressions.borrow_mut();
    live::bind(&mut arena, &hash, live::Shape { rows, member: 0 });
    arena.set_heap_regions(&hash, crate::heap_regions::Regions::writable_hash(domain));
    m.state.runtime_hashes.insert(id, hash);
    Ok(Action::Materialize { allocations: vec![Allocation::Hash {
        event, pairs: vec![], types: Types::HASH, frozen: false,
    }] })
}

pub(crate) fn allocate_dictionary(m: &mut Machine, id: u64, regions: crate::heap_regions::Regions,
    allocations: &mut Vec<Allocation>) -> Result<Value, Failure>
{
    if !empty_collector(&m.state, id) || m.state.frozen.contains(&id) {
        return Err("dictionary needs a fresh empty Hash".into());
    }
    let (event, hash) = collection_slot(m, Types::HASH, regions.whole.values(Types::HASH));
    m.expressions.borrow_mut().set_heap_regions(&hash, regions);
    m.state.runtime_hashes.insert(id, hash.clone());
    allocations.push(Allocation::Hash { event, pairs: vec![], types: Types::HASH, frozen: false });
    Ok(hash)
}

pub(crate) fn mutable(m: &Machine, receiver: &Value) -> Result<(), Failure> {
    if matches!(receiver, Value::Local(id) if m.state.frozen.contains(id)) {
        return Err(Failure::Ruby(Value::error_with_message(
            "FrozenError", Value::text("can't modify frozen Hash"),
        )));
    }
    Ok(())
}

fn frozen(m: &Machine, storage: &Value) -> Value {
    let mut arena = m.expressions.borrow_mut();
    // Entry initialization freezes these headers before the first Ruby
    // activation. There is no writable arm, even inside a nested callback.
    if matches!(arena.ordered_result(storage), Some(Expr::SavedArray(id)) if arena.saved_array_seeds.get(id).is_some_and(expr::ArraySeed::frozen)) {
        return Value::Bool(true);
    }
    if !arena.shared_collection_freeze {
        return Value::Bool(false);
    }
    arena.intern(Expr::CollectionFrozen { value: storage.clone() }, Types::BOOL)
}

pub(crate) fn check_frozen(m: &Machine, storage: &Value, kind: &str) -> Result<(), Failure> {
    match m.resolve(&frozen(m, storage)) {
        Value::Bool(false) => Ok(()),
        Value::Bool(true) => Err(Failure::Ruby(Value::error_with_message(
            "FrozenError", Value::text(&format!("can't modify frozen {kind}")),
        ))),
        test => Err(Failure::Refine(test)),
    }
}

pub(crate) fn forget_frozen_checks(m: &mut Machine) {
    let arena = m.expressions.borrow();
    if !arena.shared_collection_freeze { return; }
    let frozen = |test: &Value| matches!(test, Value::Dynamic { id, .. }
        if matches!(arena.nodes[id.0 as usize], Expr::CollectionFrozen { .. }));
    m.state.assumptions.retain(|test, _| !frozen(test));
    m.state.aliases.retain(|test, _| !frozen(test));
}

fn freeze_send(
    m: &mut Machine, receiver: &Value, storage: &Value, name: &str, destination: usize,
) -> Result<Option<Step>, Failure> {
    if name == "frozen?" {
        let value = m.resolve(&frozen(m, storage));
        if matches!(value, Value::Bool(_)) {
            return returning(m, value, destination);
        }
        let (value, action) = crate::predicate_values::snapshot(m, value)?;
        returning(m, value, destination)?;
        return Ok(Some(Step::IteratorHash(action)));
    }
    if !m.expressions.borrow().shared_collection_freeze {
        return Err(Failure::NeedSharedCollectionFreeze);
    }
    native_write_target(m, storage)?;
    forget_frozen_checks(m);
    m.state.assume(frozen(m, storage), true);
    returning(m, receiver.clone(), destination)?;
    Ok(Some(Step::IteratorHash(Action::FreezeCollection { value: storage.clone() })))
}

/// Collection-receiver specializations may mutate their receiver or allocations
/// made in this activation. No argument-owned storage is written through them.
pub(crate) fn native_write_target(m: &Machine, value: &Value) -> Result<(), Failure> {
    let Some(receiver) = m.native_frame.as_ref().and_then(|frame| frame.receiver.as_ref()) else {
        return Ok(());
    };
    // A typed view of an older header is not a new allocation in
    // this activation. Check the physical origin against the parameter.
    let physical = if let Value::Dynamic { id, types: Types::ARRAY } = value {
        let arena = m.expressions.borrow();
        match arena.nodes[id.0 as usize] {
            Expr::CollectionSlot { event, .. } if event != id.0 =>
                Some(crate::array_contents::pointer(crate::ids::ExprId(event))),
            _ => None,
        }
    } else { None };
    let value = physical.as_ref().unwrap_or(value);
    if receiver == value {
        return Ok(());
    }
    let Value::Dynamic { id, .. } = value else {
        return Err("native collection write lacks a represented receiver".into());
    };
    let fresh = match m.expressions.borrow().nodes[id.0 as usize] {
        Expr::CollectionSlot { .. } | Expr::EachArray { shared: true, .. } | Expr::EachHash { fresh: true, .. } => {
            let Value::Dynamic { id: parameter, .. } = receiver else { return Err("native receiver parameter missing".into()); };
            *id > *parameter
        }
        _ => false,
    };
    if fresh { return Ok(()); }
    let arena = m.expressions.borrow();
    let origin = &arena.nodes[id.0 as usize];
    Err(format!("native collection write may modify an argument (receiver {receiver:?}, target {value:?} from {origin:?})").into())
}

fn scalar(value: &Value) -> bool {
    expr::types(value).is_some_and(|types| types.subset(Types::OPTIONAL_BYTES))
}

pub(crate) fn type_with_symbol(value: &Value) -> Option<Types> {
    if matches!(value, Value::Symbol(_)) { Some(Types::SYMBOL) } else { expr::types(value) }
}

pub(crate) fn key_domain(arena: &Expressions, hash: &Value) -> Types {
    let keys = arena.heap_regions(hash).map_or(Types(0), |regions| regions.whole.levels[0].hash_key_types());
    if keys == Types(0) { Types::OPTIONAL_BYTES } else { keys }
}

fn verify_key(m: &mut Machine, key: &Value) -> Result<(), Failure> {
    let types = type_with_symbol(key).filter(|types| types.subset(Types::OPTIONAL_BYTES.union(Types::SYMBOL)))
        .ok_or("runtime Hash key needs a String, Symbol or nil")?;
    verify_key_domain(m, types)
}

fn verify_key_domain(m: &mut Machine, types: Types) -> Result<(), Failure> {
    for (kind, class) in [(Types::BYTES, "String"), (Types::NIL, "NilClass"), (Types::SYMBOL, "Symbol")] {
        if types.contains(kind) {
            verify(m, class, "hash", false)?;
            verify(m, class, "eql?", false)?;
        }
    }
    Ok(())
}

fn read_type(
    m: &mut Machine,
    class: &str,
    hash: &Value,
    name: &str,
    key: &Value,
) -> Result<Types, Failure> {
    verify_key(m, key)?;
    Ok(if name == "[]" {
        verify(m, class, "default", false)?;
        let arena = m.expressions.borrow();
        arena.heap_regions(hash).and_then(|r| r.keyed_domain(type_with_symbol(key)?))
            .or_else(|| arena.row_column(hash, key).map(|c| c.0))
            .unwrap_or_else(|| value_domain(&arena, hash))
    } else {
        Types::BOOL
    })
}

// $to_s returns an immutable singleton for nil and both Boolean
// values. They have no mutable caller state to carry across an iterator.
pub(crate) fn singleton_text(node: &Expr) -> bool {
    matches!(node, Expr::Apply { op: PureOp::ToString, args }
        if matches!(args.as_slice(), [arg] if expr::types(arg)
            .is_some_and(|types| types.subset(Types::NIL.union(Types::BOOL)))))
}

pub(crate) fn mark_escape(m: &mut Machine, value: &Value) {
    if let Value::Dynamic { id, types } = value {
        if !types.contains(Types::BYTES) {
            return;
        }
        m.expressions.borrow_mut().note_string_escape(value);
        // These headers are already reachable and cannot acquire a new
        // mutable version. Preserve the arena escape fact for aliases.
        let arena = m.expressions.borrow();
        if singleton_text(&arena.nodes[id.0 as usize]) || arena.saved_strings.contains(id)
            && crate::string_mutability::definitely_frozen(&arena, value, &m.state, 64)
        {
            return;
        }
        m.state.escaped_bytes.insert(value.clone());
        m.state.escaped_bytes.insert(Value::Dynamic {
            id: *id,
            types: Types::BYTES,
        });
    }
}

fn write(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
    destination: usize,
) -> Result<Step, Failure> {
    let (class, hash) = identity(m, receiver).ok_or("iterator Hash accumulator missing")?;
    write_to(m, receiver, &class, hash, name, args, implicit, destination)
}

fn write_to(
    m: &mut Machine,
    receiver: &Value,
    class: &str,
    hash: Value,
    name: &str,
    args: &[Value],
    implicit: bool,
    destination: usize,
) -> Result<Step, Failure> {
    if let ("size" | "length" | "empty?" | "any?", []) = (name, args) {
        verify(m, &class, name, implicit)?;
        return count(m, hash, name, destination);
    }
    if let ("[]" | "key?" | "has_key?" | "include?" | "member?", [key]) = (name, args) {
        verify(m, &class, name, implicit)?;
        let actual_class = m.world.owner(receiver, &m.state)?;
        let cache_key = Key::new(&m.expressions.borrow(), key);
        let contains = name != "[]";
        let custom_default = !contains && (local_default(m, receiver).is_some()
            || m.world.lookup(&actual_class, "default", false, true, false, None)?
                .is_some_and(|(rid, _, entry)| m.world.snapshot["core_methods"][entry].as_u64() != Some(rid)));
        let types = if custom_default {
            verify_key(m, key)?;
            let Some(present) = m.iterator_hash_reads.get(&hash, &cache_key, true).cloned() else {
                let mut arena = m.expressions.borrow_mut();
                let event = arena.nodes.len() as u32;
                let present = arena.fresh(Expr::HashReadSlot { event, types: Types::BOOL, encoding: None, environment_string: false, owned_string: false }, Types::BOOL);
                m.iterator_hash_reads.observe(hash.clone(), cache_key, true, present);
                return Ok(Step::IteratorHash(Action::Read {
                    event, hash, key: key.clone(), contains: true,
                }));
            };
            match crate::branch_facts::known(m, &present) {
                Some(true) => value_domain(&m.expressions.borrow(), &hash),
                Some(false) => {
                    if let Some(default) = local_default(m, receiver) {
                        verify(m, &actual_class, "default", false)?;
                        return crate::hash_defaults::return_default(m, receiver, args, default, destination)?
                            .ok_or("missing Hash default continuation".into());
                    }
                    return m.call(receiver.clone(), "default", vec![key.clone()], Value::Nil, false, vec![], destination);
                }
                None => return Ok(Step::Refine { value: present, nil_test: false }),
            }
        } else {
            read_type(m, &actual_class, &hash, name, key)?
        };
        if let Some(value) = m.iterator_hash_reads.get(&hash, &cache_key, contains) {
            let value = m.resolve(value);
            return returning(m, value, destination)?
                .ok_or("iterator Hash continuation".into());
        }
        return finish_read(m, hash, key, cache_key, types, contains, destination);
    }
    if let ("delete" | "__delete", [key]) = (name, args) {
        verify(m, &class, name, implicit)?;
        if name == "delete" {
            verify(m, &class, "__delete", true)?;
        }
        mutable(m, receiver)?;
        check_frozen(m, &hash, "Hash")?;
        native_write_target(m, &hash)?;
        verify_key(m, key)?;
        let mut arena = m.expressions.borrow_mut();
        let event = arena.nodes.len() as u32;
        let types = value_domain(&arena, &hash);
        let result = arena.fresh(Expr::HashReadSlot { event, types, encoding: None, environment_string: false, owned_string: false }, types);
        let slot = heap_strings::hash_slot(&arena, &hash);
        heap_strings::annotate(&mut arena, &result, slot);
        arena.inherit_heap_regions(&hash, &result);
        drop(arena);
        let cache_key = Key::new(&m.expressions.borrow(), key);
        m.iterator_hash_reads.delete(hash.clone(), cache_key, &result);
        mark_escape(m, &result);
        returning(m, result, destination)?;
        return Ok(Step::IteratorHash(Action::Delete { event, hash, key: key.clone() }));
    }
    if let ("clear", []) = (name, args) {
        verify(m, &class, name, implicit)?;
        mutable(m, receiver)?;
        check_frozen(m, &hash, "Hash")?;
        native_write_target(m, &hash)?;
        m.iterator_hash_reads.clear();
        returning(m, receiver.clone(), destination)?;
        return Ok(Step::IteratorHash(Action::Clear { hash }));
    }
    let ("[]=" | "store", [key, value]) = (name, args) else {
        return Err("iterator Hash access needs an ordered runtime continuation".into());
    };
    verify(m, &class, name, implicit)?;
    let action = store_entry(m, receiver, hash, key, value)?;
    returning(m, value.clone(), destination)?;
    Ok(Step::IteratorHash(action))
}

// The operation and its heap facts are independent of where the caller
// puts the result. In particular an intermediate read is never truth-only.
// Predict the storage required at this store without actually allocating
// it. The scheduler can then combine siblings before replaying the owner.
pub(crate) fn collector_contract(m: &Machine, keys: Types, values: Types, item: &Value) -> Option<crate::heap_regions::Regions> {
    use crate::heap_regions::Regions;
    let mapped = crate::structured_lower::mapped_items(m, item)
        .or_else(|| crate::structured_lower::storable_split(m, item).then_some(Types::OPTIONAL_BYTES))
        .map(Regions::writable_array);
    let arena = m.expressions.borrow();
    Regions::collector(keys, values, mapped.as_ref().or_else(|| arena.heap_regions(item)))
}

// Filtering a Hash can forward both fields of one yielded pair. Its
// key/value correlation and the element permissions of nested Arrays
// survive a shallow copy. Independent fields with the same possible
// tags do not have that guarantee.
fn forwarded_partition(m: &Machine, key: &Value, value: &Value) -> Option<crate::heap_regions::Regions> {
    let (source, parameter) = m.iterator_hash_source.as_ref()?;
    let arena = m.expressions.borrow();
    let region = arena.heap_regions(source)?;
    if region.keyed_domain(Types::SYMBOL).is_none()
        || *region != crate::heap_regions::Regions::partitioned_collector() { return None; }
    let field = |value: &Value, index| {
        arena.hash_pair_origin(value, index) == Some(*parameter)
            || m.state.aliases.keys().any(|original|
                arena.hash_pair_origin(original, index) == Some(*parameter) && m.resolve(original) == *value)
    };
    (field(key, 0) && field(value, 1)).then(|| region.clone())
}

fn store_entry(m: &mut Machine, receiver: &Value, hash: Value, key: &Value, value: &Value)
    -> Result<Action, Failure>
{
    mutable(m, receiver)?;
    check_frozen(m, &hash, "Hash")?;
    native_write_target(m, &hash)?;
    verify_key(m, key)?;
    let keys = type_with_symbol(key).unwrap();
    check_key_store(m, &hash, keys)?;
    let owner = receiver.local().ok().or(m.iterator_append_target);
    let local = owner.filter(|id| m.state.runtime_hashes.get(id) == Some(&hash));
    // A recursive read may have forced the caller to pass an empty
    // table before seeing its first write. Forward the row producer
    // through the same projection as other collector demands.
    if let Some(id) = local {
        let arena = m.expressions.borrow();
        if !value_domain(&arena, &hash).contains(Types::INSTANCE) {
            if let Some(shape) = crate::arrays::objects::live::shape(&arena, value).filter(|s| s.member == 0) {
                if let Some(demand) = crate::projection_reads::collectors::object_index(m, receiver, shape.rows) {
                    return Err(demand);
                }
                if m.source_loop.as_ref().is_some_and(|stop| id < stop.first_local)
                    && m.state.heap.get(&id).is_some_and(|o| crate::hash_defaults::callback(&o.default).is_some())
                {
                    return Err(Failure::NeedLoopInputs(vec![crate::source_while::Input::ObjectIndex { id, rows: shape.rows }]));
                }
            }
        }
    }
    let widening = |m: &Machine, next: crate::heap_regions::Regions| {
        if let Some(id) = local {
            Some(Failure::NeedHashPromotion(id, Some(Box::new(next))))
        } else {
            crate::projection_reads::collectors::request(m, &hash, &next)
        }
    };
    // A represented value can suspend the arm immediately. A virtual
    // child acquires its first element and write bounds during promotion.
    // Both use the same owner and the same monotone widening rule.
    let grow = |m: &Machine, incoming: &Value, types: Types| -> Option<Failure> {
        if keys != Types::SYMBOL { return None; }
        let arena = m.expressions.borrow();
        let prior = arena.heap_regions(&hash)?;
        if prior.whole.levels[0].hash_key_types() != Types::SYMBOL { return None; }
        let observed = collector_contract(m, keys, types, incoming)?;
        let next = prior.combine_collectors(&observed)?;
        if &next == prior { return None; }
        widening(m, next)
    };
    if local.is_some() || m.native_frame.as_ref().is_some_and(|frame| frame.projection.is_some()) {
        let incoming = m.resolve(value);
        if let Some(extra) = type_with_symbol(&incoming) {
            if !extra.subset(value_domain(&m.expressions.borrow(), &hash)) {
                if let Some(request) = grow(m, &incoming, extra) { return Err(request); }
            }
        }
    }
    let current_key = if let Some((source, parameter)) = &m.iterator_hash_source {
        let arena = m.expressions.borrow();
        let is_current = |value: &Value| arena.hash_pair_origin(value, 0) == Some(*parameter);
        let same_key = is_current(key)
            || (key == &Value::Nil && m.state.aliases.iter().any(|(original, value)|
                value == &Value::Nil && is_current(original)));
        if source == &hash && !same_key {
            return Err("runtime Hash iteration may modify its source with a different key".into());
        }
        // Separate reads can name the same Hash. Replacing the current
        // entry is valid for both aliased and disjoint targets.
        same_key.then_some(*parameter)
    } else { None };
    let root = m.iterator_append_target
        .and_then(|id| m.state.runtime_hashes.get(&id))
        .cloned()
        .unwrap_or_else(|| hash.clone());
    let mut promotion = Promotion::new(&root);
    let store_error = |m: &Machine, value: &Value, reason: &str| {
        match expr::types(value) {
            Some(types) => copy_domain_failure(m, &hash, types, reason),
            None => Failure::from(reason),
        }
    };
    // A closed record may declare a dictionary at a specific key. A
    // later store of a fresh dictionary must use the same representation
    // as a constructor, including its key and child write contracts.
    let mut child = if let (Value::Local(id), Some(end)) = (value, m.source_loop.as_ref()) {
        hash_indexed(m, &hash, key).filter(|(types, _)| types.contains(Types::HASH)
            && *id >= end.first_local && !m.state.runtime_hashes.contains_key(id)
            && m.state.heap.get(id).is_some_and(|o| o.class == "Hash" && o.kind == "Hash"))
            .map(|(_, regions)| (*id, end.first_local, regions))
    } else { None };
    let mut provisional = false;
    if child.is_none() {
        if let (Value::Local(id), Some(end)) = (value, m.source_loop.as_ref()) {
            if *id >= end.first_local && empty_collector(&m.state, *id) {
                if let Some(regions) = crate::arrays::objects::tree::Schema::discover_dictionary(m, &hash, key)? {
                    child = Some((*id, end.first_local, regions));
                    provisional = true;
                }
            }
        }
    }
    let fresh = match (value, m.source_loop.as_ref()) {
        (Value::Local(id), Some(end)) if *id >= end.first_local && empty_collector(&m.state, *id) =>
            m.expressions.borrow().heap_regions(&hash)
                .filter(|r| r.is_dictionary()).map(|r| (*id, r.tail())),
        _ => None,
    };
    // An existing row carries its own layout even in a projected
    // callee with no active source loop. Only packing a fresh object
    // needs the loop's allocation boundary. Both cases check the
    // source and destination layout in tree::pack.
    let row = if let Value::Dynamic { id, .. } = &hash {
        let arena = m.expressions.borrow();
        let existing = crate::arrays::objects::live::shape(&arena, value).is_some();
        arena.instance_refs.get(id).copied().filter(|reference| {
            arena.heap_regions(&hash).is_some_and(|r| !r.is_dictionary())
                && (existing && arena.object_rows.contains_key(&reference.rows)
                    || m.source_loop.is_some() && (expr::types(value).is_some_and(|t| t.contains(Types::INSTANCE))
                        || m.state.object(value).is_ok_and(|o| o.kind == "Instance")))
        }).map(|reference| (reference, m.source_loop.as_ref().map_or(m.state.next_id, |stop| stop.first_local)))
    } else { None };
    // A decoder owns an acyclic tree. Moving an existing child under
    // another key of the same root preserves that property. A matching
    // type alone cannot rule out attaching the root to itself.
    let rekey = if let Value::Dynamic { id, .. } = &hash {
        let arena = m.expressions.borrow();
        arena.hash_copy_sites.get(id).is_some_and(|s| s.kind == CopyDomain::DecodedKeys)
            && m.iterator_hash_reads.removed_from(&hash, value)
            && arena.heap_regions(&hash).is_some_and(|r| arena.heap_regions(value) == Some(&r.tail()))
    } else { false };
    let forwarded = forwarded_partition(m, key, value).is_some_and(|source|
        m.expressions.borrow().heap_regions(&hash) == Some(&source));
    let stored = if let Some(row) = row_table::publish(m, &hash, value, &mut promotion.allocations)? {
        row
    } else if let Some((id, regions)) = fresh {
        let child = allocate_dictionary(m, id, regions, &mut promotion.allocations)?;
        crate::arrays::objects::live::root(m, &hash, &child);
        child
    } else if let Some((reference, first)) = row {
        use crate::arrays::objects::tree;
        if !m.expressions.borrow().object_rows.contains_key(&reference.rows) {
            let schema = tree::Schema::for_store(m, value, first)?;
            let owner = Value::Dynamic { id: reference.rows, types: Types::HASH };
            return Err(Failure::NeedTreePromotion(owner, Box::new(schema)));
        }
        tree::pack(m, &hash, value, &mut promotion.allocations, first)?
    } else if let Some((id, first, regions)) = child {
        let child = crate::arrays::objects::tree::pack_dictionary(m, id, first, regions, &mut promotion.allocations)?;
        crate::arrays::objects::tree::Schema::remember_child(&mut m.expressions.borrow_mut(), &hash, key, &child);
        child
    } else if scalar(value) {
        promotion.scalar(m, value)?
    } else if type_with_symbol(value).is_some_and(|types| types.subset(Types::INT.union(Types::BOOL).union(Types::SYMBOL))) {
        value.clone()
    } else if let Some((shared, allocation)) = crate::structured_lower::stored_split(m, value) {
        // Publish a single header and bind subsequent uses of the split
        // to it, including when a second table receives the same value.
        promotion.allocations.push(allocation);
        shared
    } else if let Some(items) = crate::structured_lower::mapped_items(m, value) {
        let (shared, allocation) = crate::structured_lower::share_map(m, value.clone(), items);
        promotion.allocations.push(allocation);
        shared
    } else if rekey || forwarded {
        value.clone()
    } else if let Some(shared) = shared_array(m, value) {
        if !m.state.array_contents.is_empty() {
            crate::array_contents::check_access(m, &shared)?;
        }
        shared
    } else if expr::types(value).is_none_or(|types| types.subset(value_domain(&m.expressions.borrow(), &hash))) {
        promotion.value(m, value)?
    } else {
        let reason = match m.expressions.borrow().ordered_result(value) {
            Some(Expr::Iterate { .. }) => "Hash store requires a shared iterator output",
            Some(Expr::ArrayEdit { .. }) => "Hash store requires a shared edited Array",
            Some(Expr::Split { .. } | Expr::SplitFields { .. }) => "Hash store cannot republish a borrowed split",
            Some(Expr::Select { .. }) => "Hash store requires a shared result on every incoming path",
            Some(Expr::ArrayLiteral { .. }) => "Hash store requires a header for a literal Array",
            Some(Expr::NativeValue { dense_array: true, .. }) => "Hash store requires a shared header for a dense return value",
            Some(Expr::NativeValue { .. }) => "Hash store requires a represented native collection result",
            Some(Expr::EachArray { .. }) => "Hash store requires a shared collector result",
            Some(Expr::ArrayCopy { .. }) => "Hash store requires a shared header for a copied Array",
            Some(Expr::RegionValue { .. }) => "Hash store requires compatible region bounds",
            Some(Expr::HashReadSlot { .. }) => "Hash store requires a represented collection read",
            _ => "Hash store requires a represented collection header",
        };
        return Err(store_error(m, value, reason));
    };
    let types = type_with_symbol(&stored).ok_or("shared Hash write needs a represented value")?;
    // Give a fresh literal its element contract before requesting a replay.
    // An existing header must retain the bounds of its original producer.
    use crate::heap_regions::{Partition, Regions};
    let array_child = if types == Types::ARRAY && type_with_symbol(key) == Some(Types::SYMBOL) {
        if let [Allocation::Array { event, items, frozen: false }] = promotion.allocations.as_slice() {
            if items.iter().all(scalar) && matches!(&stored, Value::Dynamic { id, .. } if id.0 == *event) {
                m.expressions.borrow_mut().set_heap_regions(&stored, Regions::writable_array(Types::OPTIONAL_BYTES));
            }
        }
        m.expressions.borrow().heap_regions(&stored).and_then(Partition::array)
    } else { None };
    let partition = m.expressions.borrow().heap_regions(&hash).and_then(Regions::partition);
    if !provisional && !forwarded && type_with_symbol(key) == Some(Types::SYMBOL) {
        if let Some(child) = array_child {
            crate::arrays::objects::tree::Schema::request_record_array(m, &hash, key, child)?;
        }
        if let Some(observed) = array_child.or_else(|| partition?.include_value(types)) {
            crate::arrays::objects::tree::Schema::request_partition(m, &hash, observed)?;
        }
    }
    // A pending discovery invalidates the whole native body. Its replay
    // must check both the parent store and every write through the child.
    if !provisional && !types.subset(value_domain(&m.expressions.borrow(), &hash)) {
        if let Some(request) = grow(m, &stored, types) { return Err(request); }
        // A Symbol entry can collect Strings while dynamic String keys
        // store text. Replay from the owner so preceding reads see that
        // distinction too, even when this store is inside an iterator.
        if types == Types::ARRAY && type_with_symbol(key) == Some(Types::SYMBOL) {
            if let Value::Dynamic { id, .. } = &hash {
                let arena = m.expressions.borrow();
                if let Some(shape) = arena.instance_refs.get(id) {
                    if let Some(root) = shape.collector(&arena) {
                        if arena.heap_regions(&root) == Some(&crate::heap_regions::Regions::dictionary()) {
                            return Err(Failure::NeedLoopInputs(vec![
                                crate::source_while::Input::PartitionedDictionary(shape.rows)
                            ]));
                        }
                    }
                }
            }
        }
        return Err(store_error(m, &stored, "runtime Hash store exceeds its value domain"));
    }
    let keyed = m.expressions.borrow().heap_regions(&hash)
        .and_then(|r| r.keyed_domain(type_with_symbol(key)?));
    if let Some(expected) = keyed.filter(|_| !forwarded) {
        if !types.subset(expected) || type_with_symbol(key).is_none_or(|k| k.contains(Types::SYMBOL) && k != Types::SYMBOL) {
            return Err("Hash collector write crosses the inferred key domains".into());
        }
        if types.contains(Types::ARRAY) && !partition.zip(array_child).is_some_and(|(p, c)| p.admits(c)) {
            return Err("Hash collector needs compatible Array element and write domains".into());
        }
    }
    let invalid_region = !provisional && !rekey && keyed.is_none() && {
        let arena = m.expressions.borrow();
        arena.heap_regions(&hash).is_some_and(|regions| {
            let literal = indexed_key(&arena, key);
            !regions.accepts_hash_store(literal.as_deref(), types, arena.heap_regions(&stored))
        })
    };
    if invalid_region && !crate::arrays::objects::tree::Schema::include_record_store(m, &hash, key, types)? {
        // Two values can both be Arrays and still need distinct element
        // permissions. Ask the allocation owner to replay with the common
        // contract after the concrete child has been materialized.
        if let Some(request) = grow(m, &stored, types) { return Err(request); }
        return Err(store_error(m, &stored, "fresh Hash write exceeds its allocation bounds"));
    }
    let slot = heap_strings::hash_class(&m.world, &m.world.owner(receiver, &m.state)?);
    heap_strings::store(m, slot, &stored);
    if types == Types::ARRAY {
        crate::array_contents::publish(&mut m.expressions.borrow_mut(), &stored);
    }
    let pair = pair(m, key.clone(), stored);
    let cache_key = Key::new(&m.expressions.borrow(), key);
    m.iterator_hash_reads.edit(hash.clone(), cache_key, value.clone(), true);
    Ok(Action::Write { hash, pair, current_key, allocations: promotion.allocations })
}

pub(crate) fn initializer(m: &mut Machine, id: u64) -> Result<HashInitializer, Failure> {
    if let Some(hash) = m.state.runtime_hashes.get(&id) {
        return Ok(HashInitializer::Existing(hash.clone()));
    }
    let object = m.state.object(&Value::Local(id))?;
    if object.site.contains_key(crate::class_objects::SINGLETON_SLOT) {
        return Err("Hash promotion needs plain method dispatch".into());
    }
    let slot = heap_strings::hash_class(&m.world, &object.class);
    let initial = object.pairs.clone();
    let mut pairs = Vec::with_capacity(initial.len());
    for (key, value) in initial {
        let key = m.materialize(&key)?;
        let value = m.materialize(&value)?;
        if !scalar(&key) { return Err("runtime Hash promotion needs String or nil keys".into()); }
        verify_key(m, &key)?;
        if !scalar(&value) {
            return Err("runtime Hash promotion needs String or nil values".into());
        }
        mark_escape(m, &value);
        heap_strings::store(m, slot, &value);
        pairs.push(pair(m, key, value));
    }
    Ok(match m.state.heap[&id].class.as_str() {
        class if m.world.runtime_classes.is_nested(class) => HashInitializer::NewParams(pairs),
        class if m.world.runtime_classes.is_subclass(class) => HashInitializer::NewIndifferent(pairs),
        _ => HashInitializer::New(pairs),
    })
}

pub(crate) fn pair(m: &mut Machine, key: Value, value: Value) -> Value {
    m.expressions.borrow_mut().fresh(
        Expr::ArrayLiteral {
            items: vec![key, value],
        },
        Types::ARRAY,
    )
}

fn iterator_root(m: &Machine) -> Result<Value, Failure> {
    m.iterator_append_target
        .and_then(|id| m.state.runtime_hashes.get(&id))
        .cloned()
        .ok_or("iterator Hash accumulator missing".into())
}

pub(crate) fn native_receiver(m: &Machine, receiver: &Value) -> Option<(Types, bool)> {
    if let Value::Local(id) = receiver {
        let object = m.state.heap.get(id)?;
        if object.kind != "Hash" || !object.ivars.is_empty()
            || object.default != Value::Nil || m.state.frozen.contains(id)
        {
            return None;
        }
        let represented = m.state.runtime_hashes.contains_key(id);
        let types = match object.class.as_str() {
            class if m.world.runtime_classes.is_nested(class) => Types::QUERY_PARAMS,
            class if m.world.runtime_classes.is_subclass(class) => Types::INDIFFERENT_HASH,
            "Hash" if represented => Types::HASH,
            _ => return None,
        };
        return Some((types, represented));
    }
    let types = expr::types(receiver)?;
    matches!(types, Types::HASH | Types::QUERY_PARAMS | Types::INDIFFERENT_HASH)
        .then_some((types, true))
}

pub(crate) fn identity(m: &Machine, receiver: &Value) -> Option<(String, Value)> {
    if let Value::Local(id) = receiver {
        let hash = m.state.runtime_hashes.get(id)?;
        return Some((m.state.heap.get(id)?.class.clone(), hash.clone()));
    }
    let class = match expr::types(receiver)? {
        Types::QUERY_PARAMS => m.world.runtime_classes.nested_hash()?,
        Types::INDIFFERENT_HASH => m.world.runtime_classes.hash_subclass()?,
        Types::HASH if collection_origin(m, receiver) => "Hash",
        _ => return None,
    };
    Some((class.into(), receiver.clone()))
}

pub(crate) fn merge_body(
    m: &mut Machine,
    receiver: &Value,
    class: &str,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Step, Failure> {
    verify(m, class, name, implicit)?;
    if *block == Value::Nil && name == "merge" && class == "Hash" && !args.is_empty() && !m.pure_array_callback
        && m.native_frame.as_ref().is_none_or(|frame| frame.receiver.is_none())
    {
        if let Some(step) = merge_shared_copy(m, receiver, args, destination)? {
            return Ok(step);
        }
    }
    let entry = format!("Hash#{name}");
    let rid = m.world.snapshot["core_methods"][&entry]
        .as_u64()
        .ok_or("missing canonical Hash merge body")?;
    let rid = if name == "merge" && *block == Value::Nil { rid } else {
        crate::iteration::selected_body(m, class, &entry, rid)?
    };
    Ok(Step::Call(Call {
        rid,
        receiver: receiver.clone(),
        args: args.to_vec(),
        closure: Value::Nil,
        block: block.clone(),
        entry: Some(entry),
        keywords: vec![],
        destination,
    }))
}

// Hash#merge without a block creates a private shallow copy, then calls
// __merge. Give the new allocation the union of its inputs' value domains
// before it can escape. Use the same copy operation as Hash#dup so original
// keys and child references retain their identities.
fn merge_shared_copy(
    m: &mut Machine, receiver: &Value, args: &[Value], destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some((_, source)) = identity(m, receiver) else { return Ok(None) };
    let Some(inputs) = args.iter().map(|value| identity(m, value).map(|(_, hash)| hash))
        .collect::<Option<Vec<_>>>() else { return Ok(None) };
    for (selector, implicit) in [("dup", false), ("initialize_dup", true),
        ("initialize_copy", true), ("__merge", false)] {
        verify(m, "Hash", selector, implicit)?;
    }
    let all = std::iter::once(&source).chain(&inputs);
    let (keys, missing_region) = {
        let arena = m.expressions.borrow();
        all.clone().fold((Types(0), false), |(keys, missing), hash| {
            (keys.union(key_domain(&arena, hash)), missing || arena.heap_regions(hash).is_none())
        })
    };
    if keys.contains(Types::SYMBOL) && missing_region {
        return Err("Hash merge needs key types for all shared inputs".into());
    }
    verify_key_domain(m, keys)?;

    let mut values = Types::NIL;
    let mut regions = m.expressions.borrow().heap_regions(&source).cloned();
    for hash in std::iter::once(&source).chain(&inputs) {
        let arena = m.expressions.borrow();
        values = values.union(value_domain(&arena, hash));
        regions = regions.zip(arena.heap_regions(hash)).map(|(old, incoming)| old.join(incoming));
        let slot = heap_strings::hash_slot(&arena, hash);
        drop(arena);
        heap_strings::flow(m, slot, Slot::Hash);
    }
    let (event, hash) = collection_slot(m, Types::HASH, Some(values));
    if let Some(regions) = regions {
        m.expressions.borrow_mut().set_heap_regions(&hash, regions);
    }
    let ivars = m.state.object(receiver).map(|object| object.ivars.clone()).unwrap_or_default();
    let (copy, state) = m.state.allocate("Hash", "Hash", ivars, vec![]);
    m.state = state;
    m.state.runtime_hashes.insert(copy.local()?, hash.clone());
    returning(m, copy, destination)?;
    Ok(Some(Step::IteratorHash(Action::Merge {
        replace: false,
        hash,
        inputs: inputs.into_iter().map(MergeInput::Hash).collect(),
        allocations: vec![Allocation::HashCopy { event, source }],
    })))
}

pub(crate) fn invalid_merge_source(class: &str) -> Value {
    Value::error_with_message(
        "TypeError",
        Value::text(&format!("no implicit conversion of {class} into Hash")),
    )
}

// Keep the receiver's allocation and aliases. A new runtime representation
// uses the union of the input schemas. Existing tables keep their schema,
// which may also be used by other references or analyzed callbacks.
pub(crate) fn merge(
    m: &mut Machine,
    receiver: &Value,
    args: &[Value],
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if m.native_frame.as_ref().is_some_and(|frame| frame.receiver.is_some()) {
        return Err("native Hash merge intrinsic needs an argument mutation contract".into());
    }
    let target = identity(m, receiver);
    if target.is_none()
        && !args.iter().any(|arg| {
            identity(m, arg).is_some()
                || expr::types(arg).is_some_and(|types| types.contains(Types::QUERY_PARAMS))
        })
    {
        return budgeted_local_merge(m, receiver, args, destination);
    }
    mutable(m, receiver)?;
    if let Some((_, hash)) = &target { check_frozen(m, hash, "Hash")?; }
    if m.pure_array_callback {
        return Err("Hash merge requires an ordered continuation".into());
    }

    enum Source {
        Hash(Value),
        Static(Vec<(Value, Value)>),
    }
    let mut sources = Vec::new();
    let mut error = None;
    for arg in args {
        let source = m.materialize(arg)?;
        if &source == receiver {
            continue;
        }
        if let Some((_, hash)) = identity(m, &source) {
            let keys = key_domain(&m.expressions.borrow(), &hash);
            let target_keys = target.as_ref().map_or(Types::OPTIONAL_BYTES, |(_, target)| {
                key_domain(&m.expressions.borrow(), target)
            });
            if !keys.subset(target_keys) {
                return Err("runtime Hash merge changes the key type domain".into());
            }
            verify_key_domain(m, keys)?;
            sources.push(Source::Hash(hash));
            continue;
        }
        if let Some(step) = class_refinement(m, &source) {
            return Ok(Some(step));
        }
        let class = m.world.owner(&source, &m.state)?;
        if !m
            .world
            .ancestors(&class)?
            .iter()
            .any(|owner| owner == "Hash")
        {
            error = Some(invalid_merge_source(&class));
            break;
        }
        let object = m.state.object(&source)?;
        if object.kind != "Hash" {
            return Err("Hash merge source needs a proved Hash representation".into());
        }
        let keys = target.as_ref().map_or(Types::OPTIONAL_BYTES, |(_, hash)| {
            key_domain(&m.expressions.borrow(), hash)
        });
        if object.pairs.iter().any(|(key, _)| !type_with_symbol(&m.resolve(key)).is_some_and(|kind| kind.subset(keys))) {
            return Err("runtime Hash merge changes the key type domain".into());
        }
        sources.push(Source::Static(object.pairs.clone()));
    }
    if sources.is_empty() {
        return match error {
            Some(error) => Err(Failure::Ruby(error)),
            None => returning(m, receiver.clone(), destination),
        };
    }

    let tracked_target = target.as_ref().and_then(|(_, hash)| {
        m.expressions.borrow().heap_regions(hash).cloned()
    });
    let compatible_merge = tracked_target.as_ref().is_some_and(|expected| {
        let arena = m.expressions.borrow();
        sources.iter().all(|source| matches!(source, Source::Hash(hash)
            if arena.heap_regions(hash).is_some_and(|source| expected.accepts_merge(source))))
    });
    let input_domain = sources
        .iter()
        .fold(Types::NIL, |domain, source| {
            let values = match source {
                Source::Hash(hash) => value_domain(&m.expressions.borrow(), hash),
                Source::Static(pairs)
                    if pairs.iter().any(|(_, value)| !scalar(&m.resolve(value))) =>
                {
                    PARAMS_VALUE
                }
                Source::Static(_) => Types::OPTIONAL_BYTES,
            };
            domain.union(values)
        });
    let (hash, initial) = if let Some((_, hash)) = target {
        if !input_domain.subset(value_domain(&m.expressions.borrow(), &hash)) {
            return Err(copy_domain_failure(
                m, &hash, input_domain, "Hash merge would widen an existing shared Hash value domain",
            ));
        }
        if !compatible_merge {
            if let Some(regions) = &tracked_target {
                if !regions.accepts_hash_store(None, input_domain, None) {
                    return Err(copy_domain_failure(
                        m, &hash, input_domain, "fresh Hash merge exceeds its allocation bounds",
                    ));
                }
            }
        }
        (hash, None)
    } else {
        let id = receiver.local()?;
        let object = m.state.object(receiver)?;
        if object.default != Value::Nil || object.site.contains_key(crate::class_objects::SINGLETON_SLOT)
            || m.iterator_local_start.is_some_and(|first| id < first)
            || m.state.aliases.values().any(|value| value == receiver)
        {
            return Err("Hash merge cannot promote this receiver to a shared Hash".into());
        }
        let values = if object
            .pairs
            .iter()
            .any(|(_, value)| !scalar(&m.resolve(value)))
        {
            input_domain.union(PARAMS_VALUE)
        } else {
            input_domain
        };
        let params = m.world.runtime_classes.is_nested(&object.class);
        let pairs = object.pairs.clone();
        let (event, hash) = collection_slot(
            m,
            if params {
                Types::QUERY_PARAMS
            } else {
                Types::HASH
            },
            Some(values),
        );
        (hash, Some((id, event, pairs, params)))
    };
    let slot = heap_strings::hash_class(&m.world, &m.world.owner(receiver, &m.state)?);
    let mut promotion = Promotion::new(&hash);
    let fresh = initial.is_some();
    if let Some((id, event, pairs, params)) = initial {
        let pairs = merge_pairs(m, &mut promotion, slot, pairs)?;
        promotion.allocations.push(Allocation::Hash {
            event,
            pairs,
            types: if params { Types::QUERY_PARAMS } else { Types::HASH },
            frozen: false,
        });
        m.state.runtime_hashes.insert(id, hash.clone());
    }
    let mut inputs = Vec::with_capacity(sources.len());
    for source in sources {
        inputs.push(match source {
            Source::Hash(source) => {
                let from = heap_strings::hash_slot(&m.expressions.borrow(), &source);
                heap_strings::flow(m, from, slot);
                MergeInput::Hash(source)
            }
            Source::Static(pairs) => MergeInput::Pairs(merge_pairs(m, &mut promotion, slot, pairs)?),
        });
    }
    if !fresh { m.iterator_hash_reads.clear(); }
    let allocations = promotion.allocations;
    let action = Action::Merge {
        replace: false,
        hash,
        inputs,
        allocations,
    };
    if let Some(error) = error {
        Ok(Some(Step::IteratorHashRaise(action, error)))
    } else {
        returning(m, receiver.clone(), destination)?;
        Ok(Some(Step::IteratorHash(action)))
    }
}

// Select the representation at loop entry. No Ruby code runs while checking
// eligibility, so a rejected candidate leaves the exact path untouched.
fn budgeted_local_merge(
    m: &mut Machine, receiver: &Value, args: &[Value], destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some((budget, counter)) = m.native_admission.borrow().hash_merge_budget.clone() else {
        return Ok(None);
    };
    if m.pure_array_callback || m.iterator_local_start.is_some() || m.native_frame.is_some() {
        return Ok(None);
    }
    let Ok(target) = m.state.object(receiver) else { return Ok(None) };
    if target.class != "Hash" || target.default != Value::Nil || !target.ivars.is_empty()
        || target.site.contains_key(crate::class_objects::SINGLETON_SLOT) {
        return Ok(None);
    }
    let mut length = target.pairs.len();
    let mut comparisons = 0usize;
    for source in args.iter().filter(|source| *source != receiver) {
        let Ok(object) = m.state.object(source) else { return Ok(None) };
        if object.kind != "Hash" || object.class != "Hash" { return Ok(None); }
        let n = object.pairs.len();
        // Each new entry can scan all older entries, including earlier inserts.
        comparisons = comparisons.saturating_add(n.saturating_mul(length))
            .saturating_add(n.saturating_mul(n.saturating_sub(1)) / 2);
        length = length.saturating_add(n);
    }
    if comparisons <= budget { return Ok(None); }
    let mut entries = Vec::new();
    for source in std::iter::once(receiver).chain(args.iter().filter(|source| *source != receiver)) {
        let object = m.state.object(source)?;
        let mut items = Vec::with_capacity(object.pairs.len() * 2);
        for (key, value) in &object.pairs {
            let key = m.resolve(key);
            let value = m.resolve(value);
            if !scalar(&key) || !scalar(&value) { return Ok(None); }
            items.extend([key, value]);
        }
        if !items.is_empty() { entries.push(items); }
    }
    mutable(m, receiver)?;
    counter.set(counter.get().saturating_add(1));
    verify_key_domain(m, Types::OPTIONAL_BYTES)?;
    let mut inputs = Vec::with_capacity(entries.len());
    for items in entries {
        for kv in items.chunks_exact(2) {
            // A stored String key is already frozen. Its bytes remain known to source aliases.
            mark_escape(m, &kv[1]);
            heap_strings::store(m, Slot::Hash, &kv[1]);
        }
        let array = m.expressions.borrow_mut().fresh(Expr::ArrayLiteral { items }, Types::ARRAY);
        inputs.push(MergeInput::StoredEntries(array));
    }
    let (event, hash) = collection_slot(m, Types::HASH, Some(Types::OPTIONAL_BYTES));
    m.state.runtime_hashes.insert(receiver.local()?, hash.clone());
    returning(m, receiver.clone(), destination)?;
    Ok(Some(Step::IteratorHash(Action::Merge {
        replace: false,
        hash, inputs,
        allocations: vec![Allocation::Hash { event, pairs: vec![], types: Types::HASH, frozen: false }],
    })))
}

fn merge_pairs(
    m: &mut Machine,
    promotion: &mut Promotion<'_>,
    slot: Slot,
    pairs: Vec<(Value, Value)>,
) -> Result<Vec<Value>, Failure> {
    pairs
        .into_iter()
        .map(|(key, value)| {
            let key = m.materialize(&key)?;
            let value = m.materialize(&value)?;
            verify_key(m, &key)?;
            // These values have already been stored by the source Hash.
            let value = if scalar(&value) {
                mark_escape(m, &value);
                value
            } else {
                promotion.value(m, &value)?
            };
            heap_strings::store(m, slot, &value);
            Ok(pair(m, key, value))
        })
        .collect()
}

pub(crate) fn typed_params(m: &Machine, receiver: &Value) -> Option<Value> {
    let (_, hash) = identity(m, receiver)?;
    (expr::types(&hash) == Some(Types::QUERY_PARAMS)).then_some(hash)
}

// Each newly represented child must be initialized before its reference is
// stored in a parent. State maps also keep later aliases on the same slot.
struct Promotion<'a> {
    root: &'a Value,
    active: Vec<u64>,
    allocations: Vec<Allocation>,
}

pub(crate) fn native_value(m: &mut Machine, value: &Value) -> Result<(Value, Vec<Allocation>), Failure> {
    if let (Some((types, true)), Some((_, Value::Dynamic { id, .. }))) =
        (native_receiver(m, value), identity(m, value))
    {
        return Ok((Value::Dynamic { id, types }, vec![]));
    }
    let root = m.native_frame.as_ref().and_then(|f| f.arguments.iter().find(|v| expr::types(v) == Some(Types::QUERY_PARAMS)))
        .cloned().or_else(|| m.state.runtime_hashes.values().next().cloned())
        .unwrap_or_else(|| m.expressions.borrow_mut().fresh(Expr::CollectionSlot { event: u32::MAX, values: None }, Types::QUERY_PARAMS));
    let mut promotion = Promotion::new(&root);
    let value = promotion.value(m, value)?;
    Ok((value, promotion.allocations))
}

pub(crate) fn native_trace(m: &mut Machine, value: &Value) -> Result<(Value, Vec<Allocation>), Failure> {
    if let Some(trace) = shared_array(m, value) {
        return Ok((trace, vec![]));
    }
    let id = value.local()?;
    let array = m.state.object(value)?;
    if array.class != "Array" || array.kind != "Array" || !array.ivars.is_empty()
        || m.state.frozen.contains(&id) || m.state.escaped_arrays.contains(&id)
    {
        return Err("native exception needs a represented backtrace Array".into());
    }
    let items: Vec<_> = array.data.iter().map(|item| m.resolve(item)).collect();
    if !items.iter().all(|item| expr::types(item) == Some(Types::BYTES)) {
        return Err("native exception needs a backtrace of Strings".into());
    }
    for item in &items {
        mark_escape(m, item);
        heap_strings::store(m, Slot::Array, item);
    }
    let (event, pointer) = collection_slot(m, Types::ARRAY, None);
    m.state.runtime_arrays.insert(id, pointer.clone());
    Ok((pointer, vec![Allocation::Array { event, items, frozen: false }]))
}

impl<'a> Promotion<'a> {
    fn new(root: &'a Value) -> Self {
        Self { root, active: Vec::new(), allocations: Vec::new() }
    }

    fn scalar(&self, m: &mut Machine, value: &Value) -> Result<Value, Failure> {
        check_string_value(m, self.root, value)?;
        mark_escape(m, value);
        Ok(value.clone())
    }

    fn item(&mut self, m: &mut Machine, value: &Value) -> Result<Value, Failure> {
        if (is_array(m, value)
            || matches!(value, Value::Dynamic { id, types }
                if types.contains(Types::ARRAY)
                    && matches!(m.expressions.borrow().nodes[id.0 as usize], Expr::NativeValue { field: 0, .. })))
            && !m.nested_array_domain() {
            if !crate::method_resume::continue_at_array_demand(m) {
                return Err(Failure::SharedArrayDomain);
            }
        }
        self.value(m, value)
    }

    fn value(&mut self, m: &mut Machine, value: &Value) -> Result<Value, Failure> {
        if scalar(value) {
            return self.scalar(m, value);
        }
        if collection_origin(m, value) && expr::types(value).is_some_and(|types| {
            types.subset(NATIVE_COLLECTION_VALUE)
                || types.subset(crate::heap_regions::COLLECTIONS.union(Types::NIL))
                    && m.expressions.borrow().heap_regions(value).is_some()
        }) {
            return Ok(value.clone());
        }
        if let Some(array) = shared_array(m, value) {
            return Ok(array);
        }
        if let Some((class, hash)) = identity(m, value) {
            if m.world.runtime_classes.represented_hash(&class) && &hash != self.root {
                return Ok(hash);
            }
            return Err("Hash promotion cannot publish the root or an unrepresented dictionary".into());
        }
        let Value::Local(id) = value else {
            if matches!(value, Value::Saved(_)) {
                return Err("Hash store needs a shared header for a saved collection".into());
            }
            let reason = match m.expressions.borrow().ordered_result(value) {
                Some(Expr::Iterate { .. }) => "Hash promotion cannot reuse this iterator output",
                Some(Expr::Split { .. } | Expr::SplitFields { .. }) => "Hash promotion cannot reuse this split",
                Some(Expr::ArrayEdit { .. }) => "Hash promotion cannot reuse this Array edit",
                Some(Expr::ArrayLiteral { .. }) => "Hash promotion cannot reuse this dense literal",
                Some(Expr::NativeValue { .. }) => "Hash promotion needs a shared native result",
                _ => "Hash promotion requires a local or shared collection",
            };
            return Err(format!("{reason} (value domain {:?})", type_with_symbol(value)).into());
        };
        crate::saved::require_shared_array(m, value)?;
        if self.active.contains(id) {
            return Err("cyclic local collection needs shared collection lowering".into());
        }
        if self.active.len() >= 64 {
            return Err("local collection promotion exceeds the nesting limit".into());
        }
        let object = m.state.object(value)?.clone();
        let frozen = m.state.frozen.contains(id);
        if !object.ivars.is_empty() || object.site.contains_key(crate::class_objects::SINGLETON_SLOT)
            || m.source_loop.as_ref().map(|stop| stop.first_local).or(m.iterator_local_start)
                .is_none_or(|first| *id < first)
                && !(m.world.runtime_classes.represented_hash(&object.class) && object.pairs.is_empty())
        {
            return Err(format!("Hash store cannot allocate another header for {} {}", if frozen { "frozen" } else { "an outer" }, object.class).into());
        }
        if frozen && !m.expressions.borrow().shared_collection_freeze {
            return Err(Failure::NeedSharedCollectionFreeze);
        }

        self.active.push(*id);
        let slot = match (object.kind.as_str(), object.class.as_str()) {
            ("Array", "Array") if !m.state.escaped_arrays.contains(id) => {
                let mut items = Vec::with_capacity(object.data.len());
                let mut domain = Types(0);
                let immediate = Types::NIL.union(Types::INT).union(Types::BOOL).union(Types::SYMBOL);
                for item in &object.data {
                    let item = m.materialize(item)?;
                    let item = if type_with_symbol(&item).is_some_and(|t| t.subset(immediate)) {
                        item
                    } else { self.item(m, &item)? };
                    domain = domain.union(type_with_symbol(&item).ok_or("Array promotion needs represented elements")?);
                    heap_strings::store(m, Slot::Array, &item);
                    items.push(item);
                }
                let typed = !domain.subset(Types::OPTIONAL_BYTES) && domain.subset(immediate.union(Types::BYTES));
                if domain.contains(Types::INT.union(Types::BOOL).union(Types::SYMBOL)) && !typed {
                    return Err("Array promotion cannot mix immediate and nested collection elements".into());
                }
                let (event, slot) = collection_slot(m, Types::ARRAY, typed.then_some(domain));
                if typed {
                    m.expressions.borrow_mut().set_heap_regions(&slot, crate::heap_regions::Regions::writable_array(domain));
                }
                m.state.runtime_arrays.insert(*id, slot.clone());
                self.allocations.push(Allocation::Array { event, items, frozen });
                slot
            }
            ("Hash", class) if m.world.runtime_classes.represented_hash(class) && object.default == Value::Nil => {
                let (types, domain) = if m.world.runtime_classes.is_nested(&object.class) {
                    (Types::QUERY_PARAMS, PARAMS_VALUE)
                } else {
                    (Types::INDIFFERENT_HASH, INDIFFERENT_VALUE)
                };
                let mut pairs = Vec::with_capacity(object.pairs.len());
                for (key, item) in &object.pairs {
                    let key = m.materialize(key)?;
                    let item = m.materialize(item)?;
                    if !scalar(&key) { return Err("native Hash initializer needs String or nil keys".into()); }
                    verify_key(m, &key)?;
                    let item = self.value(m, &item)?;
                    if !expr::types(&item).is_some_and(|types| types.subset(domain)) {
                        return Err("native Hash initializer exceeds its value domain".into());
                    }
                    heap_strings::store(m, heap_strings::hash_class(&m.world, &object.class), &item);
                    pairs.push(pair(m, key, item));
                }
                let (event, slot) = collection_slot(m, types, None);
                m.state.runtime_hashes.insert(*id, slot.clone());
                self.allocations.push(Allocation::Hash { event, pairs, types, frozen });
                slot
            }
            ("Array", "Array") => return Err("Hash promotion cannot replace an escaped Array header".into()),
            _ => return Err("Hash promotion requires an ordinary Array or represented Hash".into()),
        };
        self.active.pop();
        Ok(slot)
    }
}

fn is_array(m: &Machine, value: &Value) -> bool {
    expr::types(value) == Some(Types::ARRAY)
        || matches!(value, Value::Local(id) if m.state.heap.get(id).is_some_and(|o| o.class == "Array"))
}

pub(crate) fn collection_slot(m: &mut Machine, types: Types, values: Option<Types>) -> (u32, Value) {
    let mut arena = m.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    (event, arena.fresh(Expr::CollectionSlot { event, values }, types))
}

fn copy(
    m: &mut Machine,
    hash: Value,
    class: &str,
    ivars: indexmap::IndexMap<String, Value>,
    destination: usize,
) -> Result<Step, Failure> {
    let domain = match class {
        class if m.world.runtime_classes.is_nested(class) => Types::QUERY_PARAMS,
        class if m.world.runtime_classes.is_subclass(class) => Types::INDIFFERENT_HASH,
        _ => Types::HASH,
    };
    let site = m.stack.last().filter(|_| domain != Types::QUERY_PARAMS).map(|activation| CopySite {
        record: activation.record.id, pc: activation.pc, kind: CopyDomain::Values(domain.0),
    });
    let original = value_domain(&m.expressions.borrow(), &hash);
    if let Some(site) = site { crate::load_hints::inputs::hash_copy(site); }
    let widened = site.and_then(|site| m.native_admission.borrow().hash_copy_domains.get(&site).copied())
        .filter(|incoming| original.union(*incoming).subset(COPY_SCALAR_VALUES));
    let values = original.union(widened.unwrap_or(Types(0)));
    let source = heap_strings::hash_slot(&m.expressions.borrow(), &hash);
    heap_strings::flow(m, source, heap_strings::hash_class(&m.world, class));
    let (event, slot) = collection_slot(m, domain, Some(values));
    let mut arena = m.expressions.borrow_mut();
    if let (Some(site), Value::Dynamic { id, .. }) = (site, &slot) {
        arena.hash_copy_sites.insert(*id, site);
    }
    // Scalar-only copies may start with a wider domain on replay. A copy
    // containing collections must retain the write bounds of shared children.
    if widened.is_none() {
        if let Some(regions) = arena.heap_regions(&hash).cloned() {
            arena.set_heap_regions(&slot, regions);
        }
    }
    drop(arena);
    let (copy, state) = m.state.allocate(class, "Hash", ivars, vec![]);
    m.state = state;
    m.state.runtime_hashes.insert(copy.local()?, slot);
    returning(m, copy, destination)?;
    Ok(Step::IteratorHash(Action::Copy { event, hash, types: domain }))
}

pub(crate) fn bracket_copy(
    m: &mut Machine,
    source: &Value,
    class: &str,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some((_, hash)) = identity(m, source) else { return Ok(None) };
    if class != "Hash" && !m.world.runtime_classes.represented_hash(class) {
        return Err("shared Hash bracket subclass needs a class-specific runtime representation".into());
    }
    copy(m, hash, class, Default::default(), destination).map(Some)
}

fn check_string_value(m: &Machine, hash: &Value, value: &Value) -> Result<(), Failure> {
    if m.native_frame.as_ref().is_some_and(|frame| frame.arguments.iter().any(|arg|
        matches!((arg, value), (Value::Dynamic { id: left, .. }, Value::Dynamic { id: right, .. }) if left == right))) {
        return Ok(());
    }
    let Value::Dynamic { id, .. } = &hash else {
        return Err("iterator Hash accumulator missing".into());
    };
    let public = crate::return_region::materialized_strings(m);
    let arena = m.expressions.borrow();
    // Known byte content and ordered snapshots can wrap an existing pointer.
    // Peel those wrappers for the representation check, without allocating or
    // dropping the original expression used for the store.
    let mut source = value;
    let mut carried = false;
    for _ in 0..64 {
        let Value::Dynamic { id, .. } = source else { break };
        match &arena.nodes[id.0 as usize] {
            Expr::KnownBytes { value, .. } | Expr::Snapshot { value, .. } => source = value,
            _ if source == value && singleton_text(&arena.nodes[id.0 as usize]) => return Ok(()),
            Expr::HashReadSlot { .. } | Expr::HandlerValue { shared_heap_read: true, .. } => {
                carried = true;
                break;
            }
            // A completed request region exports its materialized Ruby value.
            // A Hash store keeps that pointer even when the Hash was allocated later.
            Expr::RegionValue { field: None, .. } if m.array_callback_depth == 0 && m.native_frame.is_none() => {
                carried = true;
                break;
            }
            Expr::Copy { .. } if m.array_callback_depth == 0 && m.native_frame.is_none()
                && !arena.saved_strings.contains(id) && !arena.scopes.contains_key(id) => {
                // This allocation belongs to the entry activation. It may
                // have been created before the destination Hash.
                carried = true;
                break;
            }
            Expr::NativeValue { field: 0, .. } => {
                carried = heap_strings::tracked(&arena, source);
                break;
            }
            Expr::Apply { op: PureOp::ArrayAt, args } => {
                // split constructs fresh, mutable String elements. A read
                // retains the element itself (or nil for a missing field).
                carried = private_string_items(&arena, &args[0])
                    || arena.hash_pair_field(source, 1) || matches!(&args[0], Value::Dynamic { id, .. }
                    if matches!(arena.nodes[id.0 as usize], Expr::Parameter { private_pair: true, .. }));
                break;
            }
            _ => break,
        }
    }
    // A String allocated within this activation can predate the Hash. Keep
    // the callback's own entry when testing values produced in an iteration.
    let first = m.iterator_expression_start
        .or_else(|| m.native_frame.as_ref().map(|frame| frame.first_expression))
        .map_or(id.0 as usize, |start| start.min(id.0 as usize));
    let owned = crate::return_region::private_string(&arena, value, first, &public, 0);
    // A frozen initialization String already has a stable header. Retain
    // the pointer on append and let heap_strings track the read domain.
    if expr::types(hash) == Some(Types::ARRAY)
        && matches!(source, Value::Dynamic { id, .. } if arena.saved_strings.contains(id))
        && crate::string_mutability::definitely_frozen(&arena, value, &m.state, 64)
    {
        return Ok(());
    }
    let frozen = crate::return_region::frozen_result(&arena, value, &m.state);
    if !(carried || owned)
        || frozen && !(owned && expr::types(hash) == Some(Types::HASH)
            && crate::string_mutability::definitely_frozen(&arena, value, &m.state, 64))
    {
        if std::env::var_os("CHIBURU_TRACE_HASH_STRING").is_some() {
            eprintln!("Hash String refusal: target={hash:?} value={value:?} depth={} first={first} owned={owned} carried={carried} frozen={frozen}", m.array_callback_depth);
            let mut value = value;
            for _ in 0..8 {
                let Value::Dynamic { id, .. } = value else { break };
                let expression = &arena.nodes[id.0 as usize];
                eprintln!("Hash String producer {id:?}: {expression:?}");
                match expression {
                    Expr::KnownBytes { value: source, .. } | Expr::Encoded { value: source, .. }
                    | Expr::Snapshot { value: source, .. } => value = source,
                    _ => break,
                }
            }
        }
        return Err("iterator Hash cannot store an aliased or frozen String value".into());
    }
    Ok(())
}

pub(crate) fn shared_array(m: &Machine, value: &Value) -> Option<Value> {
    let value = match value {
        Value::Local(id) => m.state.runtime_arrays.get(id)?,
        _ => value,
    };
    if !shared_slot(m, value, Types::ARRAY) { return None; }
    if m.state.array_contents.is_empty() { return Some(value.clone()); }
    Some(m.state.array_contents.read(&m.expressions.borrow(), value).clone())
}

fn shared_slot(m: &Machine, value: &Value, domain: Types) -> bool {
    let Value::Dynamic { types, .. } = value else {
        return false;
    };
    *types == domain && collection_origin(m, value)
}

// Existing indexed String keys are ASCII. A non-ASCII tag keeps the
// distinct Ruby keys :name and "name" disjoint in read and write proofs.
pub(crate) fn indexed_key(arena: &Expressions, key: &Value) -> Option<Vec<u8>> {
    if let Value::Symbol(name) = key {
        let mut bytes = vec![0xff];
        bytes.extend_from_slice(name.as_bytes());
        return Some(bytes);
    }
    arena.literal_bytes(key).filter(|bytes| bytes.is_ascii())
}

pub(crate) fn hash_indexed(m: &Machine, hash: &Value, key: &Value) -> Option<(Types, crate::heap_regions::Regions)> {
    let arena = m.expressions.borrow();
    let key = indexed_key(&arena, key)?;
    arena.heap_regions(hash)?.key(&key)
}

pub(crate) fn collection_origin(m: &Machine, value: &Value) -> bool {
    let Value::Dynamic { id, .. } = value else {
        return false;
    };
    let arena = m.expressions.borrow();
    if matches!(arena.nodes[id.0 as usize], Expr::RegionValue { .. } | Expr::Snapshot { .. }) {
        return arena.heap_regions(value).is_some();
    }
    let wire = arena.wire_shape(value);
    matches!(wire, Some(crate::host::Scalar::StringMap(_) | crate::host::Scalar::JsonValue(_) | crate::host::Scalar::JsonSymbolized))
        || (matches!(wire, Some(crate::host::Scalar::List(_))) && arena.heap_regions(value).is_some())
        || arena.hash_pair_field(value, 1) || matches!(
        arena.nodes[id.0 as usize],
        Expr::CollectionSlot { .. }
            | Expr::SavedArray(_)
            | Expr::SavedHash(expr::HashPartition::Whole(_))
            | Expr::HeapParameter { .. }
            | Expr::EachArray { shared: true, .. }
            | Expr::Parameter { .. }
            | Expr::NativeValue { field: 0, dense_array: false, .. }
            | Expr::HashReadSlot { .. }
            | Expr::HandlerValue { shared_heap_read: true, .. }
            | Expr::HashLookup {
                contains: false,
                ..
            }
    )
}

pub(crate) fn class_refinement(m: &Machine, value: &Value) -> Option<Step> {
    let types = expr::types(value)?;
    if types.0.count_ones() < 2 || !collection_origin(m, value) || types.contains(Types::INSTANCE) {
        return None;
    }
    // Re-execute just the send, with the receiver narrowed on both edges.
    // A domain can occupy more than one runtime tag (true and false).
    let (first, _, _) = expr::CLASS_DOMAINS
        .into_iter()
        .find(|(domain, _, _)| types.contains(*domain))?;
    Some(refine_as(m, value, first))
}

pub(crate) fn refine_as(m: &Machine, value: &Value, kind: Types) -> Step {
    let accepted = kind.tag_mask();
    let test = m.expressions.borrow_mut().intern(
        Expr::TypeTest {
            value: value.clone(),
            accepted,
        },
        Types::BOOL,
    );
    Step::Refine { value: test, nil_test: false }
}

pub(crate) fn union_empty(
    m: &mut Machine, receiver: &Value, implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some(types) = expr::types(receiver) else { return Ok(None) };
    let supported = Types::BYTES.union(Types::ARRAY).union(Types::HASH)
        .union(Types::QUERY_PARAMS).union(Types::INDIFFERENT_HASH);
    if types.0.count_ones() < 2 || !types.subset(supported) {
        return Ok(None);
    }
    for (domain, _, owner) in m.world.runtime_classes.clone().iter() {
        if types.contains(domain) {
            verify(m, owner, "empty?", implicit)?;
        }
    }
    // These boxed types all carry a length at the same offset. Take the
    // read at the send because the collection or String may be mutable.
    count(m, receiver.clone(), "empty?", destination).map(Some)
}

fn count(m: &mut Machine, value: Value, name: &str, destination: usize) -> Result<Step, Failure> {
    let empty = matches!(name, "empty?" | "any?");
    let types = if empty { Types::BOOL } else { Types::INT };
    let mut arena = m.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    let result = arena.fresh(Expr::HashReadSlot { event, types, encoding: None, environment_string: false, owned_string: false }, types);
    let result = if name == "any?" {
        arena.apply(PureOp::Not, vec![result], Types::BOOL)
    } else if empty {
        result
    } else {
        // Count reads the unsigned length of this particular header.
        // Keep that bound on the captured integer after the next write.
        arena.apply(PureOp::BoundedInteger { low: 0, high: u32::MAX as i64 }, vec![result], Types::INT)
    };
    drop(arena);
    returning(m, result, destination)?;
    Ok(Step::IteratorHash(Action::Count { event, hash: value, empty }))
}

pub(crate) fn capture_list(m: &Machine, value: &Value) -> bool {
    matches!(value, Value::Dynamic { id, types: Types::ARRAY }
        if matches!(m.expressions.borrow().nodes[id.0 as usize], Expr::CaptureList { .. }))
}

pub(crate) fn publish_captures(m: &Machine, row: &Value) {
    let mode = m.expressions.borrow().element(row).and_then(|(_, mode)| mode);
    heap_strings::store_unfrozen(m, Slot::Array, mode);
}

pub(crate) fn array_domain(m: &Machine, array: &Value) -> Types {
    let arena = m.expressions.borrow();
    if let Some(types) = arena.heap_regions(array).and_then(|domains| domains.whole.values(Types::ARRAY)) {
        return types;
    }
    if let Some((types, _)) = arena.element(array) {
        return types;
    }
    if let Value::Dynamic { id, .. } = array {
        if matches!(arena.nodes[id.0 as usize], Expr::HashReadSlot { types, .. }
            if types.contains(Types::INDIFFERENT_HASH))
        {
            return NATIVE_COLLECTION_VALUE;
        }
    }
    if m.native_frame.as_ref().is_some_and(|frame| frame.receiver.is_some()) {
        NATIVE_COLLECTION_VALUE
    } else if m.nested_array_domain() {
        PARAMS_VALUE
    } else {
        PARAMS_ARRAY_ITEM
    }
}

fn array_read_slot(m: &mut Machine, array: &Value, index: Option<&Value>) -> (u32, Value) {
    let indexed = index.and_then(|value| value.small().ok()).and_then(|index| array_position(m, array, index));
    let integer = index.and_then(|value| usize::try_from(value.small().ok()?).ok())
        .and_then(|index| m.array_facts.integer(array, index));
    let types = if integer.is_some() { Types::INT } else {
        indexed.as_ref().map_or_else(|| array_domain(m, array).union(Types::NIL), |(types, _)| *types)
    };
    let mut arena = m.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    let value = arena.fresh(Expr::HashReadSlot { event, types, encoding: None, environment_string: false, owned_string: false }, types);
    if let Some(index) = index.and_then(|i| usize::try_from(i.small().ok()?).ok()) {
        m.array_facts.note_hash_read(&mut arena, array, index, &value);
    }
    heap_strings::annotate_element(&mut arena, array, &value);
    if let Some((_, regions)) = indexed {
        arena.set_heap_regions(&value, regions);
    } else {
        arena.inherit_heap_regions(array, &value);
    }
    let value = if let Some(domain) = integer { domain.annotate(&mut arena, value, types) } else { value };
    drop(arena);
    if types.contains(Types::INSTANCE) { crate::arrays::objects::live::root(m, array, &value); }
    if let Some(keys) = index.and_then(|i| usize::try_from(i.small().ok()?).ok())
        .and_then(|i| m.array_facts.child_keys(array, i, &m.iterator_hash_reads)) {
        m.iterator_hash_reads.set_bound(value.clone(), keys);
    }
    mark_escape(m, &value);
    (event, value)
}

fn array_position(m: &Machine, array: &Value, index: i64) -> Option<(Types, crate::heap_regions::Regions)> {
    let arena = m.expressions.borrow();
    let positions = m.array_facts.positions.get(array).or_else(|| arena.heap_regions(array))?;
    let present = index >= 0 && m.array_facts.length(array).is_some_and(|length| (index as usize) < length);
    if present { positions.present_position(index) } else { positions.position(index) }
}

/// Read all block operands before entering the body, which can mutate the Array.
pub(crate) fn destructure(
    m: &mut Machine, array: Value, count: usize,
) -> (Vec<Value>, Action) {
    let element = array_domain(m, &array);
    let indexed = (0..count).map(|index| array_position(m, &array, index as i64)).collect::<Vec<_>>();
    let mut arena = m.expressions.borrow_mut();
    let pair = arena.pair(&array);
    let element_encoding = arena.heap_regions(&array).and_then(|region| region.element_encoding());
    let event = arena.nodes.len() as u32;
    let mut reads = Vec::with_capacity(count);
    let mut operands = Vec::with_capacity(count);
    for (index, indexed) in indexed.into_iter().enumerate() {
        let integer = m.array_facts.integer(&array, index);
        let (types, encoding) = if integer.is_some() { (Types::INT, None) } else if let Some(pair) = pair {
            pair.get(index).copied().unwrap_or((Types::NIL, None))
        } else {
            (indexed.as_ref().map_or_else(|| element.union(Types::NIL), |(types, _)| *types), element_encoding)
        };
        let read = arena.fresh(Expr::Apply {
            op: PureOp::ArrayAt,
            args: vec![array.clone(), Value::int(index as i64)],
        }, types);
        m.array_facts.note_hash_read(&mut arena, &array, index, &read);
        reads.push(read);
        let snapshot = arena.fresh(Expr::HandlerValue {
            event, field: index as u8, non_ascii: None, joined_string: false, shared_heap_read: true,
            encoding, modes: None, element: None,
        }, types);
        heap_strings::annotate(&mut arena, &snapshot, Slot::Array);
        if let Some((_, regions)) = indexed {
            arena.set_heap_regions(&snapshot, regions);
        } else {
            arena.inherit_heap_regions(&array, &snapshot);
        }
        operands.push(if let Some(domain) = integer {
            domain.annotate(&mut arena, snapshot, types)
        } else { snapshot });
    }
    drop(arena);
    for (index, value) in operands.iter().enumerate() {
        if let Some(keys) = m.array_facts.child_keys(&array, index, &m.iterator_hash_reads) {
            m.iterator_hash_reads.set_bound(value.clone(), keys);
        }
        mark_escape(m, value);
    }
    (operands, Action::HandlerValues { event, values: reads })
}

pub(crate) fn array_read(m: &mut Machine, array: Value, index: Value) -> (Value, Action) {
    let (event, value) = array_read_slot(m, &array, Some(&index));
    (value, Action::ArrayAt { event, array, index })
}

fn detect(
    m: &mut Machine, receiver: &Value, class: &str, block: &Value, implicit: bool,
    destination: usize,
) -> Result<Step, Failure> {
    verify(m, class, "detect", implicit)?;
    let (entry, rid) = m.world.ancestors(class)?.iter().find_map(|owner| {
        let entry = format!("{owner}#detect");
        let rid = m.world.snapshot["core_methods"][&entry].as_u64()?;
        Some((entry, rid))
    })
        .ok_or("shared collection detect requires a Ruby method")?;
    Ok(Step::Call(Call {
        rid, receiver: receiver.clone(), args: vec![], closure: Value::Nil,
        block: block.clone(), entry: Some(entry), keywords: vec![], destination,
    }))
}

// Separate snapshots of a field can reach the same Array. Key row
// observations by its address, retaining the ordered receiver on the
// generated read. Facts::write invalidates all possibly aliased keys.
fn indexed_source(m: &Machine, array: &Value) -> Value {
    crate::array_contents::identity(&m.expressions.borrow(), array)
        .map(crate::array_contents::pointer).unwrap_or_else(|| array.clone())
}

fn array_at(
    m: &mut Machine,
    array: Value,
    index: Value,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let key = index.small().ok().filter(|_| array_domain(m, &array) == Types::INSTANCE)
        .map(|i| {
            let tail = i >= 0 && m.array_facts.length(&array) == Some(i as usize + 1);
            (indexed_source(m, &array), if tail { -1 } else { i })
        });
    if let Some(value) = key.as_ref().and_then(|k| m.array_facts.indexed_reads.get(k)) {
        return returning(m, m.resolve(value), destination);
    }
    let (value, read) = array_read(m, array, index);
    if let Some(key) = key { m.array_facts.indexed_reads.insert(key, value.clone()); }
    crate::arrays::returning_with_action(m, value, destination, Some(read))
}

// One loop can take zero trips while another produces runtime rows.
// An empty local still has a distinct, Ruby-visible Array identity.
fn plain_empty_array(m: &Machine, value: &Value) -> Option<u64> {
    let Value::Local(id) = value else { return None };
    let object = m.state.heap.get(id)?;
    (object.kind == "Array" && object.class == "Array" && object.data.is_empty()
        && object.ivars.is_empty() && object.site.is_empty() && object.default == Value::Nil
        && !m.state.runtime_arrays.contains_key(id) && !m.state.escaped_arrays.contains(id)).then_some(*id)
}

// Only producers that establish element ownership can publish a
// String through a shallow copy. Slicing copies slots, not Strings.
fn private_string_items<'a>(arena: &'a crate::expr::Expressions, mut array: &'a Value) -> bool {
    loop {
        match arena.ordered_result(array) {
            Some(Expr::Split { .. } | Expr::SplitFields { .. }
                | Expr::EachArray { shared: false, private_strings: true, .. }) => return true,
            Some(Expr::ArrayWindow { array: source, .. }) => array = source,
            Some(Expr::Iterate { array: source, parameter, body, mode: expr::Iteration::Map, guard: None }) => {
                // A substitution may reuse its input on a miss. In either
                // case ownership follows this particular iteration's input.
                let input = match arena.ordered_result(body) {
                    Some(Expr::Copy { .. }) if matches!(body, Value::Dynamic { id, .. } if id > parameter) =>
                        return true,
                    Some(Expr::Substitute { value, .. }) => value,
                    _ => body,
                };
                if !matches!(input, Value::Dynamic { id, .. } if id == parameter) { return false; }
                array = source;
            }
            _ => return false,
        }
    }
}

fn shared_concat(m: &mut Machine, receiver: &Value, source: &Value, implicit: bool, destination: usize)
    -> Result<Option<Step>, Failure>
{
    use crate::arrays::objects::{live, tree::Schema};
    let target = shared_array(m, receiver);
    let source = m.resolve(source);
    let empty = plain_empty_array(m, receiver);
    let shared = shared_array(m, &source);
    if !m.state.array_contents.is_empty() {
        for array in target.iter().chain(shared.iter()) {
            crate::array_contents::check_access(m, array)?;
        }
    }
    let packed = if shared.is_none() && expr::types(&source) == Some(Types::ARRAY) {
        let arena = m.expressions.borrow();
        arena.element(&source).filter(|(items, _)| items.subset(Types(15))
            && if items.contains(Types::BYTES) { private_string_items(&arena, &source) }
                else { crate::array_edits::private_scalar(m, &source) })
    } else { None };
    if let (None, Some((element, _))) = (&target, packed) {
        if let Value::Local(id) = receiver {
            if m.iterator_local_start.is_some_and(|start| *id < start)
                && !m.state.runtime_arrays.contains_key(id)
                && m.state.heap.get(id).is_some_and(|o| o.kind == "Array")
            {
                let prefix = &m.state.heap[id].data;
                let items = prefix.iter().try_fold(element, |items, value|
                    expr::types(&m.resolve(value)).map(|t| items.union(t)));
                if let Some(items) = items.filter(|t| t.subset(Types(15))) {
                    return Err(Failure::NeedArrayPromotion(*id, items));
                }
            }
        }
        return Ok(None);
    }
    if target.is_none() && (empty.is_none() || shared.is_none())
        || packed.is_none() && shared.is_none() && plain_empty_array(m, &source).is_none()
    { return Ok(None); }
    verify(m, "Array", "concat", implicit)?;
    for helper in ["__core_array_length", "__core_array_push", "__core_array_get"] {
        verify(m, "Array", helper, true)?;
    }
    if let Some(array) = &target {
        check_frozen(m, array, "Array")?;
        native_write_target(m, array)?;
    } else {
        crate::array_edits::mutable(m, receiver)?;
    }
    let Some(source) = shared.or_else(|| packed.map(|_| source)) else { return returning(m, receiver.clone(), destination) };
    let values = array_domain(m, &source);
    let shape = |value: &Value| {
        let Value::Dynamic { id, .. } = value else { return Err("Array concat needs a runtime array") };
        m.expressions.borrow().instance_refs.get(id).copied()
            .ok_or("Array concat needs an instance contract")
    };
    let action = if let Some(array) = target {
        if !values.subset(array_domain(m, &array)) || m.expressions.borrow().heap_regions(&array)
            .is_none_or(|r| !r.accepts_array_push(values, None)) {
            return Err("Array concat exceeds the receiver element domain".into());
        }
        if values == Types::INSTANCE {
            Schema::connect(m, shape(&array)?, shape(&source)?)?;
        } else if packed.is_some() && values.contains(Types::BYTES) {
            heap_strings::append_strings(m, &array, packed.and_then(|(_, mode)| mode));
        } else if !values.subset(Types::INT.union(Types::BOOL).union(Types::NIL)) {
            return Err("Array concat needs a proven element storage contract".into());
        }
        m.array_facts.write(&m.expressions.borrow(), &array);
        Action::ConcatArray { array, source }
    } else {
        if values != Types::INSTANCE { return Err("Array concat needs a known Array operand".into()); }
        let reference = shape(&source)?;
        let (event, array) = collection_slot(m, Types::ARRAY, Some(values));
        live::bind(&mut m.expressions.borrow_mut(), &array, reference);
        m.expressions.borrow_mut().set_heap_regions(&array, crate::heap_regions::Regions::writable_array(values));
        m.state.runtime_arrays.insert(empty.unwrap(), array);
        let length = m.array_facts.length(&source);
        Action::FreshCollection { allocations: vec![Allocation::ArrayCopy { event, source, length }] }
    };
    // Either array can still edit these rows, and self-concat visits
    // the very same objects more than once.
    if values == Types::INSTANCE { m.array_facts.fields.forget_collectors(&m.expressions.borrow()); }
    returning(m, receiver.clone(), destination)?;
    Ok(Some(Step::IteratorHash(action)))
}

// Copies have independent headers, but mutating an element must be
// visible through either Array. Keep the same instance layout owner.
pub(crate) fn copy_shared_array(m: &mut Machine, array: Value) -> (Value, Action) {
    let values = array_domain(m, &array);
    let (event, copy) = collection_slot(m, Types::ARRAY, Some(values));
    let mut arena = m.expressions.borrow_mut();
    if let (Value::Dynamic { id: source, .. }, Value::Dynamic { id, .. }) = (&array, &copy) {
        // Record distinct headers only for materialized pointers. A deferred
        // lookup can refer to a different object after its container changes.
        if matches!(&arena.nodes[source.0 as usize], Expr::HeapParameter { .. } | Expr::Parameter { .. }
            | Expr::CollectionSlot { .. } | Expr::NativeValue { .. } | Expr::HashReadSlot { .. }
            | Expr::HandlerValue { .. } | Expr::RegionValue { .. })
        {
            arena.array_copy_sources.insert(*id, *source);
        }
    }
    let regions = m.array_facts.positions.get(&array).or_else(|| arena.heap_regions(&array)).cloned();
    if let Some(regions) = regions {
        arena.set_heap_regions(&copy, crate::heap_regions::Regions::wide(regions.whole));
        if regions.has_indexed_prefix() {
            // Positions on this fresh header are path-local. A later
            // shift moves them without changing the shared element domains.
            m.array_facts.positions.insert(copy.clone(), regions);
        }
    }
    drop(arena);
    if values == Types::INSTANCE {
        crate::arrays::objects::live::root(m, &array, &copy);
        m.array_facts.fields.forget_collectors(&m.expressions.borrow());
    }
    if let Some(shape) = m.array_facts.shape(&array).cloned() {
        m.array_facts.set_shape(&copy, shape);
    }
    let length = m.array_facts.length(&array);
    (copy, Action::FreshCollection {
        allocations: vec![Allocation::ArrayCopy { event, length, source: array }],
    })
}

/// The represented Array has a closed, acyclic element domain. Array#flatten!
/// cannot invoke user conversion in this case. Check the leaves including
/// instance classes, since even a scalar can implement #to_ary.
fn flatten_shared(
    m: &mut Machine, receiver: &Value, array: &Value, implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    use crate::heap_regions::{Regions, COLLECTIONS};
    let Value::Dynamic { id, .. } = array else { return Ok(None) };
    // A flat domain proves a no-op regardless of how the header was
    // obtained. Only the mutating case needs a known backing allocation.
    let (domain, rows) = {
        let arena = m.expressions.borrow();
        let Some(shape) = arena.heap_regions(array) else { return Ok(None) };
        if shape.has_indexed_prefix() { return Ok(None); }
        (shape.whole, arena.instance_refs.get(id).copied())
    };
    let Some(items) = domain.values(Types::ARRAY) else { return Ok(None) };
    let mut leaves = Types(items.0 & !Types::ARRAY.0);
    if items.contains(Types::ARRAY) {
        // Only a mapped version proves that every child is a fresh,
        // one-level shared Array, including a literal with no elements.
        if !matches!(m.expressions.borrow().nodes[id.0 as usize],
            Expr::CollectionSlot { event, .. } if event != id.0) {
            return Ok(None);
        }
        leaves = leaves.union(domain.next().values(Types::ARRAY).unwrap_or(Types(0)));
    }
    if leaves.contains(COLLECTIONS) { return Ok(None); }
    for (name, private) in [("flatten!", implicit), ("__core_frozen", true),
        ("__array_flatten_into", true), ("each", false), ("<<", false), ("__core_array_replace", true)] {
        verify(m, "Array", name, private)?;
    }
    verify(m, "Integer", "__to_int", false)?;
    let check = |m: &mut Machine, class: &str| -> Result<(), Failure> {
        verify(m, class, "__array_try_to_ary", true)?;
        if crate::reflection::presence(&m.world, class, "to_ary")?.0 {
            return Err("Array flatten! needs analyzed to_ary dispatch".into());
        }
        Ok(())
    };
    for (ty, _, class) in m.world.runtime_classes.clone().iter() {
        if leaves.contains(ty) { check(m, class)?; }
    }
    if leaves.contains(Types::INSTANCE) {
        check(m, &crate::arrays::objects::live::element_class(m, array)?)?;
    }
    crate::array_edits::mutable(m, array)?;
    check_frozen(m, array, "Array")?;
    if !items.contains(Types::ARRAY) { return returning(m, Value::Nil, destination); }
    let header = crate::array_contents::Header::resolve(m, receiver, array)?;
    native_write_target(m, array)?;
    let flat = crate::host_each::in_place::version(m, header.event, Regions::writable_array(leaves).whole, rows.as_slice())?;
    m.array_facts.write(&m.expressions.borrow(), array);
    if leaves == Types(0) { m.array_facts.set_shape(&flat, Default::default()); }
    header.flatten(m, flat, leaves, rows)?;
    let mut arena = m.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    let types = Types::ARRAY.union(Types::NIL);
    let result = arena.fresh(Expr::HashReadSlot { event, types, encoding: None, environment_string: false, owned_string: false }, types);
    arena.set_heap_regions(&result, Regions::writable_array(leaves));
    if let Some(shape) = rows { crate::arrays::objects::live::bind(&mut arena, &result, shape); }
    drop(arena);
    returning(m, result, destination)?;
    Ok(Some(Step::IteratorHash(Action::EditArray { event, array: array.clone(), edit: ArrayEdit::Flatten })))
}

pub(crate) fn array_send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if let ("concat", [source], Value::Nil) = (name, args, block) {
        if let Some(step) = shared_concat(m, receiver, source, implicit, destination)? {
            return Ok(Some(step));
        }
    }
    let append = *block == Value::Nil && matches!((name, args), ("<<", [_]) | ("push", _));
    // A private map can reach its first mutation before a loop or a
    // recursive call has required a shared field. Publish it at that
    // mutation, using the same alias and allocation as a field store.
    let (array, publish) = if let Some(array) = shared_array(m, receiver) {
        (array, None)
    } else if append && !args.is_empty() {
        let Some(items) = crate::structured_lower::mapped_items(m, receiver) else { return Ok(None); };
        let (array, allocation) = crate::structured_lower::share_map(m, receiver.clone(), items);
        (array, Some(allocation))
    } else {
        return Ok(None);
    };
    if let ("equal?" | "==" | "eql?", [other], Value::Nil) = (name, args, block) {
        let other = m.resolve(other);
        if let Some(rhs) = shared_array(m, &other) {
            // Identity proves value equality, but distinct addresses do
            // not prove inequality. Keep element comparison separate.
            let identical = {
                let arena = m.expressions.borrow();
                crate::array_contents::identity(&arena, &array).is_some_and(|key|
                    Some(key) == crate::array_contents::identity(&arena, &rhs))
            };
            if identical || name == "equal?" {
                verify(m, "Array", name, implicit)?;
                let result = if identical { Value::Bool(true) } else {
                    m.expressions.borrow_mut().intern(Expr::SamePointer { left: array, right: rhs }, Types::BOOL)
                };
                return returning(m, result, destination);
            }
        } else if matches!(type_with_symbol(&other),
            Some(Types::BYTES | Types::NIL | Types::BOOL | Types::INT | Types::SYMBOL))
            || matches!(&other, Value::Saved(id) if m.world.objects.get(id).is_some_and(|object|
                object["kind"] == "String" && object["singleton_class"].is_null()))
        {
            verify(m, "Array", name, implicit)?;
            if name == "==" {
                let owner = m.world.owner(&other, &m.state)?;
                if crate::reflection::response_hook(&mut m.world, &owner)?.is_some() {
                    return Err("Array equality needs the other operand's conversion hook".into());
                }
                crate::collection_equality::non_collection(m, "Array", &other)?;
            }
            return returning(m, Value::Bool(false), destination);
        }
    }
    // These operations observe the receiver or its length. Neither
    // requires an agreement about the types of its elements.
    if name == "respond_to?" && *block == Value::Nil {
        verify(m, "Array", name, implicit)?;
        return crate::reflection::respond_to(m, receiver, "Array", args, destination).map(Some);
    }
    if *block == Value::Nil && matches!(name, "class" | "is_a?" | "kind_of?" | "instance_of?") {
        if let Some(value) = crate::dynamic::send(m, &array, name, args, implicit)? {
            return returning(m, value, destination);
        }
    }
    if matches!((name, args, block), ("nil?" | "!", [], Value::Nil)) {
        verify(m, "Array", name, implicit)?;
        return returning(m, Value::Bool(false), destination);
    }
    if *block == Value::Nil && m.iterator_append_target.is_none() && args.is_empty()
        && matches!(name, "length" | "size" | "empty?")
    {
        verify(m, "Array", name, implicit)?;
        let empty = name == "empty?";
        if let Some(length) = m.array_facts.length(&array) {
            let value = if empty { Value::Bool(length == 0) } else { Value::int(length as i64) };
            return returning(m, value, destination);
        }
        let types = if empty { Types::BOOL } else { Types::INT };
        if m.pure_array_callback {
            let op = if empty { PureOp::Empty } else { PureOp::ByteSize };
            let value = m.expressions.borrow_mut().apply(op, vec![array], types);
            return returning(m, value, destination);
        }
        return count(m, array, name, destination).map(Some);
    }
    if !m.state.array_contents.is_empty() {
        if append {
            crate::array_contents::check_append(m, &array, args)?;
        } else {
            crate::array_contents::check_access(m, &array)?;
        }
    }
    if matches!(name, "index" | "rindex") && args.len() > 1 {
        verify(m, "Array", name, implicit)?;
        let message = Value::text(&format!(
            "wrong number of arguments (given {}, expected 0..1)", args.len(),
        ));
        return Err(Failure::Ruby(Value::error_with_message("ArgumentError", message)));
    }
    // An empty shared Array cannot yield. Preserve the receiver and
    // frozen checks for destructive methods, and allocate a fresh result
    // for filters even if their block is unreachable.
    if args.is_empty() && matches!(name, "clear" | "delete_if" | "keep_if" | "flatten!" | "select" | "filter"
        | "reject" | "all?" | "any?" | "count") && m.array_facts.length(&array) == Some(0) {
        match (name, block) {
            ("clear", Value::Nil) => {
                verify(m, "Array", name, implicit)?;
                check_frozen(m, &array, "Array")?;
                return returning(m, receiver.clone(), destination);
            }
            ("delete_if" | "keep_if", Value::Block { .. }) => {
                verify(m, "Array", name, implicit)?;
                for op in ["__core_block_given", "__core_frozen", "__core_ruby_array_empty", "__core_array_replace"] {
                    verify(m, "Array", op, true)?;
                }
                verify(m, "Integer", "<", false)?;
                check_frozen(m, &array, "Array")?;
                return returning(m, receiver.clone(), destination);
            }
            ("flatten!", Value::Nil) => {
                verify(m, "Array", name, implicit)?;
                for op in ["__core_frozen", "__array_flatten_into", "each", "block_given?", "length"] {
                    verify(m, "Array", op, true)?;
                }
                for op in ["__to_int", "==", "<"] { verify(m, "Integer", op, false)?; }
                check_frozen(m, &array, "Array")?;
                return returning(m, Value::Nil, destination);
            }
            ("all?" | "any?" | "count", Value::Block { .. }) => {
                verify(m, "Array", name, implicit)?;
                verify(m, "Array", "each", false)?;
                verify(m, "Array", "block_given?", true)?;
                verify(m, "Array", "length", true)?;
                verify(m, "Integer", "<", false)?;
                let value = if name == "count" { Value::int(0) } else { Value::Bool(name == "all?") };
                return returning(m, value, destination);
            }
            ("select" | "filter" | "reject", Value::Block { .. }) => {
                verify(m, "Array", name, implicit)?;
                for op in ["__core_block_given", "each", "block_given?", "length"] {
                    verify(m, "Array", op, true)?;
                }
                verify(m, "Integer", "<", false)?;
                let (empty, state) = m.state.allocate("Array", "Array", Default::default(), vec![]);
                m.state = state;
                return returning(m, empty, destination);
            }
            _ => {}
        }
    }
    if name == "each_with_index" && args.is_empty() {
        verify(m, "Array", name, implicit)?;
        if *block == Value::Nil {
            verify(m, "Array", "to_enum", true)?;
            return crate::iteration::wrap(m, receiver.clone(), name, vec![], destination);
        }
        if matches!(block, Value::Block { .. }) {
            return crate::host_each::indexed(m, array, receiver.clone(), block, false, destination).map(Some);
        }
    }
    if matches!((name, args, block), ("inject" | "reduce", [_], Value::Block { .. })
        | ("all?" | "any?", [], Value::Block { .. }))
        && array_domain(m, &array) == Types::INSTANCE
    {
        verify(m, "Array", name, implicit)?;
        let entry = format!("Enumerable#{name}");
        let rid = m.world.snapshot["core_methods"][&entry].as_u64().ok_or("missing Enumerable fold")?;
        return Ok(Some(Step::Call(Call {
            rid, receiver: receiver.clone(), args: args.to_vec(), closure: Value::Nil,
            block: block.clone(), entry: Some(entry), keywords: vec![], destination,
        })));
    }
    if let Some(step) = crate::arrays::scan_shared(
        m, array.clone(), name, args, block, implicit, destination,
    )? {
        return Ok(Some(step));
    }
    if matches!((name, args, block), ("to_a" | "to_ary", [], Value::Nil)) {
        verify(m, "Array", name, implicit)?;
        return returning(m, receiver.clone(), destination);
    }
    if matches!((name, args, block), ("dup", [], Value::Nil)) {
        verify(m, "Array", name, implicit)?;
        verify(m, "Array", "initialize_dup", true)?;
        verify(m, "Array", "initialize_copy", true)?;
        let (copy, action) = copy_shared_array(m, array);
        return crate::arrays::returning_with_action(m, copy, destination, Some(action));
    }
    if matches!((name, args, block), ("freeze" | "frozen?", [], Value::Nil)) {
        verify(m, "Array", name, implicit)?;
        return freeze_send(m, receiver, &array, name, destination);
    }
    if let ("each" | "reverse_each", [], Value::Block { .. }) = (name, args, block) {
        verify(m, "Array", name, implicit)?;
        if name == "each" && m.array_facts.length(&array) == Some(0) {
            verify(m, "Array", "block_given?", true)?;
            verify(m, "Array", "length", true)?;
            verify(m, "Integer", "<", false)?;
            return returning(m, receiver.clone(), destination);
        }
        return crate::host_each::analyze_shared_array(m, array, block, receiver, name, destination).map(Some);
    }
    if let ("delete_if" | "keep_if", [], Value::Block { .. }) = (name, args, block) {
        verify(m, "Array", name, implicit)?;
        for selector in ["__core_block_given", "__core_frozen", "__core_ruby_array_empty",
            "__core_array_length", "__core_array_get", "__core_array_replace"] {
            verify(m, "Array", selector, true)?;
        }
        verify(m, "Array", "<<", false)?;
        check_frozen(m, &array, "Array")?;
        native_write_target(m, &array)?;
        return crate::host_each::analyze_shared_array(m, array, block, receiver, name, destination).map(Some);
    }
    if let ("map!" | "collect!", [], Value::Block { .. }) = (name, args, block) {
        verify(m, "Array", name, implicit)?;
        for selector in ["__core_block_given", "__core_frozen", "__core_array_length",
            "__core_array_get", "__core_array_set"] {
            verify(m, "Array", selector, true)?;
        }
        check_frozen(m, &array, "Array")?;
        if m.array_facts.length(&array) == Some(0) {
            verify(m, "Integer", "<", false)?;
            return returning(m, receiver.clone(), destination);
        }
        native_write_target(m, &array)?;
        return crate::host_each::analyze_shared_array(m, array, block, receiver, name, destination).map(Some);
    }
    if let ("detect", [], Value::Block { .. }) = (name, args, block) {
        return detect(m, receiver, "Array", block, implicit, destination).map(Some);
    }
    if let ("+", [right], Value::Nil) = (name, args, block) {
        let right = m.materialize(right)?;
        if let Some(result) = crate::arrays::concat(m, &array, &right, implicit)? {
            // Ruby reads both operands at this send, so future mutations
            // must not alter the copied Array or its object identity.
            let (result, action) = crate::predicate_values::snapshot(m, result)?;
            returning(m, result, destination)?;
            return Ok(Some(Step::IteratorHash(action)));
        }
    }
    if let ("==", [other], Value::Nil) = (name, args, block) {
        if crate::collection_equality::class_object(m, other) {
            verify(m, "Array", name, implicit)?;
            let equal = crate::collection_equality::non_collection(m, "Array", other)?;
            return returning(m, Value::Bool(equal), destination);
        }
    }
    if name == "join" && *block == Value::Nil {
        if let Some(step) = crate::structured_lower::join(m, array.clone(), args, implicit, destination)? {
            return Ok(Some(step));
        }
    }
    if args.is_empty() && matches!(name, "map" | "collect")
        && matches!(block, Value::Local(id) if m.state.heap[id].kind == "BoundMethod")
    {
        verify(m, "Array", name, implicit)?;
        return crate::host_each::analyze_method_map(m, array, block, name, destination).map(Some);
    }
    // All three reads observe the same row until a possible array
    // mutation. Share its identity so a tag guard also refines a later
    // read through another spelling of the index.
    if *block == Value::Nil && (name == "last" && args.is_empty()
        || matches!(name, "[]" | "at") && matches!(args, [index] if *index == Value::int(-1)))
    {
        verify(m, "Array", name, implicit)?;
        let key = (indexed_source(m, &array), -1);
        if let Some(value) = m.array_facts.indexed_reads.get(&key) {
            return returning(m, m.resolve(value), destination);
        }
        let length = m.array_facts.length(&array);
        if length == Some(0) { return returning(m, Value::Nil, destination); }
        let index = length.map(|length| Value::int((length - 1) as i64));
        let (event, value) = array_read_slot(m, &array, index.as_ref());
        m.array_facts.indexed_reads.insert(key, value.clone());
        returning(m, value, destination)?;
        return Ok(Some(Step::IteratorHash(Action::LastArray { event, array })));
    }
    if append {
        verify(m, "Array", name, implicit)?;
        check_frozen(m, &array, "Array")?;
        native_write_target(m, &array)?;
        let Some(last) = args.last() else {
            return returning(m, receiver.clone(), destination);
        };
        let hash = if m.iterator_append_target.is_some() {
            iterator_root(m)?
        } else {
            array.clone()
        };
        let mut promotion = Promotion::new(&hash);
        promotion.allocations.extend(publish);
        let domain = array_domain(m, &array);
        let mut items = Vec::with_capacity(args.len());
        for item in args {
            // A fresh capture list is already a Wasm array of optional
            // Strings. Only this exact immutable element contract may be
            // published to the outer collector.
            let captured = domain == Types::ARRAY && capture_list(m, item)
                && {
                    let arena = m.expressions.borrow();
                    matches!(item, Value::Dynamic { id, .. } if arena.heap_regions(&array).is_some_and(|region|
                        region.accepts_string_row(*id, arena.element(item).and_then(|(_, mode)| mode))))
                };
            let stored = if captured {
                publish_captures(m, item);
                item.clone()
            } else if domain == Types::INSTANCE {
                let first = m.source_loop.as_ref().map(|s| s.first_local).or(m.iterator_local_start)
                    .or_else(|| m.native_frame.as_ref().map(|f| f.first_local))
                    .or_else(|| m.stack.last()?.frame.local().ok()).unwrap_or(m.state.next_id);
                crate::arrays::objects::tree::pack(m, &array, item, &mut promotion.allocations, first)?
            } else if type_with_symbol(item).is_some_and(|types| types.subset(Types::INT.union(Types::BOOL).union(Types::SYMBOL))) {
                item.clone()
            } else {
                promotion.item(m, item)?
            };
            let types = type_with_symbol(&stored).ok_or("shared Array write needs a represented value")?;
            if !types.subset(domain) {
                return Err("shared Array write exceeds its value domain".into());
            }
            let arena = m.expressions.borrow();
            if !captured && arena.heap_regions(&array).is_some_and(|regions|
                !regions.accepts_array_push(types, arena.heap_regions(&stored)))
            {
                return Err("fresh Array write exceeds its allocation bounds".into());
            }
            drop(arena);
            heap_strings::append(m, &array, &stored);
            items.push(stored);
        }
        // Another symbolic receiver may identify this same shared Array.
        if domain == Types::INSTANCE && items.iter().any(|item|
            !matches!(item, Value::Dynamic { id, .. } if promotion.allocations.iter().any(|a|
                matches!(a, Allocation::Instance { event, .. } if *event == id.0))))
        {
            m.array_facts.fields.forget_collectors(&m.expressions.borrow());
        }
        let shape = m.array_facts.shape(&array).filter(|_| domain == Types::INSTANCE).cloned();
        m.array_facts.write(&m.expressions.borrow(), &array);
        if let Some(shape) = shape {
            m.array_facts.set_shape(&array, shape.after_append(items.len()));
        }
        let stored = if domain == Types::INSTANCE { items.last().unwrap().clone() } else { last.clone() };
        let key = (indexed_source(m, &array), -1);
        m.array_facts.indexed_reads.insert(key, stored);
        returning(m, receiver.clone(), destination)?;
        return Ok(Some(Step::IteratorHash(Action::PushArray {
            array,
            items,
            allocations: promotion.allocations,
        })));
    }
    if *block == Value::Nil {
        if let ("[]" | "at", [value]) = (name, args) {
            let class = match expr::types(value) {
                Some(Types::NIL) => Some("NilClass"),
                Some(Types::BYTES) => Some("String"),
                _ => None,
            };
            if let Some(class) = class {
                verify(m, "Array", name, implicit)?;
                verify(m, class, "__to_int", true)?;
                if m.world.lookup(class, "to_int", true, true, false, None)?.is_some() {
                    return Err("shared Array index needs source to_int conversion".into());
                }
                let message = Value::text(&format!("no implicit conversion of {class} into Integer"));
                return Err(Failure::Ruby(Value::error_with_message("TypeError", message)));
            }
        }
        let index = match (name, args) {
            ("first", []) => Some(Value::int(0)),
            ("[]" | "at", [index]) if expr::types(index) == Some(Types::INT) => Some(index.clone()),
            _ => None,
        };
        if let Some(index) = index {
            verify(m, "Array", name, implicit)?;
            return array_at(m, array, index, destination);
        }
        if name == "clear" && args.is_empty() {
            verify(m, "Array", name, implicit)?;
            crate::array_edits::mutable(m, &array)?;
            check_frozen(m, &array, "Array")?;
            native_write_target(m, &array)?;
            if m.expressions.borrow().heap_regions(&array)
                .is_some_and(crate::heap_regions::Regions::has_indexed_prefix)
            {
                return Err("shared Array clear would change an indexed allocation bound".into());
            }
            m.array_facts.write(&m.expressions.borrow(), &array);
            m.array_facts.set_shape(&array, Default::default());
            returning(m, receiver.clone(), destination)?;
            return Ok(Some(Step::IteratorHash(Action::ClearArray { array })));
        }
        if matches!(name, "pop" | "shift") && args.is_empty() {
            verify(m, "Array", name, implicit)?;
            check_frozen(m, &array, "Array")?;
            native_write_target(m, &array)?;
            if name == "shift" && m.expressions.borrow().heap_regions(&array)
                .is_some_and(crate::heap_regions::Regions::has_indexed_prefix)
            {
                return Err("shared Array shift would change an indexed allocation bound".into());
            }
            let length = m.array_facts.length(&array);
            let index = if name == "shift" { Some(0) } else {
                length.and_then(|length| length.checked_sub(1))
            }.map(|index| Value::int(index as i64));
            let (event, value) = array_read_slot(m, &array, index.as_ref());
            let shape = m.array_facts.shape(&array).cloned();
            let positions = m.array_facts.positions.get(&array).cloned();
            m.array_facts.write(&m.expressions.borrow(), &array);
            if name == "shift" {
                if let Some(positions) = positions {
                    m.array_facts.positions.insert(array.clone(), positions.after_array_shift());
                }
            } else if let Some(positions) = positions {
                m.array_facts.positions.insert(array.clone(), positions);
            }
            if let Some(shape) = shape {
                m.array_facts.set_shape(&array, shape.after_remove(name == "shift"));
            }
            let result = if length == Some(0) { Value::Nil } else { value };
            let action = if name == "shift" { Action::ShiftArray { event, array } }
                else { Action::PopArray { event, array } };
            // The action already captures the value before the Array changes.
            return crate::arrays::returning_with_action(m, result, destination, Some(action));
        }
        if name == "flatten!" && args.is_empty() {
            if let Some(step) = flatten_shared(m, receiver, &array, implicit, destination)? {
                return Ok(Some(step));
            }
        }
        if name == "compact!" && args.is_empty() {
            for (selector, implicit) in [(name, implicit), ("compact", false), ("each", false),
                ("<<", false), ("length", false), ("__core_frozen", true),
                ("__core_array_length", true), ("__core_array_replace", true)]
            {
                verify(m, "Array", selector, implicit)?;
            }
            crate::array_edits::mutable(m, &array)?;
            check_frozen(m, &array, "Array")?;
            native_write_target(m, &array)?;
            let remaining = Types(array_domain(m, &array).0 & !Types::NIL.0);
            let mut arena = m.expressions.borrow_mut();
            let regions = arena.heap_regions(&array).cloned();
            if regions.as_ref().is_some_and(|regions| !regions.allows_compaction(remaining)) {
                return Err("shared Array compact! may change an indexed allocation bound".into());
            }
            let event = arena.nodes.len() as u32;
            let types = Types::ARRAY.union(Types::NIL);
            let result = arena.fresh(Expr::HashReadSlot { event, types, encoding: None, environment_string: false, owned_string: false }, types);
            if let Some(regions) = regions {
                arena.set_heap_regions(&result, regions);
            }
            drop(arena);
            m.array_facts.write(&m.expressions.borrow(), &array);
            returning(m, result, destination)?;
            return Ok(Some(Step::IteratorHash(Action::EditArray { event, array, edit: ArrayEdit::Compact })));
        }
    }
    Err(format!("shared Array operation needs ordered lowering: {name}").into())
}

fn discover_iterator_target(m: &Machine, receiver: &Value, name: &str, args: &[Value]) -> Result<(), Failure> {
    // A lazily materialized snapshot is still caller-owned even when
    // its first Ruby name was resolved inside this block. Request the
    // same header as for a reassigned field before updating the local copy.
    if (m.source_loop.is_some() || m.iterator_local_start.is_some())
        && matches!(receiver, Value::Local(_)) && matches!(name, "[]=" | "store")
        && matches!(args, [key, value] if [key, value].into_iter()
            .all(|v| type_with_symbol(v).is_some_and(|t| t.subset(Types::OPTIONAL_BYTES))))
    {
        crate::saved::require_initial_collection(m, receiver, Types::HASH)?;
    }
    // A membership check can precede the first assignment in the block.
    // On the next yield it must see the preceding iteration's stores.
    let probe = m.array_hash_collector && matches!(name, "[]" | "key?" | "has_key?" | "include?" | "member?")
        && matches!(args, [value @ Value::Dynamic { .. }] if scalar(value))
        && matches!(receiver, Value::Local(id) if !m.state.frozen.contains(id));
    if probe || matches!(name, "[]=" | "store") {
        if let Value::Local(id) = receiver {
            if (m.hash_callback || m.array_hash_collector && empty_collector(&m.state, *id))
                && m.iterator_local_start.is_some_and(|start| *id < start)
                && m.iterator_append_target != Some(*id)
                // Represented Hashes keep their allocation identity so the
                // traversal effect proof can distinguish aliases at each call.
                && !m.state.runtime_hashes.contains_key(id)
                && m.state.heap.get(id).is_some_and(|object| object.kind == "Hash")
            {
                mutable(m, receiver)?;
                if m.state.heap[id].default != Value::Nil
                    || m.state.aliases.values().any(|value| value == receiver)
                {
                    return Err("iterator cannot promote this Hash write target".into());
                }
                if let [key, _] = args {
                    let table = &m.state.heap[id];
                    if crate::symbolic::join::field_table(table)
                        && crate::branch_facts::symbol(m, key).is_some_and(|k|
                            table.pairs.iter().any(|(key, _)| matches!(key, Value::Symbol(name) if name == &k)))
                    {
                        // The ordinary store can update a known entry.
                        // Discover the precise changed fields at the exit.
                        return Ok(());
                    }
                }
                let contract = if let ([key, item], true) = (args, empty_collector(&m.state, *id)) {
                    // The callback may be the first observation of the
                    // destination. A Symbol key does not inherit the String
                    // key domain (or the value type) of the source table.
                    forwarded_partition(m, key, item).or_else(|| {
                        let keys = type_with_symbol(key).filter(|ty| *ty == Types::SYMBOL)?;
                        let item = m.resolve(item);
                        let values = type_with_symbol(&item)?;
                        if !values.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL)
                            .union(Types::SYMBOL).union(crate::heap_regions::COLLECTIONS))
                        { return None; }
                        collector_contract(m, keys, values, &item)
                    })
                } else { None };
                return Err(Failure::NeedHashPromotion(*id, contract.map(Box::new)));
            }
        }
    }
    Ok(())
}

pub(crate) fn super_access(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    destination: usize,
) -> Result<Option<Step>, Failure> {
    discover_iterator_target(m, receiver, name, args)?;
    let storage = identity(m, receiver);
    if name == "default" {
        if let Some(default) = local_default(m, receiver) {
            return crate::hash_defaults::return_default(m, receiver, args, default, destination);
        }
        if storage.is_some() {
            if args.len() > 1 {
                return Err(Failure::Ruby(Value::error("ArgumentError")));
            }
            return returning(m, Value::Nil, destination);
        }
        return crate::hash_defaults::get(m, receiver, args, destination);
    }
    let Some((_, hash)) = storage else {
        if let ("key?" | "has_key?" | "include?" | "member?", [key]) = (name, args) {
            if let Some(value) = crate::collection_fetch::string_membership(m, receiver, key)? {
                return returning(m, value, destination);
            }
        }
        if let ("[]", [key]) = (name, args) {
            if m.state.object(receiver).is_ok_and(|object| crate::hash_defaults::callback(&object.default).is_some()) {
                return crate::hash_defaults::lookup(m, receiver, "Hash", key, true, destination);
            }
        }
        return Ok(None);
    };
    write_to(m, receiver, "Hash", hash, name, args, true, destination).map(Some)
}

/// A joined lookup can have a known type without a common value. Keep
/// the branch and its control-flow boundaries. A boolean may stand in for
/// the result only if the selected successor cannot observe the object.
fn truth_only(m: &Machine, source: usize, destination: usize, types: Types) -> Option<()> {
    use crate::opcode::Opcode::*;
    if types == Types(0) || types.contains(Types::NIL) { return None; }
    let frame = m.stack.last()?;
    let pc = source + 1;
    let test = frame.record.instructions.get(pc)?;
    if test.args.first() != Some(&(destination as i64)) { return None; }
    let successor = match test.op {
        JumpNil => pc + 1,
        JumpNot if !types.contains(Types::BOOL) => pc + 1,
        JumpIf if !types.contains(Types::BOOL) => frame.flow.targets[pc]?,
        _ => return None,
    };
    let live = m.register_liveness(frame)?;
    (!live.before.get(successor)?.bit(destination as u64)).then_some(())
}

fn finish_read(
    m: &mut Machine, hash: Value, key: &Value, cache_key: Key, types: Types,
    contains: bool, destination: usize,
) -> Result<Step, Failure> {
    let site = m.stack.last().map(|frame| (frame.pc, destination));
    let (value, action) = load_entry(m, hash, key, cache_key, types, contains, site);
    let step = returning(m, value, destination)?.ok_or("Hash test continuation")?;
    Ok(action.map(Step::IteratorHash).unwrap_or(step))
}

/// Called after the wrapper dispatch and key normalization have been proven.
/// Preserve ordinary promotion, alias invalidation, and value-domain checks.
pub(crate) fn planned_access(
    m: &mut Machine, receiver: &Value, key: &Value, write: Option<Value>, site: Option<(usize, usize)>,
) -> Result<(Value, Option<Action>), Failure> {
    let name = if write.is_some() { "[]=" } else { "[]" };
    discover_iterator_target(m, receiver, name, std::slice::from_ref(key))?;
    let (_, hash) = identity(m, receiver).ok_or("missing shared Hash")?;
    verify(m, "Hash", name, true)?;
    if let Some(value) = write {
        let action = store_entry(m, receiver, hash, key, &value)?;
        return Ok((value, Some(action)));
    }
    let class = m.world.owner(receiver, &m.state)?;
    let types = read_type(m, &class, &hash, name, key)?;
    let cache_key = Key::new(&m.expressions.borrow(), key);
    if let Some(value) = m.iterator_hash_reads.get(&hash, &cache_key, false) {
        return Ok((m.resolve(value), None));
    }
    Ok(load_entry(m, hash, key, cache_key, types, false, site))
}

fn load_entry(
    m: &mut Machine, hash: Value, key: &Value, cache_key: Key, types: Types,
    contains: bool, site: Option<(usize, usize)>,
) -> (Value, Option<Action>) {
    let indexed = if contains { None } else { hash_indexed(m, &hash, key) };
    let types = if let Some((indexed, _)) = &indexed {
        *indexed
    } else if contains {
        types
    } else {
        m.iterator_hash_reads.postcondition(&hash, &cache_key)
            .filter(|known| known.subset(types)).unwrap_or(types)
    };
    if !contains && site.and_then(|(pc, dst)| truth_only(m, pc, dst, types)).is_some() {
        // Never cache the boolean. Later users of the value still need a read.
        return (Value::Bool(true), None);
    }
    let mut arena = m.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    let encoding = if contains { None } else { arena.row_column(&hash, key).and_then(|c| c.1) };
    let result = arena.fresh(Expr::HashReadSlot { event, types, encoding, environment_string: false, owned_string: false }, types);
    if let Some(mode) = encoding {
        arena.row_shapes.insert(crate::ids::ExprId(event), crate::host::Scalar::Bytes { utf8: mode == expr::Encoding::Utf8 });
    }
    if !contains {
        let slot = heap_strings::hash_slot(&arena, &hash);
        heap_strings::annotate(&mut arena, &result, slot);
        if let Some((_, regions)) = indexed {
            crate::arrays::objects::tree::Schema::remember_child(&mut arena, &hash, key, &result);
            arena.set_heap_regions(&result, regions);
        } else {
            arena.inherit_heap_regions(&hash, &result);
        }
    }
    let rows = !contains && (types.contains(Types::INSTANCE)
        || arena.heap_regions(&hash).is_some_and(|r| r.is_dictionary() || r.columns().is_some()));
    drop(arena);
    if rows { crate::arrays::objects::live::root(m, &hash, &result); }
    mark_escape(m, &result);
    m.iterator_hash_reads.observe(hash.clone(), cache_key, contains, result.clone());
    (result, Some(Action::Read { event, hash, key: key.clone(), contains }))
}

fn presence(
    m: &mut Machine, hash: &Value, key: &Value, cache_key: &Key,
) -> Result<Value, Action> {
    if let Some(present) = m.iterator_hash_reads.get(hash, cache_key, true).cloned() {
        return Ok(present);
    }
    let mut arena = m.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    let present = arena.fresh(Expr::HashReadSlot {
        event, types: Types::BOOL, encoding: None, environment_string: false, owned_string: false,
    }, Types::BOOL);
    m.iterator_hash_reads.observe(hash.clone(), cache_key.clone(), true, present);
    Err(Action::Read { event, hash: hash.clone(), key: key.clone(), contains: true })
}

fn fetch(
    m: &mut Machine, class: &str, hash: Value, args: &[Value], block: &Value,
    implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    verify(m, class, "fetch", implicit)?;
    crate::collection_fetch::arity(args)?;
    let key = &args[0];
    verify_key(m, key)?;
    let cache_key = Key::new(&m.expressions.borrow(), key);
    let present = match presence(m, &hash, key, &cache_key) {
        Ok(value) => value,
        Err(action) => return Ok(Some(Step::IteratorHash(action))),
    };
    match crate::branch_facts::known(m, &present) {
        None => return Ok(Some(Step::Refine { value: present, nil_test: false })),
        Some(false) => return crate::collection_fetch::absent(m, args, block, destination).map(Some),
        Some(true) => {}
    }
    if let Some(value) = m.iterator_hash_reads.get(&hash, &cache_key, false).cloned() {
        return returning(m, m.resolve(&value), destination);
    }
    let domain = value_domain(&m.expressions.borrow(), &hash);
    finish_read(m, hash, key, cache_key, domain, false, destination).map(Some)
}

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if *block == Value::Nil {
        if let ("[]=" | "store", Value::Local(id), [key @ Value::Dynamic { .. }, Value::Local(item)], Some(stop))
            = (name, receiver, args, &m.source_loop)
        {
            // Suspend only at a store that publishes a fresh record. An
            // earlier membership test must see previous iterations' writes.
            if *id < stop.first_local && *item >= stop.first_local && scalar(key)
                && empty_collector(&m.state, *id)
                && (empty_collector(&m.state, *item) || row_table::candidate(m, *item))
                && !m.state.frozen.contains(id) && m.expressions.borrow().literal_content(key).is_none()
            {
                let input = if row_table::candidate(m, *item) {
                    row_table::demand(m, *id, *item, stop.first_local)?
                } else { crate::source_while::Input::Dictionary(*id) };
                return Err(Failure::NeedLoopInputs(vec![input]));
            }
        }
        discover_iterator_target(m, receiver, name, args)?;
    }
    let Some((class, hash)) = identity(m, receiver) else {
        if let ("[]=" | "store", [key @ Value::Dynamic { .. }, _], Value::Nil) = (name, args, block) {
            let runtime_key = m.expressions.borrow().literal_content(key).is_none();
            if runtime_key && scalar(key) {
                if let (Some(stop), Value::Local(id)) = (&m.source_loop, receiver) {
                    if *id < stop.first_local && (empty_collector(&m.state, *id) || callback_collector(&m.state, *id)) {
                        row_table::index_source(m, *id, &args[1], stop.first_local)?;
                    }
                    if *id < stop.first_local && (empty_collector(&m.state, *id)
                        || callback_collector(&m.state, *id) && scalar(&args[1]))
                    {
                        mutable(m, receiver)?;
                        return Err(Failure::NeedHashPromotion(*id, None));
                    }
                }
            }
            if runtime_key && scalar(key)
                && matches!(receiver, Value::Local(id)
                    if m.iterator_local_start.is_some_and(|first| *id >= first)
                    && m.state.heap.get(id).is_some_and(|object| m.world.runtime_classes.is_nested(&object.class)))
            {
                if let Ok(root) = iterator_root(m) {
                    let owner = m.world.owner(receiver, &m.state)?;
                    verify(m, &owner, name, implicit)?;
                    mutable(m, receiver)?;
                    let mut promotion = Promotion::new(&root);
                    promotion.value(m, receiver)?;
                    let mut step = write(m, receiver, name, args, implicit, destination)?;
                    let Step::IteratorHash(Action::Write { allocations, .. }) = &mut step else {
                        return Err("Params promotion needs an ordered write".into());
                    };
                    promotion.allocations.append(allocations);
                    *allocations = promotion.allocations;
                    return Ok(Some(step));
                }
            }
        }
        return Ok(None);
    };
    if let Some(default) = local_default(m, receiver) {
        match name {
            "default" => {
                verify(m, &class, name, implicit)?;
                return crate::hash_defaults::return_default(m, receiver, args, default, destination);
            }
            "default_proc" if args.is_empty() => {
                verify(m, &class, name, implicit)?;
                if crate::hash_defaults::projected(&default).is_some() {
                    return Err("the projected Hash does not expose its default Proc identity".into());
                }
                let proc = crate::hash_defaults::callback(&default).cloned().unwrap_or(Value::Nil);
                return returning(m, proc, destination);
            }
            "default=" | "default_proc=" =>
                return Err("changing a promoted Hash default needs a shared slot".into()),
            "[]" if m.pure_array_callback => return Err("Hash default requires ordered dispatch".into()),
            "dup" | "merge" | "__merge" | "clone" =>
                return Err("copying this Hash needs its lexical default".into()),
            _ => {}
        }
    }
    if let ("equal?", [other], Value::Nil) = (name, args, block) {
        if let Some((_, right)) = identity(m, other) {
            // Compare the actual promoted Hash objects. Two handles can
            // alias even when the expressions that produced them differ.
            verify(m, &class, name, implicit)?;
            let same = if hash == right {
                Value::Bool(true)
            } else {
                m.expressions.borrow_mut().intern(
                    Expr::SamePointer { left: hash, right }, Types::BOOL)
            };
            return returning(m, same, destination);
        }
    }
    if name == "fetch" {
        return fetch(m, &class, hash, args, block, implicit, destination);
    }
    if let ("detect", [], Value::Block { .. }) = (name, args, block) {
        return detect(m, receiver, &class, block, implicit, destination).map(Some);
    }
    if *block != Value::Nil && name == "delete" {
        let [key] = args else { return Err(Failure::Ruby(Value::error("ArgumentError"))); };
        verify(m, &class, name, implicit)?;
        mutable(m, receiver)?;
        check_frozen(m, &hash, "Hash")?;
        verify_key(m, key)?;
        let cache_key = Key::new(&m.expressions.borrow(), key);
        let present = match presence(m, &hash, key, &cache_key) {
            Ok(value) => value,
            Err(action) => return Ok(Some(Step::IteratorHash(action))),
        };
        return match crate::branch_facts::known(m, &present) {
            Some(true) => write_to(m, receiver, &class, hash, name, args, implicit, destination).map(Some),
            Some(false) => crate::collection_fetch::missing_block(m, key.clone(), block, destination).map(Some),
            None => Ok(Some(Step::Refine { value: present, nil_test: false })),
        };
    }
    if *block != Value::Nil && args.is_empty() && name == "each_pair" {
        verify(m, &class, name, implicit)?;
        let entry = "Hash#each_pair";
        let rid = m.world.snapshot["core_methods"][entry].as_u64()
            .ok_or("canonical Hash#each_pair missing")?;
        return Ok(Some(Step::Call(Call {
            rid,
            receiver: receiver.clone(),
            args: Vec::new(),
            closure: Value::Nil,
            block: block.clone(),
            entry: Some(entry.into()),
            keywords: Vec::new(),
            destination,
        })));
    }
    if *block != Value::Nil && args.is_empty() && matches!(name, "each" | "each_key" | "each_value") {
        verify(m, &class, name, implicit)?;
        if m.iterator_hash_reads.bound(&hash).is_some_and(|keys| keys.is_empty()) {
            return returning(m, receiver.clone(), destination);
        }
        let method = match name {
            "each_key" => "Hash#each_key",
            "each_value" => "Hash#each_value",
            _ => "Hash#each",
        };
        return crate::host_each::analyze_hash(m, hash, block, receiver, method, destination).map(Some);
    }
    if *block != Value::Nil {
        return Err("runtime Hash block operation is not lowered".into());
    }
    if let Some(step) = crate::hash_api::runtime(m, receiver, &class, &hash, name, args, implicit, destination)? {
        return Ok(Some(step));
    }
    if matches!(name, "keys" | "values") {
        return crate::collection_ports::hash_members(m, &class, &hash, name, args, implicit, destination);
    }
    if let ("replace", [source]) = (name, args) {
        verify(m, &class, name, implicit)?;
        if class != "Hash" || m.pure_array_callback || local_default(m, receiver).is_some() {
            return Err("Hash replacement requires an ordered plain Hash".into());
        }
        mutable(m, receiver)?;
        check_frozen(m, &hash, "Hash")?;
        if identity(m, source).is_some_and(|(_, other)| other == hash) {
            return returning(m, receiver.clone(), destination);
        }
        // A plain local source has a known order and does not alias the
        // destination. Copy the entries, never the destination identity.
        let Value::Local(id) = source else { return Err("Hash replacement requires known entries".into()) };
        let origin = &m.state.heap[id];
        if origin.kind != "Hash" || origin.class != "Hash" || origin.default != Value::Nil
            || m.state.runtime_hashes.contains_key(id)
        {
            return Err("Hash replacement needs a plain source with nil default".into());
        }
        let mut entries = origin.pairs.clone();
        // Resolve deferred decimal conversions before clearing the
        // destination. An overflow must leave all aliases unchanged.
        for (_, value) in &mut entries {
            if let std::ops::ControlFlow::Break(step) =
                crate::decimal_integer::exact_values(m, std::slice::from_mut(value))?
            {
                return Ok(Some(step));
            }
        }
        native_write_target(m, &hash)?;
        m.iterator_hash_reads.clear();
        let mut allocations = Vec::new();
        let mut pairs = Vec::with_capacity(entries.len());
        for (key, value) in entries {
            let Action::Write { pair, allocations: extra, current_key: None, .. } =
                store_entry(m, receiver, hash.clone(), &key, &value)? else {
                    return Err("Hash replacement during iteration".into());
                };
            allocations.extend(extra);
            pairs.push(pair);
        }
        returning(m, receiver.clone(), destination)?;
        return Ok(Some(Step::IteratorHash(Action::Merge {
            replace: true, hash, inputs: vec![MergeInput::Pairs(pairs)], allocations,
        })));
    }
    if matches!(name, "merge" | "merge!" | "update") {
        return merge_body(m, receiver, &class, name, args, block, implicit, destination).map(Some);
    }
    if name == "__merge" {
        verify(m, &class, name, implicit)?;
        return merge(m, receiver, args, destination);
    }
    if name == "any?" && args.is_empty() {
        // Enumerable's no-argument form sees one truthy pair per Hash entry.
        // A user method replacing the enumerator or its pair conversion may
        // observe the iteration, so seal the same dispatch before folding it.
        verify(m, &class, name, implicit)?;
        verify(m, &class, "each", false)?;
        verify(m, "Array", "__svalue", false)?;
        let sentinel = m.world.constant("Enumerable", "NONE", false)?
            .ok_or("Enumerable::NONE is missing")?;
        let sentinel = m.world.decode(&sentinel)?;
        let owner = m.world.owner(&sentinel, &m.state)?;
        verify(m, &owner, "equal?", false)?;
        verify(m, "TrueClass", "!", false)?;
    }
    if m.pure_array_callback {
        let value = match (name, args) {
            ("[]" | "key?" | "has_key?" | "include?" | "member?", [key]) => {
                verify(m, &class, name, implicit)?;
                let types = read_type(m, &class, &hash, name, key)?;
                let mut arena = m.expressions.borrow_mut();
                let value = arena.intern(
                    Expr::HashLookup { hash: hash.clone(), key: key.clone(), contains: name != "[]" }, types);
                if name == "[]" {
                    let slot = heap_strings::hash_slot(&arena, &hash);
                    heap_strings::annotate(&mut arena, &value, slot);
                    arena.inherit_heap_regions(&hash, &value);
                }
                drop(arena);
                mark_escape(m, &value);
                Some(value)
            }
            ("size" | "length" | "empty?" | "any?", []) => {
                verify(m, &class, name, implicit)?;
                let (op, types) = if matches!(name, "empty?" | "any?") {
                    (PureOp::Empty, Types::BOOL)
                } else {
                    (PureOp::ByteSize, Types::INT)
                };
                let mut arena = m.expressions.borrow_mut();
                let value = arena.apply(op, vec![hash.clone()], types);
                Some(if name == "any?" { arena.apply(PureOp::Not, vec![value], types) } else { value })
            }
            _ => None,
        };
        if let Some(value) = value {
            return returning(m, value, destination);
        }
    }
    if matches!(
            name,
            "[]" | "key?" | "has_key?" | "include?" | "member?" | "[]=" | "store"
                | "size" | "length" | "empty?" | "any?" | "delete" | "__delete" | "clear"
        )
    {
        return write(m, receiver, name, args, implicit, destination).map(Some);
    }
    verify(m, &class, name, implicit)?;
    let result = match (name, args) {
        ("freeze" | "frozen?", []) => return freeze_send(m, receiver, &hash, name, destination),
        ("default", [] | [_]) => Value::Nil,
        ("to_hash", []) => receiver.clone(),
        ("to_h", []) if class == "Hash" => receiver.clone(),
        ("dup" | "to_h", []) => {
            let (class, ivars) = if name == "dup" {
                for selector in ["initialize_dup", "initialize_copy"] {
                    verify(m, &class, selector, true)?;
                }
                let ivars = receiver.local().ok()
                    .and_then(|id| m.state.heap.get(&id))
                    .map(|object| object.ivars.clone()).unwrap_or_default();
                (class.as_str(), ivars)
            } else {
                ("Hash", Default::default())
            };
            return copy(m, hash, class, ivars, destination).map(Some);
        }
        ("==", [other]) if crate::collection_equality::class_object(m, other) => {
            Value::Bool(crate::collection_equality::non_collection(m, "Hash", other)?)
        }
        ("class", []) => Value::Class(class.into()),
        ("respond_to?", _) => return crate::reflection::respond_to(m, receiver, &class, args, destination).map(Some),
        ("nil?" | "!", []) => Value::Bool(false),
        ("is_a?" | "kind_of?" | "instance_of?", [Value::Class(target)]) => {
            Value::Bool(if name == "instance_of?" {
                &class == target.as_ref()
            } else {
                m.world
                    .ancestors(&class)?
                    .iter()
                    .any(|ancestor| ancestor == target.as_ref())
            })
        }
        _ => return Err(format!("runtime Hash operation needs residual lowering: {name}").into()),
    };
    returning(m, result, destination)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{heap_regions::Regions, world::World};
    use serde_json::json;

    fn lookup_then_test(op: &str, locals: usize) -> Machine {
        let world = World::new(json!({
            "classes": {}, "methods": {}, "objects": [],
            "ireps": [{
                "id": 1, "nlocals": locals, "nregs": 4, "ilen": 4,
                "symbols": ["[]"],
                "instructions": [
                    {"pc": 0, "op": "SEND", "args": [2, 0, 1]},
                    {"pc": 1, "op": op, "args": [2, 1]},
                    {"pc": 2, "op": "RETNIL"},
                    {"pc": 3, "op": "RETURN", "args": [2]}
                ]
            }]
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        m.enter(Call {
            rid: 1, receiver: Value::Nil, args: vec![], closure: Value::Nil,
            block: Value::Nil, entry: None, keywords: vec![], destination: 0,
        }).unwrap();
        m
    }

    #[test]
    fn forwarded_fields_must_come_from_the_same_iteration() {
        let mut m = lookup_then_test("JMPNOT", 2);
        let values = Types::ARRAY.union(Types::OPTIONAL_BYTES);
        let keys = Types::SYMBOL.union(Types::OPTIONAL_BYTES);
        let (_, source) = collection_slot(&mut m, Types::HASH, Some(values));
        let pair = || {
            let mut arena = m.expressions.borrow_mut();
            let id = crate::ids::ExprId(arena.nodes.len() as u32);
            let pair = arena.fresh(Expr::HashPairParameter { values, keys, ascii_keys: None }, Types::ARRAY);
            let key = arena.apply(PureOp::ArrayAt, vec![pair.clone(), Value::int(0)], keys);
            let item = arena.apply(PureOp::ArrayAt, vec![pair, Value::int(1)], values);
            (id, key, item)
        };
        let (id, key, item) = pair();
        let (_, other_key, other_item) = pair();
        m.iterator_hash_source = Some((source.clone(), id));
        assert!(forwarded_partition(&m, &key, &item).is_none());
        let region = Regions::partitioned_collector();
        m.expressions.borrow_mut().set_heap_regions(&source, region.clone());
        assert_eq!(forwarded_partition(&m, &key, &item), Some(region));
        assert!(forwarded_partition(&m, &other_key, &item).is_none());
        assert!(forwarded_partition(&m, &key, &other_item).is_none());
        assert!(forwarded_partition(&m, &key, &Value::Nil).is_none());
    }

    #[test]
    fn a_guard_can_consume_a_joined_type_but_must_not_cache_its_truth_as_the_value() {
        let mut m = lookup_then_test("JMPNOT", 2);
        let (_, hash) = collection_slot(&mut m, Types::HASH, Some(Types::OPTIONAL_BYTES));
        let key = Value::text("flag");
        let literal = crate::native_postconditions::Key::Bytes(b"flag".to_vec());
        m.iterator_hash_reads.install(vec![(hash.clone(), literal.clone(), Types::BYTES)]);
        let cache_key = Key::Literal(literal);
        let read = |m: &mut Machine| finish_read(m, hash.clone(), &key, cache_key.clone(),
            Types::OPTIONAL_BYTES, false, 2).unwrap();
        assert!(matches!(read(&mut m), Step::Continue));
        assert_eq!(m.iterator_hash_reads.get(&hash, &cache_key, false), None);
        assert!(matches!(read(&mut m), Step::IteratorHash(Action::Read { .. })));
    }

    #[test]
    fn lookup_elision_requires_a_known_branch_and_a_dead_temporary_on_that_edge() {
        let m = lookup_then_test("JMPNOT", 2);
        assert!(truth_only(&m, 0, 2, Types::BYTES).is_some());
        assert!(truth_only(&m, 0, 3, Types::BYTES).is_none());
        for domain in [Types(0), Types::BOOL, Types::OPTIONAL_BYTES] {
            assert!(truth_only(&m, 0, 2, domain).is_none());
        }
        assert!(truth_only(&lookup_then_test("JMPNOT", 3), 0, 2, Types::BYTES).is_none());
        // With || the truthy edge returns the actual object.
        assert!(truth_only(&lookup_then_test("JMPIF", 2), 0, 2, Types::BYTES).is_none());
        assert!(truth_only(&lookup_then_test("JMPNIL", 2), 0, 2, Types::BOOL).is_some());
    }

    #[test]
    fn copy_widening_replays_the_allocation_without_widening_its_source() {
        let world = World::new(json!({
            "classes": {},
            "methods": {},
            "objects": [],
            "ireps": [{
                "id": 1,
                "nlocals": 1,
                "nregs": 2,
                "ilen": 1,
                "symbols": [],
                "children": [],
                "pool": [],
                "instructions": [{ "pc": 0, "op": "RETURN", "args": [0] }]
            }]
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        m.enter(Call {
            rid: 1, receiver: Value::Nil, args: vec![], closure: Value::Nil,
            block: Value::Nil, entry: None, keywords: vec![], destination: 0,
        }).unwrap();

        let (_, source) = collection_slot(&mut m, Types::HASH, Some(Types::NIL));
        m.expressions.borrow_mut().set_heap_regions(&source, Regions::shared(Types(0), Types::NIL));
        copy(&mut m, source.clone(), "Hash", Default::default(), 1).unwrap();
        let narrow = m.stack.last().unwrap().registers[1].clone();
        let (_, narrow) = identity(&m, &narrow).unwrap();
        assert_eq!(value_domain(&m.expressions.borrow(), &narrow), Types::NIL);
        assert!(m.expressions.borrow().heap_regions(&narrow).is_some());
        assert_eq!(
            copy_domain_failure(&m, &source, Types::BYTES, "untracked allocation"),
            Failure::Refusal("untracked allocation".into()),
        );
        assert_eq!(
            copy_domain_failure(&m, &narrow, Types::ARRAY, "shared child"),
            Failure::Refusal("shared child".into()),
        );
        let prior = m.native_admission.borrow().clone();
        let Failure::NeedHashCopyDomain(site) = copy_domain_failure(&m, &narrow, Types::BYTES, "cannot widen")
            else { panic!("missing producer demand") };
        assert!(crate::symbolic::join::owns_copy(&m, 0, site));
        let end = m.expressions.borrow().nodes.len();
        assert!(!crate::symbolic::join::owns_copy(&m, end, site));
        let mut deps = crate::load_hints::inputs::Inputs::default();
        let pass = m.native_admission.borrow();
        assert!(crate::symbolic::join::compatible(&pass, &prior, Some(&deps)));
        deps.representations.copies.insert(site);
        assert!(!crate::symbolic::join::compatible(&pass, &prior, Some(&deps)));
        drop(pass);

        m.native_admission.borrow_mut().begin();
        m.stack.last_mut().unwrap().pc = 0;
        copy(&mut m, source.clone(), "Hash", Default::default(), 1).unwrap();
        let wide = m.stack.last().unwrap().registers[1].clone();
        let (_, wide) = identity(&m, &wide).unwrap();
        let arena = m.expressions.borrow();
        assert_eq!(value_domain(&arena, &wide), Types::OPTIONAL_BYTES);
        assert!(arena.heap_regions(&wide).is_none());
        assert_eq!(value_domain(&arena, &source), Types::NIL);
        assert!(arena.heap_regions(&source).is_some());
        assert!(!m.native_admission.borrow().dirty);
    }
}
