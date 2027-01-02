//! Finite layouts for fresh objects appended to a loop-carried Array.
//! A child Array points back to the layout of its parent, not to a copy
//! of all the rows seen so far. Discovery proposes a layout. Every actual
//! store in the ordered pass must then fit it.
use super::*;
use crate::heap_strings::Modes;
use crate::heap_regions::{Partition, Regions};
use crate::runtime_hashes::{self, Allocation, collection_slot};
pub(super) use crate::runtime_hashes::type_with_symbol as scalar;

// A column with a finite set of Symbol values is a useful discriminant
// for Ruby case statements. An unknown producer opens the domain.
pub(super) type SymbolFields = BTreeMap<String, Option<BTreeSet<Rc<str>>>>;

fn merge_symbols(fields: &mut SymbolFields, name: &str, incoming: &Option<BTreeSet<Rc<str>>>) {
    let current = fields.entry(name.to_owned()).or_insert_with(|| Some(BTreeSet::new()));
    let Some(values) = incoming else { *current = None; return };
    if let Some(current) = current { current.extend(values.iter().cloned()); }
}

// A missing lookup returns nil. It cannot introduce another Symbol into
// the column. Track every actual setter destination so that a different
// constructor-only tag can still discriminate the payload.
fn assigned_symbols(m: &Machine, value: &Value) -> Option<BTreeSet<Rc<str>>> {
    assigned_symbols_in(m, &m.state, value)
}

fn assigned_symbols_in(m: &Machine, state: &State, value: &Value) -> Option<BTreeSet<Rc<str>>> {
    fn visit(arena: &expr::Expressions, value: &Value, out: &mut BTreeSet<Rc<str>>,
        seen: &mut BTreeSet<crate::ids::ExprId>,
    ) -> Option<()> {
        match value {
            Value::Nil => {}
            Value::Symbol(key) => { out.insert(key.clone()); }
            Value::Dynamic { id, types } if types.subset(Types::SYMBOL.union(Types::NIL)) => {
                if !seen.insert(*id) { return Some(()); }
                match &arena.nodes[id.0 as usize] {
                    Expr::Snapshot { value, .. } => visit(arena, value, out, seen)?,
                    Expr::Select { yes, no, .. } => {
                        visit(arena, yes, out, seen)?;
                        visit(arena, no, out, seen)?;
                    }
                    Expr::FiniteStringLookup { entries, .. } => {
                        for (_, result) in entries.iter() { visit(arena, result, out, seen)?; }
                    }
                    _ => return None,
                }
            }
            _ => return None,
        }
        Some(())
    }
    if let Value::Dynamic { .. } = value {
        if let Some(names) = crate::branch_facts::interned_names(m, state, value) { return Some(names); }
    }
    let mut result = BTreeSet::new();
    visit(&m.expressions.borrow(), value, &mut result, &mut BTreeSet::new())?;
    Some(result)
}

pub(super) fn changes_symbols(m: &Machine, layout: &Layout, name: &str, value: &Value) -> bool {
    let Some(Some(known)) = layout.symbol_fields.get(name) else { return false };
    match value {
        Value::Nil => false,
        Value::Symbol(symbol) => !known.contains(symbol),
        _ => assigned_symbols(m, value).is_none_or(|keys| !keys.is_subset(known)),
    }
}

pub(crate) fn symbol_test(arena: &expr::Expressions, value: &Value, name: &str) -> Option<bool> {
    let Value::Dynamic { id, types: Types::SYMBOL } = value else { return None; };
    let source = match &arena.nodes[id.0 as usize] {
        Expr::Snapshot { value: Value::Dynamic { id, .. }, .. } => *id,
        _ => *id,
    };
    let Expr::LoadField { row, field, .. } = &arena.nodes[source.0 as usize] else { return None };
    let reference = live::shape(arena, row)?;
    let layout = arena.object_rows.get(&reference.rows)?;
    let FieldKey::Ivar { name: field, .. } = field else { return None };
    let values = layout.symbol_fields.get(field.as_ref())?.as_ref()?;
    if !values.contains(name) { Some(false) } else { (values.len() == 1).then_some(true) }
}

// A payload carries both its possible Ruby types and the encodings of
// its String alternatives. A Symbol or nil adds no String encoding.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Payload {
    types: Types,
    modes: Modes,
}

impl Payload {
    fn new(arena: &expr::Expressions, value: &Value, types: Types) -> Self {
        let modes = if types.contains(Types::BYTES) {
            crate::heap_strings::expression_modes(arena, value, 32)
        } else { Modes::EMPTY };
        Self { types, modes }
    }

    fn include(&mut self, other: Self) {
        self.types = self.types.union(other.types);
        self.modes = self.modes.union(other.modes);
    }

    fn admits(self, arena: &expr::Expressions, value: &Value, types: Types) -> bool {
        types.subset(self.types.union(Types::NIL))
            && (!types.contains(Types::BYTES) || Self::new(arena, value, types).modes.subset(self.modes))
    }
}

// Each literal tag has its own join. None indicates a tag that can
// be assigned independently of its payload.
type Cases = BTreeMap<Rc<str>, Option<BTreeMap<String, Payload>>>;
#[derive(Default, Clone, Debug, PartialEq, Eq)]
pub(super) struct Variants(BTreeMap<String, Cases>);

impl Variants {
    // A shared layout describes every legal future store. Only freshly
    // allocated rows appended in this loop can reach the first consumer.
    // Include all append sites, including paths that terminate early.
    pub(super) fn produced(arena: &expr::Expressions, owner: ExprId, body: &[crate::plan::EachNode]) -> Option<Self> {
        use crate::{plan::EachNode, runtime_hashes::Action};
        let layout = arena.object_rows.get(&owner)?;
        let [object] = layout.objects.as_slice() else { return None };
        if layout.variants.0.is_empty() || !object.fields.iter().any(|(_, field)|
            matches!(field, Field::Column { ty, .. } if mixed(*ty))) { return None; }
        let mut result = Self::default();
        for node in body {
            let EachNode::Hash { action, .. } = node else { continue };
            let Action::PushArray { array, items, allocations } = action.as_ref() else {
                if matches!(action.as_ref(), Action::StoreField { .. } | Action::EditArray { .. }) { return None; }
                continue;
            };
            if !matches!(array, Value::Dynamic { id, .. } if *id == owner) {
                if !crate::array_facts::disjoint(arena, array, &Value::Dynamic { id: owner, types: Types::ARRAY }) {
                    return None;
                }
                continue;
            }
            let mut seen = BTreeSet::new();
            for value in items {
                let Value::Dynamic { id, types: Types::INSTANCE } = value else { return None };
                if !seen.insert(*id) { return None; }
                let (fields, values) = allocations.iter().find_map(|a| match a {
                    Allocation::Instance { event, fields, items } if *event == id.0 => Some((fields, items)),
                    _ => None,
                })?;
                let get = |name: &str| values.get(fields.iter().position(|f| f == &FieldKey::ivar(&object.class, name))?);
                for tag in layout.variants.0.keys() {
                    if !matches!(layout.symbol_fields.get(tag), Some(Some(_))) { continue; }
                    let Value::Symbol(symbol) = get(tag)? else { return None };
                    for (name, field) in &object.fields {
                        if matches!(field, Field::Column { ty, .. } if mixed(*ty)) {
                            let value = get(name)?;
                            result.observe(tag, symbol, name, Payload::new(arena, value, scalar(value)?));
                        }
                    }
                }
            }
        }
        (!result.0.is_empty()).then_some(result)
    }

    fn observe(&mut self, tag: &str, symbol: &Rc<str>, name: &str, ty: Payload) {
        let fields = self.0.entry(tag.into()).or_default().entry(symbol.clone())
            .or_insert_with(|| Some(BTreeMap::new()));
        if let Some(fields) = fields {
            fields.entry(name.into()).and_modify(|t| t.include(ty)).or_insert(ty);
        }
    }

    // A setter can change the tag without replacing the payload. That
    // destination no longer implies anything about the other fields. Tags
    // reached only at construction retain their own payload constraints.
    fn assign(&mut self, tag: &str, symbol: &Rc<str>) -> bool {
        self.0.entry(tag.into()).or_default().insert(symbol.clone(), None) != Some(None)
    }

    fn extend(&mut self, other: &Self) {
        for (tag, variants) in &other.0 {
            for (symbol, fields) in variants {
                if let Some(fields) = fields {
                    for (name, ty) in fields { self.observe(tag, symbol, name, *ty); }
                } else {
                    self.assign(tag, symbol);
                }
            }
        }
    }
}

// Use correlations only for heterogeneous payload columns. A constructor
// or later write must establish the same correlation on every alias.
fn mixed(ty: Types) -> bool {
    ty.contains(Types::ARRAY.union(Types::SYMBOL)) && ty.contains(Types::BYTES)
}

// Only non-null tags without a setter destination survive an arbitrary
// trip around the loop. Other tags need a reaching field observation.
pub(super) fn invariant_tag(layout: &Layout, tag: &str) -> bool {
    let [object] = layout.objects.as_slice() else { return false };
    matches!(layout.symbol_fields.get(tag), Some(Some(_))) && layout.variants.0.get(tag).is_some_and(|cases| cases.values().all(Option::is_some))
        && object.fields.iter().any(|(name, field)| name == tag
            && matches!(field, Field::Column { ty: Types::SYMBOL, .. }))
        && object.fields.iter().any(|(_, field)| matches!(field, Field::Column { ty, .. } if mixed(*ty)))
}

pub(super) fn write_permitted(m: &Machine, row: &Value, layout: &Layout, name: &str, ty: Types, value: &Value) -> bool {
    if ty == Types::NIL { return true; }
    for (tag, cases) in &layout.variants.0 {
        if !matches!(layout.symbol_fields.get(tag), Some(Some(_))) { continue; }
        for (column, field) in &layout.objects[0].fields {
            if !matches!(field, Field::Column { ty, .. } if mixed(*ty)) { continue; }
            let known = m.array_facts.fields.tag(row, &layout.objects[0].class, tag);
            if name == tag && !assigned_symbols(m, value).is_some_and(|keys|
                keys.iter().all(|key| cases.get(key) == Some(&None))) {
                return false;
            }
            if name == column && cases.iter().any(|(symbol, fields)|
                known.is_none_or(|key| key == symbol.as_ref()) && fields.as_ref().is_some_and(|fields|
                    !fields.get(name).is_some_and(|allowed| allowed.admits(&m.expressions.borrow(), value, ty)))) {
                return false;
            }
        }
    }
    true
}

// A successful discriminator test constrains the current payload, even
// when the tag itself dies at a shared case body. Project the constraint
// onto the reaching definition. The join unions the possible types and
// discards definitions absent on any edge. Stores still kill or widen it.
pub(crate) fn guard_fields(m: &mut Machine, test: &Value, truth: bool) {
    let arena = m.expressions.borrow();
    if arena.object_rows.is_empty() { return; }
    let Some((key, symbol, true)) = crate::branch_facts::symbol_guard(&arena, test, truth) else { return };
    let Value::Dynamic { id: source, .. } = key else { return };
    let Some(Expr::LoadField { row, field, .. }) = arena.ordered_result(key) else { return };
    let FieldKey::Ivar { name, .. } = field else { return };
    let Some(shape) = live::shape(&arena, row) else { return };
    if shape.member != 0 { return; }
    let Some(layout) = arena.object_rows.get(&shape.rows) else { return };
    if !matches!(layout.symbol_fields.get(name.as_ref()), Some(Some(_))) { return; }
    if !m.array_facts.fields.current_load(row, field, *source) && !invariant_tag(layout, name) { return; }
    let Some(fields) = layout.variants.0.get(name.as_ref()).and_then(|cases| cases.get(symbol))
        .and_then(Option::as_ref) else { return };
    for (column, field) in &layout.objects[0].fields {
        let Field::Column { key, ty, .. } = field else { continue };
        if !mixed(*ty) { continue; }
        let Some(domain) = fields.get(column) else { continue };
        let storage = if ty.contains(Types::NIL) { domain.types.union(Types::NIL) } else { domain.types };
        let selected = m.array_facts.fields.variants(row)
            .and_then(|v| v.0.get(name.as_ref())?.get(symbol)?.as_ref()?.get(column))
            .map(|p| p.types).filter(|t| t.subset(storage)).unwrap_or(storage);
        if selected.subset(*ty) && (selected != *ty || domain.modes.singleton().is_some()) {
            m.array_facts.fields.constrain_payload(row, key, selected, domain.modes);
        }
    }
}

// A callee can share the physical layout without accepting every
// payload type ever stored in it. Pass only type constraints, never a
// caller's row identity, load expression, or path-local guard.
pub(crate) fn input_fields(m: &Machine, row: &Value, shape: live::Shape, layout: &Layout)
    -> Rc<[(FieldKey, Types)]>
{
    if shape.member != 0 || layout.variants.0.is_empty() { return Rc::from([]); }
    layout.objects[0].fields.iter().filter_map(|(name, field)| {
        let Field::Column { key, ty, .. } = field else { return None };
        if !mixed(*ty) { return None; }
        let guarded = refine_field(m, layout, row, name, *ty);
        let current = m.array_facts.fields.read(shape.rows, row, key, guarded);
        (current != *ty && current.subset(*ty)).then(|| (key.clone(), current))
    }).collect()
}

pub(super) fn refine_field(m: &Machine, layout: &Layout, row: &Value, name: &str, ty: Types) -> Types {
    if !mixed(ty) { return ty; }
    for (tag, cases) in &layout.variants.0 {
        let Some(symbol) = m.array_facts.fields.tag(row, &layout.objects[0].class, tag) else { continue };
        if !matches!(layout.symbol_fields.get(tag), Some(Some(_))) { continue; }
        if let Some(domain) = cases.get(symbol).and_then(Option::as_ref).and_then(|fields| fields.get(name)) {
            return if ty.contains(Types::NIL) { domain.types.union(Types::NIL) } else { domain.types };
        }
    }
    let arena = m.expressions.borrow();
    let mut excluded = BTreeMap::<&str, BTreeSet<&str>>::new();
    for (test, truth) in m.state.assumptions.iter() {
        let Value::Bool(truth) = truth else { continue };
        let Some((key, symbol, result)) = crate::branch_facts::symbol_guard(&arena, test, *truth) else { continue };
        let Value::Dynamic { id, .. } = key else { continue };
        let Some(Expr::LoadField { row: tested, field, .. }) = arena.ordered_result(key) else { continue };
        if !matches!((tested, row), (Value::Dynamic { id: a, .. }, Value::Dynamic { id: b, .. }) if a == b) { continue; }
        let FieldKey::Ivar { name: tag, .. } = field else { continue };
        let tag = tag.as_ref();
        if !matches!(layout.symbol_fields.get(tag), Some(Some(_))) { continue; }
        if !result {
            if invariant_tag(layout, tag) {
                excluded.entry(tag).or_default().insert(symbol.as_ref());
            }
            continue;
        }
        // A guard on a mutable tag is useful only as long as its load
        // reaches this read. A possibly aliased setter kills the proof.
        if !invariant_tag(layout, tag) && !m.array_facts.fields.current_load(row, field, *id) {
            continue;
        }
        if let Some(domain) = layout.variants.0.get(tag).and_then(|v| v.get(symbol))
            .and_then(Option::as_ref).and_then(|f| f.get(name)) {
            return if ty.contains(Types::NIL) { domain.types.union(Types::NIL) } else { domain.types };
        }
    }
    // Several when labels can join before the payload is read. They
    // still share the tests that ruled out all preceding alternatives.
    for (tag, rejected) in excluded {
        let Some(Some(symbols)) = layout.symbol_fields.get(tag) else { continue };
        let cases = &layout.variants.0[tag];
        let domain = symbols.iter().filter(|key| !rejected.contains(key.as_ref()))
            .try_fold(Types(0), |out, key| Some(out.union(cases.get(key)?.as_ref()?.get(name)?.types)));
        if let Some(domain) = domain.filter(|d| d.0 != 0 && d.subset(ty)) {
            return if ty.contains(Types::NIL) { domain.union(Types::NIL) } else { domain };
        }
    }
    ty
}

pub(super) type Collectors = BTreeMap<String, BTreeMap<Vec<u8>, Partition>>;

fn merge_partition(collectors: &mut Collectors, name: &str, key: Vec<u8>, incoming: Partition) -> bool {
    let entries = collectors.entry(name.to_owned()).or_default();
    let old = entries.get(&key).copied();
    let updated = entries.entry(key).and_modify(|p| p.merge(incoming)).or_insert(incoming);
    old != Some(*updated)
}
pub(super) type HashFields = BTreeMap<String, Option<BTreeMap<Vec<u8>, Types>>>;

fn merge_keys(fields: &mut HashFields, name: &str, incoming: &Option<BTreeMap<Vec<u8>, Types>>) {
    let item = fields.entry(name.to_string()).or_insert_with(|| Some(BTreeMap::new()));
    let Some(incoming) = incoming else { *item = None; return };
    if let Some(entries) = item {
        for (k, ty) in incoming {
            // A missing key reads as nil even when all observed values
            // are present. Normalize that fact before comparing layouts.
            entries.entry(k.clone()).or_insert(Types::NIL).0 |= ty.0;
        }
        if entries.len() > crate::heap_regions::INDEX_LIMIT { *item = None; }
    }
}

#[derive(Default, Clone, Debug, PartialEq)]
pub struct Schema {
    // A fresh child list may borrow the schema of the enclosing tree.
    // Its own header must be allocated before entering the repeated block.
    linked: Option<live::Shape>,
    class: Option<String>,
    producers: BTreeSet<(u64, usize)>,
    fields: BTreeMap<String, Types>,
    encodings: BTreeMap<String, Option<Encoding>>,
    variants: Variants,
    array_fields: BTreeMap<String, Types>,
    hash_fields: HashFields,
    string_maps: BTreeSet<String>,
    collectors: Collectors,
    symbol_fields: SymbolFields,
    // An embedded reference names its original pool across analysis
    // retries. Expression IDs from a discarded body are never retained.
    record_fields: BTreeMap<String, u64>,
    invalid: bool,
}

// A suspended store has no successor under the old layout. Other
// pending branches can still contribute constraints for the same array.
// Discard the entire provisional body and recheck it after widening.
#[derive(Default, Debug)]
pub(crate) struct Promotions(Option<(Value, Box<Schema>)>);

// A recursive body can discover a wider caller-owned layout in a nested
// loop. Keep that demand at the owning call boundary while the scheduler
// explores later producers. No intermediate layout is published in the
// arena: a proposed contract only describes the current constructor.
// Every path, including a speculative success, must re-enter the caller
// with the merged demand before any plan can be installed.
#[derive(Default, Clone, Debug)]
pub(crate) struct Discovery(Rc<std::cell::RefCell<Promotions>>);

impl PartialEq for Discovery {
    fn eq(&self, other: &Self) -> bool { Rc::ptr_eq(&self.0, &other.0) }
}
impl Eq for Discovery {}

impl Discovery {
    fn propose(m: &Machine, root: Value, schema: Schema) -> R<()> {
        let scope = if let Some(f) = &m.native_frame {
            f.tree_learning.as_ref().map(|batch| (f.first_expression, batch))
        } else {
            m.source_loop.as_ref().and_then(|s| s.tree_learning.as_ref()).map(|(first, batch)| (*first, batch))
        };
        let Some((first, batch)) = scope else {
            return Err(Failure::NeedTreePromotion(root, Box::new(schema)));
        };
        batch.0.borrow_mut().suspend(first, root, Box::new(schema)).map(|_| ())
    }

    pub(crate) fn pending(&self) -> bool { self.0.borrow().0.is_some() }

    pub(crate) fn finish<T>(&self, result: R<T>) -> R<T> {
        let mut proposals = self.0.take();
        if proposals.0.is_none() { return result; }
        // An unrelated owner's demand will be rediscovered after
        // checking our own. Budget failures always have priority.
        if let Err(Failure::NeedTreePromotion(root, schema)) = result {
            let _ = proposals.suspend(usize::MAX, root, schema);
        } else if matches!(result, Err(Failure::Budget(_))) {
            return result;
        }
        let (root, schema) = proposals.0.unwrap();
        Err(Failure::NeedTreePromotion(root, schema))
    }
}

impl Promotions {
    // Return whether this arm contributed a new requirement. Repeating
    // the same requirement is a natural boundary for the speculative
    // walk. Replaying checks every arm against the combined contract.
    pub(crate) fn suspend(&mut self, first: usize, array: Value, schema: Box<Schema>) -> R<bool> {
        if !matches!(array, Value::Dynamic { id, types: Types::ARRAY } if (id.0 as usize) < first)
            || schema.invalid || schema.linked()
        {
            return Err(Failure::NeedTreePromotion(array, schema));
        }
        if let Some((owner, prior)) = &mut self.0 {
            if owner != &array { return Err(Failure::NeedTreePromotion(array, schema)); }
            let layout = schema.into_contract()?;
            let mut merged = prior.clone();
            merged.include(&layout)?;
            if *prior == merged { return Ok(false); }
            *prior = merged;
        } else {
            self.0 = Some((array, schema));
        }
        Ok(true)
    }

    pub(crate) fn finish(self, result: R<()>) -> R<()> {
        match self.0 {
            Some((array, schema)) if !matches!(result, Err(Failure::Budget(_))) =>
                Err(Failure::NeedTreePromotion(array, schema)),
            _ => result,
        }
    }
}

impl Schema {
    pub(crate) fn observe(&mut self, m: &Machine, state: &State, first: u64, item: &Value) {
        let mut todo = vec![item];
        let mut seen = BTreeSet::new();
        while let Some(item) = todo.pop() {
            let Value::Local(id) = item else { self.invalid = true; break };
            if !seen.insert(*id) { continue; }
            let Some(node) = state.heap.get(id) else { self.invalid = true; break };
            let first_object = self.class.is_none();
            if *id < first || node.kind != "Instance" || !node.site.is_empty()
                || state.frozen.contains(id) || self.class.get_or_insert_with(|| node.class.clone()) != &node.class
            {
                self.invalid = true;
                break;
            }
            // A Ruby reader sees nil for a field missing from this
            // constructor. The logical union can grow in either order.
            for (name, ty) in &mut self.fields {
                if !node.ivars.contains_key(name) { *ty = ty.union(Types::NIL); }
            }
            for (name, raw) in &node.ivars {
                let value = state.resolve_alias(raw);
                let ty = match value {
                    Value::Local(child) => match state.heap.get(child) {
                        Some(o) if o.kind == "Array" => {
                            for item in &o.data {
                                let item = state.resolve_alias(item);
                                let kind = if matches!(item, Value::Local(_)) {
                                    todo.push(item);
                                    Types::INSTANCE
                                } else if scalar(item).is_some_and(|ty| ty.subset(Types::OPTIONAL_BYTES)) {
                                    Types::OPTIONAL_BYTES
                                } else {
                                    self.invalid = true;
                                    return;
                                };
                                if self.array_fields.insert(name.clone(), kind).is_some_and(|prior| prior != kind) {
                                    self.invalid = true;
                                    return;
                                }
                            }
                            Types::ARRAY
                        }
                        Some(o) if o.kind == "Hash" => {
                            // The inner iterator may have established a key
                            // partition on a child Hash during discovery.
                            // Recheck it on every constructor and later store.
                            for (key, raw) in &o.pairs {
                                let child = match state.resolve_alias(raw) {
                                    Value::Local(id) => match state.runtime_hashes.get(id) {
                                        Some(hash) => hash,
                                        None => continue,
                                    },
                                    value if scalar(value).is_some_and(|t| t.contains(Types::HASH)) => value,
                                    _ => continue,
                                };
                                let arena = m.expressions.borrow();
                                if let Some(partition) = arena.heap_regions(child).and_then(Regions::partition) {
                                    if let Some(key) = runtime_hashes::indexed_key(&arena, key) {
                                        merge_partition(&mut self.collectors, name, key, partition);
                                    }
                                }
                            }
                            let entries = o.pairs.iter().map(|(key, val)| Some((
                                runtime_hashes::indexed_key(&m.expressions.borrow(), key)?,
                                match state.resolve_alias(val) {
                                    Value::Local(child) if state.heap.get(child)?.kind == "Hash" => Types::HASH,
                                    Value::Local(child) if state.heap.get(child)?.kind == "Array" => Types::ARRAY,
                                    value => scalar(value)?,
                                },
                            ))).collect::<Option<BTreeMap<_, _>>>();
                            merge_keys(&mut self.hash_fields, name, &entries);
                            if let Some(hash) = state.runtime_hashes.get(child) {
                                let arena = m.expressions.borrow();
                                if iterator_string_map(&arena, hash) { self.string_maps.insert(name.clone()); }
                                let actual = arena.heap_regions(hash).and_then(Regions::indexed_types);
                                merge_keys(&mut self.hash_fields, name, &actual);
                            }
                            Types::HASH
                        }
                        _ => { self.invalid = true; return; }
                    },
                    _ => match scalar(value) {
                        Some(ty) => ty,
                        None => { self.invalid = true; return; }
                    },
                };
                for (tag, key) in &node.ivars {
                    if let Value::Symbol(symbol) = state.resolve_alias(key) {
                        self.variants.observe(tag, symbol, name, Payload::new(&m.expressions.borrow(), value, ty));
                    }
                }
                if ty.contains(Types::INSTANCE) {
                    if let Some(owner) = record_owner(m, value) {
                        if self.record_fields.insert(name.clone(), owner).is_some_and(|old| old != owner) {
                            self.invalid = true;
                        }
                    }
                }
                if ty.contains(Types::SYMBOL) {
                    let values = assigned_symbols_in(m, state, value);
                    // A non-literal constructor tag has no corresponding
                    // per-tag payload proof. Disable only its destinations.
                    if !matches!(value, Value::Symbol(_)) {
                        for symbol in values.iter().flatten() {
                            self.variants.assign(name, symbol);
                        }
                    }
                    merge_symbols(&mut self.symbol_fields, name, &values);
                }
                if ty.contains(Types::BYTES) {
                    let mode = m.expressions.borrow().encoding(value);
                    self.encodings.entry(name.clone()).and_modify(|prior| {
                        if *prior != mode { *prior = None; }
                    }).or_insert(mode);
                }
                self.fields.entry(name.clone()).and_modify(|t| *t = t.union(ty))
                    .or_insert(if first_object { ty } else { ty.union(Types::NIL) });
            }
        }
    }

    pub(crate) fn linked(&self) -> bool { self.linked.is_some() }

    // A method operating on a node can call itself on an unattached
    // temporary of the same class. Only share the child layout. The
    // temporary itself can have a distinct tag and other field values.
    pub(crate) fn local_children(m: &Machine, receiver: &Value, arg: &Value) -> Option<(String, u64, live::Shape)> {
        let node = m.state.object(arg).ok()?;
        if node.kind != "Instance" || !node.site.is_empty() { return None; }
        let arena = m.expressions.borrow();
        let mut result = None;
        let roots = m.native_frame.iter().flat_map(|f| &f.arguments);
        // The outermost method may itself still be inline. Look through
        // its receiver to find the loop-carried child list in that case.
        let fields = &m.state.object(receiver).ok()?.ivars;
        let children = fields.values().filter_map(|v| m.state.object(v).ok())
            .filter(|o| o.kind == "Instance" && o.class == node.class)
            .flat_map(|o| o.ivars.values()).filter_map(|v| m.state.runtime_arrays.get(&v.local().ok()?));
        for root in roots.chain(fields.values()).chain(children) {
            // Only a node or its child list anchors a recursive descent.
            // An independent index may refer to the same class, but its
            // values can also have a wider or still unknown layout.
            let Value::Dynamic { id, types: Types::INSTANCE | Types::ARRAY } = root else { continue };
            let Some(shape) = arena.instance_refs.get(id).copied() else { continue };
            let layout = arena.object_rows.get(&shape.rows)?;
            if shape.collector(&arena).is_none() ||
                layout.objects.get(shape.member)?.class != node.class { continue; }
            for (field, column) in &layout.objects[shape.member].fields {
                if !matches!(column, Field::Column { ty, .. } if *ty == Types::ARRAY)
                    || layout.array_fields.get(field).is_some_and(|kind| *kind != Types::INSTANCE) { continue; }
                let Some(Value::Local(id)) = node.ivars.get(field) else { continue };
                let array = m.state.heap.get(id)?;
                if array.class != "Array" || array.kind != "Array" || !array.ivars.is_empty() ||
                    !array.data.is_empty() || !array.site.is_empty() || m.state.frozen.contains(id) ||
                    m.state.escaped_arrays.contains(id) { continue; }
                let next = (field.clone(), *id, shape);
                if result.as_ref().is_some_and(|previous| *previous != next) { return None; }
                result = Some(next);
            }
        }
        result
    }

    pub(crate) fn same_layout(shape: live::Shape) -> Self {
        Self { linked: Some(shape), ..Self::default() }
    }

    // A recursive descent can construct a detached sibling and attach
    // its children later. Infer the schema only from nodes actually
    // appended to an enclosing receiver field.
    fn temporary_sibling(m: &Machine, call: &Call, array: u64, item: &Value) -> bool {
        let Ok(node) = m.state.object(item) else { return false };
        let Ok(receiver) = m.state.object(&call.receiver) else { return false };
        receiver.ivars.values().filter_map(|v| m.state.object(v).ok()).any(|parent| {
            parent.class == node.class && parent.ivars.iter().any(|(name, field)| {
                field == &Value::Local(array) && call.args.iter().filter_map(|arg| m.state.object(arg).ok())
                    .any(|temp| temp.class == node.class && temp.ivars.get(name)
                        .and_then(|v| m.state.object(v).ok()).is_some_and(|o| o.kind == "Array" && o.data.is_empty()))
            })
        })
    }

    pub(crate) fn retained_argument(m: &Machine, arg: &Value) -> bool {
        m.stack.iter().any(|frame| m.register_liveness(frame).is_some_and(|live| {
            frame.registers.iter().enumerate().any(|(i, v)| v == arg &&
                (live.captured.bit(i as u64) || (i < frame.record.nlocals
                    && live.after.get(frame.pc).is_some_and(|after| after.bit(i as u64)))))
        }))
    }

    pub(crate) fn recursive_input(m: &Machine, call: &Call) -> Option<Failure> {
        let first = if m.stack.iter().any(|frame| frame.record.id == call.rid && frame.receiver == call.receiver) {
            m.source_loop.as_ref()?.first_local
        } else {
            let first = m.suspended_loop?;
            if !m.suspended_methods.iter().any(|(rid, owner)| *rid == call.rid
                && m.world.owner(&call.receiver, &m.state).as_ref() == Ok(owner)) { return None; }
            first
        };
        if !call.args.iter().any(|a| matches!(a, Value::Local(id) if *id >= first)) { return None; }
        for (id, array) in m.state.heap.iter() {
            if *id >= first || array.kind != "Array" || array.class != "Array"
                || m.state.runtime_arrays.contains_key(id) || !array.ivars.is_empty()
                || m.state.frozen.contains(id) || m.state.escaped_arrays.contains(id)
                || !array.data.iter().any(|v| call.args.contains(v)
                    || Self::temporary_sibling(m, call, *id, v))
            { continue; }
            let mut schema = Self::default();
            for item in &array.data { schema.observe(m, &m.state, 0, item); }
            if !schema.invalid {
                return Some(Failure::NeedTreePromotion(Value::Local(*id), Box::new(schema)));
            }
        }
        // A recursive call can precede publication of its result. When
        // both instances have a single corresponding empty child list,
        // try that constructor as an initial contract. Every actual push
        // and every retained alias must still pass the ordinary checks.
        let parent = m.state.object(&call.receiver).ok()?;
        let candidate = |id: &u64| {
            m.state.heap.get(id).is_some_and(|o| o.kind == "Array" && o.class == "Array"
                && o.ivars.is_empty() && o.data.is_empty() && o.site.is_empty())
                && !m.state.runtime_arrays.contains_key(id) && !m.state.escaped_arrays.contains(id)
                && !m.state.frozen.contains(id)
        };
        for arg in &call.args {
            if !matches!(arg, Value::Local(id) if *id >= first) || !Self::retained_argument(m, arg) { continue; }
            let Ok(node) = m.state.object(arg) else { continue };
            if node.kind != "Instance" { continue; }
            let mut owner = None;
            for outer in parent.ivars.values().filter_map(|v| m.state.object(v).ok()).filter(|o| o.class == node.class) {
                for (name, value) in &outer.ivars {
                    let Value::Local(id) = value else { continue };
                    if *id >= first || !candidate(id)
                        || !matches!(node.ivars.get(name), Some(Value::Local(child)) if *child >= first && candidate(child))
                    { continue; }
                    if owner.replace(*id).is_some_and(|prior| prior != *id) { return None; }
                }
            }
            if let Some(id) = owner {
                let mut schema = Self::default();
                schema.observe(m, &m.state, first, arg);
                if !schema.invalid { return Some(Failure::NeedTreePromotion(Value::Local(id), Box::new(schema))); }
            }
        }
        None
    }

    fn compatible(&self, layout: &Layout) -> bool {
        let [node] = layout.objects.as_slice() else { return false };
        !node.frozen && self.class.as_ref() == Some(&node.class)
            && node.fields.iter().all(|(_, field)| matches!(field, Field::Column { key: FieldKey::Ivar { .. }, .. }))
    }

    // Join field domains at an actual publication edge. The caller owns
    // the fixed point. An independently inferred child must satisfy the
    // same read/write contract before either side can mutate the graph.
    fn include(&mut self, layout: &Layout) -> R<bool> {
        if !self.compatible(layout) { return Err("incompatible logical fields in object collection".into()); }
        let mut changed = false;
        self.producers.extend(&layout.producers);
        changed |= self.producers != layout.producers;
        for (name, ty) in &mut self.fields {
            if !layout.objects[0].fields.iter().any(|(key, _)| name == key) {
                *ty = ty.union(Types::NIL);
                changed = true;
            }
        }
        for (name, column) in &layout.objects[0].fields {
            let Field::Column { ty, encoding, .. } = column else { unreachable!() };
            let actual = self.fields.entry(name.clone()).or_insert(Types::NIL);
            *actual = actual.union(*ty);
            if actual.contains(Types::ARRAY) && actual.contains(Types::HASH) {
                return Err("incompatible collector field collections".into());
            }
            changed |= *actual != *ty;
            if ty.contains(Types::BYTES) {
                let mode = self.encodings.entry(name.clone()).or_insert(*encoding);
                if *mode != *encoding { *mode = None; }
                changed |= *mode != *encoding;
            }
        }
        self.variants.extend(&layout.variants);
        changed |= self.variants != layout.variants;
        for (name, kind) in &layout.array_fields {
            if self.array_fields.insert(name.clone(), *kind).is_some_and(|prior| prior != *kind) {
                return Err("collector mixes instance and String arrays in one field".into());
            }
        }
        changed |= self.array_fields != layout.array_fields;
        for (name, entries) in &layout.hash_fields { merge_keys(&mut self.hash_fields, name, entries); }
        changed |= self.hash_fields != layout.hash_fields;
        self.string_maps.extend(layout.string_maps.iter().cloned());
        changed |= self.string_maps != layout.string_maps;
        for (name, keys) in &layout.collectors {
            for (key, partition) in keys { merge_partition(&mut self.collectors, name, key.clone(), *partition); }
        }
        changed |= self.collectors != layout.collectors;
        for (name, values) in &layout.symbol_fields { merge_symbols(&mut self.symbol_fields, name, values); }
        changed |= self.symbol_fields != layout.symbol_fields;
        for (name, &owner) in &layout.record_fields {
            if self.record_fields.insert(name.clone(), owner).is_some_and(|old| old != owner) {
                return Err("incompatible record sources in object field".into());
            }
        }
        changed |= self.record_fields != layout.record_fields;
        Ok(changed)
    }

    pub(crate) fn for_store(m: &Machine, item: &Value, first: u64) -> R<Self> {
        let arena = m.expressions.borrow();
        if let Some(reference) = live::shape(&arena, item) {
            return Self::from_layout(arena.object_rows.get(&reference.rows).ok_or("missing row contract")?);
        }
        drop(arena);
        let mut schema = Self::default();
        schema.observe(m, &m.state, first, item);
        Ok(schema)
    }

    fn from_layout(layout: &Layout) -> R<Self> {
        let [object] = layout.objects.as_slice() else { return Err("collector needs one object root".into()) };
        let mut proposal = Self { class: Some(object.class.clone()), ..Self::default() };
        for (name, _) in &object.fields { proposal.fields.insert(name.clone(), Types(0)); }
        proposal.include(layout)?;
        Ok(proposal)
    }

    // An inner loop can publish an array that was empty in its caller.
    // Request the header at the owner's entry and check the complete body
    // again. An existing alias or a changed binding is not a fresh header.
    pub(crate) fn promoted_input(m: &Machine, entry: &State, exit: &State, first: ExprId) -> Option<Failure> {
        let arena = m.expressions.borrow();
        for (id, array) in &exit.runtime_arrays {
            let Value::Dynamic { id: rows, types: Types::ARRAY } = array else { continue };
            if *rows < first || entry.runtime_arrays.contains_key(id) || entry.frozen.contains(id)
                || entry.escaped_arrays.contains(id) || entry.heap.get(id).is_none_or(|a|
                    a.kind != "Array" || a.class != "Array" || a.default != Value::Nil
                        || !a.data.is_empty() || !a.ivars.is_empty() || !a.site.is_empty())
            { continue; }
            let Some(Expr::CollectionSlot { event, values: Some(items) }) = arena.nodes.get(rows.0 as usize) else { continue };
            if *event != rows.0 { continue; }
            if items.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL)) {
                return Some(Failure::NeedArrayPromotion(*id, Types(15)));
            }
            if *items != Types::INSTANCE { continue; }
            let Some(layout) = arena.object_rows.get(rows) else { continue };
            let proposal = Self::from_layout(layout).ok()?;
            return Some(Failure::NeedTreePromotion(Value::Local(*id), Box::new(proposal)));
        }
        None
    }

    // Only the read contract changes when two producers reach the same
    // consumer. Both retain their original identities and named ivar slots.
    pub(crate) fn bind_join(arena: &mut expr::Expressions, array: &Value, rows: &[live::Shape]) -> R<()> {
        let Some((&first, others)) = rows.split_first() else { return Ok(()); };
        if others.iter().all(|shape| *shape == first) {
            live::bind(arena, array, first);
            return Ok(());
        }
        if rows.iter().any(|shape| shape.member != 0) {
            return Err("array elements use incompatible graph members".into());
        }
        let mut schema = Self::from_layout(arena.object_rows.get(&first.rows).ok_or("missing array element contract")?)?;
        for shape in others {
            let layout = arena.object_rows.get(&shape.rows).ok_or("missing array element contract")?;
            // A late join cannot add storage to producers that have already
            // been lowered. Every possible read must name an existing field.
            if !layout.objects.first().is_some_and(|object| object.fields.len() == schema.fields.len()
                && object.fields.iter().all(|(name, _)| schema.fields.contains_key(name))) {
                return Err("array elements need matching named fields".into());
            }
            schema.include(layout)?;
        }
        let Value::Dynamic { id, .. } = array else { unreachable!() };
        arena.object_rows.insert(*id, schema.into_contract()?);
        live::bind(arena, array, live::Shape { rows: *id, member: 0 });
        Ok(())
    }

    pub(crate) fn connect(m: &Machine, parent: live::Shape, child: live::Shape) -> R<()> {
        if parent == child { return Ok(()); }
        let arena = m.expressions.borrow();
        let from = arena.object_rows.get(&child.rows).ok_or("unknown child schema")?;
        let to = arena.object_rows.get(&parent.rows).ok_or("unknown parent schema")?;
        if parent.member != 0 || child.member != 0 || from.objects.len() != 1 {
            return Err("collector needs a single object root".into());
        }
        // Provenance schedules rechecks, but does not participate in
        // the contract for an alias with already identical domains.
        if from.same_contract(to) { return Ok(()); }
        let mut proposal = Self::from_layout(from)?;
        if proposal.include(to)? {
            let root = parent.collector(&arena).ok_or("missing parent collector")?;
            return Discovery::propose(m, root, proposal);
        }
        // An alias is writable in both directions. If the destination
        // already covers the source, widen the source's owner as well.
        // A non-replayable row still needs an identical contract.
        let mut source = Self::from_layout(to)?;
        if source.include(from)? {
            if let Some(root) = child.collector(&arena) {
                return Discovery::propose(m, root, source);
            }
        }
        Err("child and parent have different write contracts".into())
    }

    // The first recursive call can suspend discovery before all the other
    // constructor paths have reached their stores. Grow only the affected
    // columns, then recheck the entire loop, including earlier reads.
    fn broaden(m: &Machine, reference: live::Shape, node: &Value, first: u64, object: &Object) -> R<Option<Rc<Layout>>> {
        // The Local id of the root belongs to the caller and may not
        // exist here. Revisit the producer before widening its schema.
        let mut next = Self::default();
        next.observe(m, &m.state, first, node);
        if next.invalid || next.class.as_ref() != Some(&object.class) { return Ok(None); }
        let layout = m.expressions.borrow().object_rows[&reference.rows].clone();
        if !next.include(&layout)? { return Ok(None); }
        // An exact tuple restored from a saved Hash can also use this
        // layout. Only widening needs an owning loop to replay.
        let root = reference.collector(&m.expressions.borrow()).ok_or("missing instance collector")?;
        Discovery::propose(m, root, next.clone())?;
        Ok(Some(next.into_contract()?))
    }

    fn record_field(arena: &expr::Expressions, mut id: ExprId) -> Option<(live::Shape, &str)> {
        loop {
            match &arena.nodes[id.0 as usize] {
                Expr::Snapshot { value: Value::Dynamic { id: source, .. }, .. } => id = *source,
                Expr::LoadField { row, field: FieldKey::Ivar { name, .. }, .. } => {
                    let shape = live::shape(arena, row)?;
                    let layout = arena.object_rows.get(&shape.rows)?;
                    if shape.member != 0 || layout.objects.len() != 1 || layout.string_maps.contains(name.as_ref()) {
                        return None;
                    }
                    let entries = layout.hash_fields.get(name.as_ref())?.as_ref()?;
                    return (entries.is_empty() || indexed(entries)).then_some((shape, name.as_ref()));
                }
                _ => return None,
            }
        }
    }

    // Keep the producer of an indexed child on both arms of a lazy
    // initialization. It only authorizes asking for another layout.
    pub(crate) fn remember_child(arena: &mut expr::Expressions, hash: &Value, key: &Value, child: &Value) {
        let (Value::Dynamic { id: parent, .. }, Value::Dynamic { id, types }) = (hash, child) else { return };
        if !types.contains(Types::HASH) || Self::record_field(arena, *parent).is_none() { return; }
        let Some(key) = runtime_hashes::indexed_key(arena, key) else { return };
        arena.record_children.insert(*id, (*parent, key));
    }

    // A scalar array stored directly under a record key has its own
    // element bounds. Ask the owner to replay all reads and writes
    // before publishing the header, including reads through aliases.
    pub(crate) fn request_record_array(m: &Machine, hash: &Value, key: &Value, partition: Partition) -> R<()> {
        let arena = m.expressions.borrow();
        let Some(key) = runtime_hashes::indexed_key(&arena, key) else { return Ok(()) };
        let Value::Dynamic { id, .. } = hash else { return Ok(()) };
        let Some((shape, name)) = Self::record_field(&arena, *id)
            .or_else(|| m.array_facts.fields.assigned_hash(&arena, *id)) else { return Ok(()) };
        let layout = &arena.object_rows[&shape.rows];
        let Some(Some(entries)) = layout.hash_fields.get(name) else { return Ok(()) };
        if entries.get(&key).is_some_and(|ty| ty.contains(Types::HASH)) { return Ok(()); }
        let Some(root) = shape.collector(&arena) else { return Ok(()) };
        let mut next = Self::from_layout(layout)?;
        if merge_partition(&mut next.collectors, name, key.clone(), partition) {
            merge_keys(&mut next.hash_fields, name, &Some(BTreeMap::from([(key, Types::ARRAY)])));
            return Err(Failure::NeedTreePromotion(root, Box::new(next)));
        }
        Ok(())
    }

    pub(crate) fn request_partition(m: &Machine, hash: &Value, partition: Partition) -> R<()> {
        let arena = m.expressions.borrow();
        let mut source = hash;
        while let Value::Dynamic { id, .. } = source {
            if let Some((parent, key)) = arena.record_children.get(id) {
                let Some((shape, name)) = Self::record_field(&arena, *parent) else { break };
                let Some(root) = shape.collector(&arena) else { break };
                let mut next = Self::from_layout(&arena.object_rows[&shape.rows])?;
                if merge_partition(&mut next.collectors, name, key.clone(), partition) {
                    return Err(Failure::NeedTreePromotion(root, Box::new(next)));
                }
                break;
            }
            let Expr::Snapshot { value, .. } = &arena.nodes[id.0 as usize] else { break };
            source = value;
        }
        Ok(())
    }

    // A reference to a record can outlive the constructor that supplied
    // its first keys. Replay the owning allocation with the new key and
    // value domain, just as for an ivar first written through a row.
    pub(crate) fn include_record_store(m: &Machine, hash: &Value, key: &Value, incoming: Types) -> R<bool> {
        if incoming != Types::HASH && !incoming.subset(hash_domain()) { return Ok(false); }
        let arena = m.expressions.borrow();
        let Some(key) = runtime_hashes::indexed_key(&arena, key) else { return Ok(false) };
        let Value::Dynamic { id, .. } = hash else { return Ok(false) };
        let Some((shape, name)) = Self::record_field(&arena, *id)
            .or_else(|| m.array_facts.fields.assigned_hash(&arena, *id)) else { return Ok(false) };
        let layout = &arena.object_rows[&shape.rows];
        let Some(Some(entries)) = layout.hash_fields.get(name) else { return Ok(false) };
        if entries.get(&key).is_some_and(|ty| incoming.subset(*ty)) { return Ok(false); }
        let mut next = Self::from_layout(layout)?;
        merge_keys(&mut next.hash_fields, name, &Some(BTreeMap::from([(key, incoming)])));
        let Some(root) = shape.collector(&arena) else { return Ok(false) };
        // Continue only in a disposable discovery body. Every
        // successor is discarded and checked again under the
        // combined contract, including reads after this store.
        Discovery::propose(m, root, next)?;
        Ok(true)
    }

    // In a disposable body, follow the first assignment into the child
    // so its required value layout can reach the same producer in one pass.
    pub(crate) fn discover_dictionary(m: &Machine, hash: &Value, key: &Value) -> R<Option<Regions>> {
        Ok(Self::include_record_store(m, hash, key, Types::HASH)?.then(||
            Regions::decoded_tree(hash_domain(), Types::SYMBOL.union(Types::BYTES))))
    }

    // The first pass observes loop exits. An intermediate assignment may
    // require a larger storage domain even if a later store overwrites it.
    pub(super) fn include_write(m: &Machine, row: &Value, reference: live::Shape, layout: &Layout,
        name: &str, incoming: Types, value: &Value, element: Option<Types>,
    ) -> R<()> {
        if reference.member != 0
            || reference.collector(&m.expressions.borrow()).is_none()
        { return Ok(()); }
        let object = &layout.objects[0];
        let mut next = Self {
            class: Some(object.class.clone()), variants: layout.variants.clone(),
            producers: layout.producers.clone(),
            array_fields: layout.array_fields.clone(), hash_fields: layout.hash_fields.clone(), string_maps: layout.string_maps.clone(),
            collectors: layout.collectors.clone(), symbol_fields: layout.symbol_fields.clone(),
            record_fields: layout.record_fields.clone(),
            ..Self::default()
        };
        for (key, field) in &object.fields {
            let Field::Column { ty, encoding, .. } = field else { return Ok(()) };
            next.fields.insert(key.clone(), *ty);
            if ty.contains(Types::BYTES) { next.encodings.insert(key.clone(), *encoding); }
        }
        let new_field = !next.fields.contains_key(name);
        let ty = next.fields.entry(name.to_owned()).or_insert(Types::NIL);
        if ty.contains(Types::HASH) { return Ok(()); }
        let mut changed = new_field || !incoming.subset(*ty);
        if let Some(domain @ Some(_)) = next.symbol_fields.get_mut(name) {
            if let Some(keys) = assigned_symbols(m, value) {
                for symbol in keys {
                    changed |= domain.as_mut().unwrap().insert(symbol.clone());
                    changed |= next.variants.assign(name, &symbol);
                }
            } else {
                *domain = None;
                changed = true;
            }
        }
        if incoming.contains(Types::BYTES) {
            let observed = m.expressions.borrow().encoding(value);
            let prior = next.encodings.entry(name.to_owned()).or_insert(observed);
            if prior.is_some() && *prior != observed {
                *prior = None;
                changed = true;
            }
        }
        *ty = ty.union(incoming);
        if incoming == Types::HASH { next.hash_fields.entry(name.to_owned()).or_insert_with(|| Some(BTreeMap::new())); }
        if let Some(items) = element {
            match next.array_fields.insert(name.to_owned(), items) {
                Some(prior) if prior != items => return Err("collector changes array element layout".into()),
                None => changed = true,
                _ => {}
            }
        }
        if mixed(*ty) {
            for (tag, variants) in &mut next.variants.0 {
                let known = m.array_facts.fields.tag(row, &object.class, tag);
                for (symbol, fields) in variants {
                    if known.is_some_and(|key| key != symbol.as_ref()) { continue; }
                    let Some(fields) = fields else { continue };
                    let column = fields.entry(name.to_owned()).or_insert(Payload { types: Types::NIL, modes: Modes::EMPTY });
                    let previous = *column;
                    column.include(Payload::new(&m.expressions.borrow(), value, incoming));
                    changed |= *column != previous;
                }
            }
        }
        if changed {
            let array = reference.collector(&m.expressions.borrow()).ok_or("missing field collector")?;
            return Err(Failure::NeedTreePromotion(array, Box::new(next)));
        }
        Ok(())
    }

    pub(crate) fn install(mut self, m: &Machine, array: &Value) -> R<()> {
        if let Some(shape) = self.linked {
            if !m.expressions.borrow().object_rows.contains_key(&shape.rows) {
                return Err("enclosing tree layout is no longer available".into());
            }
            live::bind(&mut m.expressions.borrow_mut(), array, shape);
            return Ok(());
        }
        if self.invalid { return Err(format!("collector requires a uniform fresh instance layout for {:?}", self.class).into()); }
        // A previously published child array can be produced by a fresh
        // invocation of the inner loop on every outer iteration. Carry
        // logical constraints by producer, never by a transient ExprId.
        if let Some(frame) = m.stack.last() {
            let site = (frame.record.id, frame.pc);
            self.producers.insert(site);
            for layout in enclosing_contracts(m) {
                if layout.producers.contains(&site) && self.compatible(&layout) {
                    self.include(&layout)?;
                }
            }
        }
        let layout = self.into_contract()?;
        let Value::Dynamic { id, .. } = array else { unreachable!() };
        let mut arena = m.expressions.borrow_mut();
        arena.object_rows.insert(*id, layout);
        live::bind(&mut arena, array, live::Shape { rows: *id, member: 0 });
        Ok(())
    }

    pub(crate) fn into_contract(self) -> R<Rc<Layout>> {
        if self.invalid || self.linked.is_some() { return Err("incomplete instance contract".into()); }
        let class = self.class.ok_or("missing collector class")?;
        let fields = self.fields.into_iter().map(|(name, ty)| {
            // A later consumer may clear a staged payload after visiting
            // its row. Keep nil in the write contract even if no producer
            // exits with nil. Reaching definitions describe the actual
            // value before the clear, including on early exits.
            let ty = if mixed(ty) && ty.contains(Types::ARRAY) { ty.union(Types::NIL) } else { ty };
            let key = FieldKey::ivar(&class, &name);
            let encoding = self.encodings.get(&name).copied().flatten();
            (name, Field::Column { key, source: None, ty, encoding, bound: None })
        }).collect();
        let layout = Layout { producers: self.producers, objects: vec![Object { class, frozen: false, fields }], column: None, variants: self.variants, array_fields: self.array_fields, hash_fields: self.hash_fields, string_maps: self.string_maps, collectors: self.collectors, symbol_fields: self.symbol_fields, record_fields: self.record_fields };
        Ok(Rc::new(layout))
    }
}

// Arithmetic on a mutable integer column uses the full runtime domain.
// Check every constructor and subsequent write, including cache misses.
pub(super) fn check_integer(m: &Machine, reference: live::Shape, ty: Types, value: &Value) -> R<()> {
    if ty == Types::INT && m.expressions.borrow().tuple_layouts.contains_key(&reference.rows)
        && crate::instance_projection::integer_value(m, value).is_none()
    {
        return Err("tuple field needs a bounded Integer".into());
    }
    Ok(())
}

// Ordinary mapped objects may subsequently have their fields replaced.
// Only a collector with a verified store contract keeps a column mode.
pub(crate) fn encoding(arena: &expr::Expressions, row: &Value, field: &FieldKey) -> Option<Encoding> {
    let reference = live::shape(arena, row)?;
    if !arena.tuple_layouts.contains_key(&reference.rows) && reference.collector(arena).is_none() { return None; }
    let layout = arena.object_rows.get(&reference.rows)?;
    layout.objects[reference.member].fields.iter().find_map(|(_, entry)| match entry {
        Field::Column { key, encoding, .. } if key == field => *encoding,
        _ => None,
    })
}

pub(super) fn hash_domain() -> Types { Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL).union(Types::SYMBOL) }

// Ruby keyword-style records have a closed set of symbol keys. Keep
// string-only dictionaries open to later keys from independent constructors.
fn indexed(entries: &BTreeMap<Vec<u8>, Types>) -> bool {
    entries.keys().any(|key| key.first() == Some(&0xff))
}

// A plain iterator accumulator already has a header and can still be
// used through the original local. Both references must keep the same
// String-or-nil key and value bounds, including after publication.
pub(crate) fn iterator_string_map(arena: &expr::Expressions, hash: &Value) -> bool {
    matches!(hash, Value::Dynamic { id, types: Types::HASH }
        if matches!(arena.nodes.get(id.0 as usize),
            Some(Expr::EachHash { values: Some(Types::OPTIONAL_BYTES), fresh: true, .. }))
            && arena.heap_regions(hash).is_none())
}

// Only a closed record whose constructors explicitly include a nested
// collection may load one. Ordinary scalar dictionaries retain their old domain.
pub(super) fn field_hash_domain(layout: &Layout, name: &str) -> Types {
    if layout.string_maps.contains(name) { return Types::OPTIONAL_BYTES; }
    let mut domain = hash_domain();
    if let Some(Some(entries)) = layout.hash_fields.get(name) {
        if indexed(entries) {
            for ty in entries.values() {
                if ty.contains(Types::HASH) { domain = domain.union(Types::HASH); }
                if ty.contains(Types::ARRAY) { domain = domain.union(Types::ARRAY); }
            }
        }
    }
    domain
}

fn record_owner(m: &Machine, value: &Value) -> Option<u64> {
    let arena = m.expressions.borrow();
    let reference = live::shape(&arena, value)?;
    match arena.nodes[reference.rows.0 as usize] {
        Expr::SavedHash(expr::HashPartition::Records(owner)) if reference.member == 0 => Some(owner),
        _ => None,
    }
}

pub(super) fn check_record(m: &Machine, layout: &Layout, name: &str, item: &Value) -> R<()> {
    if scalar(item).is_some_and(|ty| ty.contains(Types::INSTANCE)) {
        let owner = record_owner(m, item);
        if owner.as_ref() != layout.record_fields.get(name) {
            return Err("instance field changes record source".into());
        }
    }
    Ok(())
}

/// A String array held directly in a collector field is installed by
/// pack_strings, both at construction and on replacement. It always
/// allocates a fresh header. Bulk results cannot alias this allocation.
pub(crate) fn packed_string_array(arena: &expr::Expressions, array: &Value) -> bool {
    let Some(Expr::LoadField { row, field: FieldKey::Ivar { name, .. }, .. }) =
        arena.ordered_result(array) else { return false };
    live::shape(arena, row).is_some_and(|shape| shape.collector(arena).is_some()
        && arena.object_rows[&shape.rows].array_fields.get(name.as_ref()) == Some(&Types::OPTIONAL_BYTES))
}

pub(super) fn annotate(m: &Machine, value: &Value, reference: live::Shape, ty: Types, name: &str) {
    let mut arena = m.expressions.borrow_mut();
    if reference.collector(&arena).is_none() { return; }
    if ty.contains(Types::ARRAY) {
        let items = arena.object_rows[&reference.rows].array_fields.get(name).copied().unwrap_or(Types::INSTANCE);
        if items == Types::INSTANCE { live::bind(&mut arena, value, reference); }
        arena.set_heap_regions(value, Regions::writable_array(items));
    } else if ty.contains(Types::HASH) {
        let layout = &arena.object_rows[&reference.rows];
        let regions = hash_regions(layout, name);
        arena.set_heap_regions(value, regions);
    }
}

fn hash_regions(layout: &Layout, name: &str) -> Regions {
    if layout.string_maps.contains(name) {
        return Regions::decoded_tree(Types::OPTIONAL_BYTES, Types::OPTIONAL_BYTES);
    }
    let mut regions = Regions::decoded_tree(hash_domain(), Types::SYMBOL.union(Types::BYTES));
    regions.whole.levels[0].hashes = field_hash_domain(layout, name).0;
    if let Some(Some(entries)) = layout.hash_fields.get(name) {
        if indexed(entries) { regions.index_values(entries, layout.collectors.get(name)); }
    }
    regions
}

// A specialized callee can receive just the parent reference. Look up
// the same logical producer through any of its surviving bindings.
fn enclosing_contracts(m: &Machine) -> Vec<Rc<Layout>> {
    let arena = m.expressions.borrow();
    let inputs = m.native_frame.iter().flat_map(|f| &f.arguments);
    let fields = m.state.heap.values().filter(|o| o.kind == "Instance").flat_map(|o| o.ivars.values());
    let mut seen = BTreeSet::new();
    m.state.runtime_arrays.values().chain(inputs).chain(fields).filter_map(|value| {
        let Value::Dynamic { id, .. } = value else { return None };
        let owner = arena.instance_refs.get(id)?.rows;
        if !seen.insert(owner) { return None; }
        arena.object_rows.get(&owner).cloned()
    }).chain(m.source_loop.iter().flat_map(|stop| stop.contracts.iter().cloned()))
        .chain(m.native_admission.borrow().instance_contracts.iter().cloned()).collect()
}

// A loop can mutate a symbol record before its enclosing object escapes.
// Propose the destination's contract on replay. All writes and the eventual
// publication must still verify it, including writes through local aliases.
pub(crate) fn record_contract(m: &Machine, id: u64, keys: &BTreeMap<Vec<u8>, Types>) -> Option<Regions> {
    let frame = m.stack.last()?;
    let site = (frame.record.id, frame.pc);
    let mut result = None;
    for layout in enclosing_contracts(m) {
        if layout.objects.len() != 1 || layout.hash_fields.is_empty() { continue; }
        for object in m.state.heap.values().filter(|o| o.class == layout.objects[0].class) {
            for (name, raw) in &object.ivars {
                if m.state.resolve_alias(raw) != &Value::Local(id) { continue; }
                let Some(Some(known)) = layout.hash_fields.get(name) else { continue };
                if !layout.producers.contains(&site) && known != keys { continue; }
                let regions = hash_regions(&layout, name);
                if !keys.iter().all(|(key, ty)| regions.accepts_hash_store(Some(key), *ty, None)) { continue; }
                if result.as_ref().is_some_and(|r| r != &regions) { return None; }
                result = Some(regions);
            }
        }
    }
    result
}

// An inner iterator may have materialized a fresh child before the
// outer collector. Preserve its identity under the same write contract.
pub(crate) fn pack_dictionary(m: &mut Machine, id: u64, first: u64,
    regions: Regions, allocations: &mut Vec<Allocation>,
) -> R<Value> {
    let o = m.state.heap[&id].clone();
    if id < first || o.kind != "Hash" || o.class != "Hash" || !o.ivars.is_empty()
        || !o.site.is_empty() || o.default != Value::Nil || m.state.frozen.contains(&id)
    {
        return Err("collector needs a fresh plain nested dictionary".into());
    }
    if regions != Regions::decoded_tree(hash_domain(), Types::SYMBOL.union(Types::BYTES))
        && regions.partition().is_none()
    {
        return Err("unknown nested dictionary layout".into());
    }
    if let Some(hash) = m.state.runtime_hashes.get(&id) {
        if expr::types(hash) == Some(Types::HASH)
            && m.expressions.borrow().heap_regions(hash) == Some(&regions)
        {
            return Ok(hash.clone());
        }
        return Err("nested dictionary has a different write contract".into());
    }
    let domain = regions.whole.values(Types::HASH).ok_or("missing nested dictionary domain")?;
    let (event, hash) = collection_slot(m, Types::HASH, Some(domain));
    let mut pairs = Vec::with_capacity(o.pairs.len());
    for (key, raw) in &o.pairs {
        let value = m.resolve(raw);
        let kind = scalar(key).ok_or("nested dictionary needs a scalar key")?;
        if !matches!(kind, Types::SYMBOL | Types::BYTES)
            || !scalar(&value).is_some_and(|ty| ty.subset(hash_domain())
                && ty.subset(regions.keyed_domain(kind).unwrap_or(domain)))
        {
            return Err("nested collector dictionary needs scalar entries".into());
        }
        runtime_hashes::mark_escape(m, &value);
        crate::heap_strings::store(m, crate::heap_strings::Slot::Hash, &value);
        pairs.push(runtime_hashes::pair(m, key.clone(), value));
    }
    m.expressions.borrow_mut().set_heap_regions(&hash, regions);
    m.state.runtime_hashes.insert(id, hash.clone());
    allocations.push(Allocation::Hash { event, pairs, types: Types::HASH, frozen: false });
    Ok(hash)
}

// Initial fields and later writes must construct exactly the same kind
// of header, including the aliases retained by the allocating frame.
pub(super) fn pack_strings(m: &mut Machine, child: u64, reference: live::Shape,
    name: &str, allocations: &mut Vec<Allocation>,
) -> R<Value> {
    let array = pack_string_items(m, child, allocations)?;
    annotate(m, &array, reference, Types::ARRAY, name);
    Ok(array)
}

fn pack_string_items(m: &mut Machine, child: u64, allocations: &mut Vec<Allocation>) -> R<Value> {
    let o = m.state.heap[&child].clone();
    if m.state.runtime_arrays.contains_key(&child) {
        return Err("collector requires an unshared String array".into());
    }
    let (event, array) = collection_slot(m, Types::ARRAY, Some(Types::OPTIONAL_BYTES));
    m.expressions.borrow_mut().set_heap_regions(&array, Regions::writable_array(Types::OPTIONAL_BYTES));
    let mut items = Vec::with_capacity(o.data.len());
    for raw in &o.data {
        let item = m.resolve(raw);
        if !scalar(&item).is_some_and(|ty| ty.subset(Types::OPTIONAL_BYTES)) {
            return Err("collector changes the String array domain".into());
        }
        runtime_hashes::mark_escape(m, &item);
        crate::heap_strings::store(m, crate::heap_strings::Slot::Array, &item);
        items.push(item);
    }
    m.state.runtime_arrays.insert(child, array.clone());
    allocations.push(Allocation::Array { event, items, frozen: false });
    Ok(array)
}

// Existing headers are writable through both the old owner and the new
// field. Check the element contract in both directions before reusing one.
pub(super) fn shared_children(m: &Machine, reference: live::Shape, value: &Value) -> R<Option<Value>> {
    let Some(array @ Value::Dynamic { id, .. }) = runtime_hashes::shared_array(m, value) else { return Ok(None) };
    let arena = m.expressions.borrow();
    let Some(&source) = arena.instance_refs.get(&id) else { return Ok(None) };
    if arena.heap_regions(&array).is_none_or(|r| r.whole.writes(Types::ARRAY) != Types::INSTANCE) {
        return Ok(None);
    }
    Schema::connect(m, reference, source)?;
    Ok(Some(array))
}

// A fresh child list has the same contract whether it first becomes
// visible through a constructor or a later replacement of the field.
pub(super) fn pack_children(m: &mut Machine, child: u64, reference: live::Shape, name: &str,
    allocations: &mut Vec<Allocation>, first: u64) -> R<Value>
{
    let data = m.state.heap[&child].data.clone();
    let (event, array) = collection_slot(m, Types::ARRAY, Some(Types::INSTANCE));
    annotate(m, &array, reference, Types::ARRAY, name);
    m.state.runtime_arrays.insert(child, array.clone());
    let mut items = Vec::with_capacity(data.len());
    for item in &data {
        items.push(pack(m, &array, item, allocations, first)?);
    }
    if items.is_empty() {
        m.array_facts.set_shape(&array, crate::array_facts::Shape::default());
    }
    allocations.push(Allocation::Array { event, items, frozen: false });
    Ok(array)
}

pub(crate) fn pack(m: &mut Machine, array: &Value, item: &Value, allocations: &mut Vec<Allocation>, first: u64) -> R<Value> {
    let Value::Dynamic { id, .. } = array else { unreachable!() };
    let reference = *m.expressions.borrow().instance_refs.get(id).ok_or("missing collector reference")?;
    let item = m.resolve(item);
    if expr::types(&item) == Some(Types::INSTANCE)
        || (expr::types(array) == Some(Types::HASH)
            && expr::types(&item) == Some(Types::INSTANCE.union(Types::NIL)))
    {
        let source = live::shape(&m.expressions.borrow(), &item).ok_or("missing instance contract")?;
        Schema::connect(m, reference, source)?;
        return Ok(item);
    }
    let Value::Local(id) = item else { return Err("collector instance has a different layout".into()); };
    let mut layout = m.expressions.borrow().object_rows[&reference.rows].clone();
    let object = &layout.objects[reference.member];
    let node = m.state.heap[&id].clone();
    if id < first || node.kind != "Instance" || node.class != object.class || !node.site.is_empty()
        || m.state.frozen.contains(&id) {
        return Err("collector instance changes layout".into());
    }
    let extra = node.ivars.keys().any(|name| !object.fields.iter().any(|(key, _)| key == name));
    let new_symbol = layout.symbol_fields.iter().any(|(name, known)| matches!(
        (known, node.ivars.get(name)), (Some(symbols), Some(Value::Symbol(value))) if !symbols.contains(value)
    ));
    // Both source loops and iterators can append a row before a lazy
    // reader or setter changes it. Check the state at publication as
    // well as the exit observations, including keys removed by replace.
    if m.source_loop.is_some() || m.iterator_local_start.is_some() || extra || new_symbol || node.ivars.values().any(|v|
        matches!(v, Value::Local(id) if m.state.runtime_hashes.contains_key(id)))
    {
        if let Some(proposal) = Schema::broaden(m, reference, &item, first, object)? {
            layout = proposal;
        } else if extra { return Err("collector has an unverified instance variable".into()); }
    }
    let object = &layout.objects[reference.member];
    let (event, result) = collection_slot(m, Types::INSTANCE, None);
    live::bind(&mut m.expressions.borrow_mut(), &result, reference);
    m.state = m.state.put_alias(item, result.clone())?;
    let mut items = Vec::with_capacity(object.fields.len());
    let mut fields = Vec::with_capacity(object.fields.len());
    for (name, field) in &object.fields {
        let Field::Column { key, ty, encoding, .. } = field else { return Err("collector requires writable fields".into()); };
        let mut value = m.resolve(node.ivars.get(name).unwrap_or(&Value::Nil));
        if scalar(&value) == Some(Types::ARRAY) && ty.contains(Types::ARRAY)
            && layout.array_fields.get(name).is_none_or(|kind| *kind == Types::INSTANCE)
        {
            value = shared_children(m, reference, &value)?.ok_or("child Array needs a compatible instance layout")?;
        } else if scalar(&value).is_some_and(|t| t.contains(Types::ARRAY.union(Types::HASH))) {
            return Err("collector field requires a verified local collection".into());
        }
        if let Value::Local(child) = value {
            let o = m.state.heap[&child].clone();
            if child < first || o.class != o.kind || !o.ivars.is_empty() || o.site.contains_key(crate::class_objects::SINGLETON_SLOT)
                || m.state.frozen.contains(&child) || o.default != Value::Nil {
                return Err("collector needs a fresh plain field collection".into());
            }
            value = match o.kind.as_str() {
                "Array" if ty.contains(Types::ARRAY) && layout.array_fields.get(name) == Some(&Types::OPTIONAL_BYTES) => {
                    pack_strings(m, child, reference, name, allocations)?
                }
                "Array" if ty.contains(Types::ARRAY) => {
                    if m.state.runtime_arrays.contains_key(&child) {
                        shared_children(m, reference, &value)?.ok_or("child Array has incompatible writes")?
                    } else {
                        pack_children(m, child, reference, name, allocations, first)?
                    }
                }
                "Hash" if ty.contains(Types::HASH) && m.state.runtime_hashes.contains_key(&child) => {
                    let hash = &m.state.runtime_hashes[&child];
                    let arena = m.expressions.borrow();
                    if arena.heap_regions(hash) != Some(&hash_regions(&layout, name))
                        && !(layout.string_maps.contains(name) && iterator_string_map(&arena, hash))
                    {
                        return Err(format!("different write contracts for published Hash {name}").into());
                    }
                    hash.clone()
                }
                "Hash" if ty.contains(Types::HASH) => {
                    let domain = field_hash_domain(&layout, name);
                    let (e, hash) = collection_slot(m, Types::HASH, Some(domain));
                    // The constructor may be contributing a wider proposal.
                    // Check the new private child against that proposal; the
                    // owner's installed schema is unchanged until replay.
                    m.expressions.borrow_mut().set_heap_regions(&hash, hash_regions(&layout, name));
                    let mut pairs = Vec::new();
                    for (key, v) in &o.pairs {
                        let value = match m.resolve(v) {
                            Value::Local(id) if domain.contains(Types::ARRAY)
                                && m.state.heap.get(&id).is_some_and(|o| o.kind == "Array" && o.class == "Array"
                                    && o.ivars.is_empty() && o.site.is_empty()) =>
                            {
                                if let Some(array) = m.state.runtime_arrays.get(&id) {
                                    array.clone()
                                } else {
                                    if id < first || m.state.frozen.contains(&id) || m.state.escaped_arrays.contains(&id) {
                                        return Err("record needs a fresh list".into());
                                    }
                                    pack_string_items(m, id, allocations)?
                                }
                            }
                            Value::Local(id) if domain.contains(Types::HASH) => {
                                let (_, regions) = runtime_hashes::hash_indexed(m, &hash, key)
                                    .ok_or("nested dictionary requires a known key")?;
                                pack_dictionary(m, id, first, regions, allocations)?
                            }
                            value @ Value::Dynamic { types: Types::ARRAY, .. } if domain.contains(Types::ARRAY) => {
                                if let Some((shared, allocation)) = crate::structured_lower::stored_split(m, &value) {
                                    allocations.push(allocation);
                                    shared
                                } else { value }
                            }
                            value if scalar(&value).is_some_and(|ty| ty.subset(domain)) => value,
                            value => return Err(format!("collector Hash {name} needs a represented value at {key:?} ({:?})", scalar(&value)).into()),
                        };
                        let allowed = if layout.string_maps.contains(name) { Types::OPTIONAL_BYTES }
                            else { Types::SYMBOL.union(Types::BYTES) };
                        if !scalar(key).is_some_and(|k| k.subset(allowed)) {
                            return Err("collector Hash needs String or Symbol keys".into());
                        }
                        // A child read from another record is already a
                        // reference. Keep it (including nil on the absent
                        // path) only if both aliases agree on every write.
                        if let Some(Some(keys)) = layout.hash_fields.get(name).filter(|keys|
                            keys.as_ref().is_some_and(indexed)) {
                            let arena = m.expressions.borrow();
                            let index = runtime_hashes::indexed_key(&arena, key);
                            let actual = scalar(&value).ok_or("unknown collector entry domain")?;
                            if !index.as_ref().is_some_and(|key| keys.contains_key(key))
                                || !arena.heap_regions(&hash).is_some_and(|target| target.accepts_hash_store(
                                    index.as_deref(), actual, arena.heap_regions(&value))) {
                                return Err(format!("collector field {name} has an incompatible entry for {key:?} ({actual:?})").into());
                            }
                        }
                        runtime_hashes::mark_escape(m, &value);
                        pairs.push(runtime_hashes::pair(m, key.clone(), value));
                    }
                    m.state.runtime_hashes.insert(child, hash.clone());
                    allocations.push(Allocation::Hash { event: e, pairs, types: Types::HASH, frozen: false });
                    hash
                }
                _ => return Err(format!("unrepresented {} collector field {name} ({ty:?})", o.kind).into()),
            };
        }
        if scalar(&value).is_some_and(|ty| ty.contains(Types::SYMBOL))
            && changes_symbols(m, &layout, name, &value)
        {
            return Err("collector changes its Symbol domain".into());
        }
        if mixed(*ty) && value != Value::Nil {
            for (tag, cases) in &layout.variants.0 {
                if !matches!(layout.symbol_fields.get(tag), Some(Some(_))) { continue; }
                if let Some(Value::Symbol(key)) = node.ivars.get(tag).map(|v| m.resolve(v)) {
                    if cases.get(&key) == Some(&None) { continue; }
                    let allowed = cases.get(&key).and_then(Option::as_ref).and_then(|f| f.get(name));
                    if !allowed.is_some_and(|expected| scalar(&value).is_some_and(|actual| expected.admits(&m.expressions.borrow(), &value, actual))) {
                        return Err("collector changes a tagged payload".into());
                    }
                }
            }
        }
        if !scalar(&value).is_some_and(|t| t.subset(*ty) && (!t.contains(Types::BYTES)
            || encoding.is_none() || *encoding == m.expressions.borrow().encoding(&value))) {
            return Err(format!("collector changes the domain of {name}").into());
        }
        check_record(m, &layout, name, &value)?;
        check_integer(m, reference, *ty, &value)?;
        runtime_hashes::mark_escape(m, &value);
        // The collector stores an instance reference. Its String fields
        // are checked by the column contract above. Only actual Array
        // elements (including those in pack_string_items) reach Array#[].
        if ty.contains(Types::ARRAY.union(Types::BYTES)) || ty.contains(Types::NIL) && ty.contains(Types::HASH)
            || layout.variants.0.contains_key(name) {
            crate::array_contents::publish(&mut m.expressions.borrow_mut(), &value);
            m.array_facts.fields.define(&m.expressions.borrow(), reference.rows, &result, key, &value);
        }
        fields.push(key.clone());
        items.push(value);
    }
    allocations.push(Allocation::Instance { event, fields, items });
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_shared_layout_does_not_add_later_stores_to_an_empty_collectors_first_visit() {
        use super::super::field_versions::summarize;
        use crate::{ids::NodeId, plan::EachNode, runtime_hashes::Action};
        let mut m = Machine::new(crate::world::World::new(serde_json::json!({
            "classes": {}, "objects": [], "methods": {}, "ireps": []
        })).unwrap()).unwrap();
        let (event, array) = collection_slot(&mut m, Types::ARRAY, Some(Types::INSTANCE));
        let rows = ExprId(event);
        let shape = live::Shape { rows, member: 0 };
        live::bind(&mut m.expressions.borrow_mut(), &array, shape);
        let payload = Types::BYTES.union(Types::SYMBOL);
        let kind = FieldKey::ivar("Node", "@kind");
        let body = FieldKey::ivar("Node", "@body");
        let mut schema = Schema {
            class: Some("Node".into()),
            fields: BTreeMap::from([("@kind".into(), Types::SYMBOL), ("@body".into(), payload)]),
            symbol_fields: BTreeMap::from([("@kind".into(), Some(BTreeSet::from(["a".into(), "b".into()])))]),
            ..Schema::default()
        };
        for name in ["a", "b"] {
            schema.variants.observe("@kind", &name.into(), "@body", Payload { types: payload, modes: Modes::ALL });
        }
        m.expressions.borrow_mut().object_rows.insert(rows, schema.into_contract().unwrap());
        let before = [Action::Materialize { allocations: vec![Allocation::Array {
            event, items: vec![], frozen: false,
        }] }];
        let mut push = |label: &str, value: Value, next| {
            let (event, row) = collection_slot(&mut m, Types::INSTANCE, None);
            live::bind(&mut m.expressions.borrow_mut(), &row, shape);
            EachNode::Hash { next: NodeId(next), action: Rc::new(Action::PushArray {
                array: array.clone(), items: vec![row], allocations: vec![Allocation::Instance {
                    event, fields: vec![kind.clone(), body.clone()], items: vec![Value::Symbol(label.into()), value],
                }],
            }) }
        };
        let nodes = [
            push("a", Value::Symbol("name".into()), 1),
            push("b", Value::text("text"), 2),
            EachNode::Advance { append: None, cursor: None },
        ];
        let (latch, exits) = summarize(&m.expressions.borrow(), &before, &nodes, 1);
        let (_, row) = collection_slot(&mut m, Types::INSTANCE, None);
        live::bind(&mut m.expressions.borrow_mut(), &row, shape);
        let read = |facts: &super::super::field_versions::Versions| {
            let mut edge = m.clone();
            edge.array_facts.fields = facts.for_element(&edge.expressions.borrow(), &array, &row);
            let mut arena = edge.expressions.borrow_mut();
            let tag = arena.fresh(Expr::LoadField { row: row.clone(), field: kind.clone(), modes: None }, Types::SYMBOL);
            let test = arena.apply(PureOp::Equal, vec![Value::Symbol("a".into()), tag], Types::BOOL);
            drop(arena);
            guard_fields(&mut edge, &test, true);
            edge.array_facts.fields.read(rows, &row, &body, payload)
        };
        assert_eq!(read(&latch), payload);
        assert_eq!(read(&exits[0]), Types::SYMBOL);
        let mut changed = exits[0].clone();
        changed.store(&m.expressions.borrow(), &row, &body, &Value::text("replacement"));
        assert_eq!(read(&changed), payload);
    }

    #[test]
    fn a_shared_case_body_sees_only_payloads_of_the_arriving_labels() {
        use super::super::field_versions::Versions;
        let mut m = Machine::new(crate::world::World::new(serde_json::json!({
            "classes": {}, "objects": [], "methods": {}, "ireps": []
        })).unwrap()).unwrap();
        let (event, _) = collection_slot(&mut m, Types::ARRAY, Some(Types::INSTANCE));
        let rows = ExprId(event);
        let (_, row) = collection_slot(&mut m, Types::INSTANCE, None);
        live::bind(&mut m.expressions.borrow_mut(), &row, live::Shape { rows, member: 0 });
        let payload = Types::BYTES.union(Types::SYMBOL).union(Types::INT);
        let mut schema = Schema {
            class: Some("Node".into()),
            fields: BTreeMap::from([("@kind".into(), Types::SYMBOL), ("@body".into(), payload)]),
            symbol_fields: BTreeMap::from([("@kind".into(), Some(BTreeSet::from([
                "word".into(), "name".into(), "number".into(), "changed".into(),
            ])))]),
            ..Schema::default()
        };
        for (name, ty) in [("word", Types::BYTES), ("name", Types::SYMBOL), ("number", Types::INT)] {
            let modes = if ty == Types::BYTES { Modes::one(Encoding::Utf8) } else { Modes::EMPTY };
            schema.variants.observe("@kind", &name.into(), "@body", Payload { types: ty, modes });
        }
        schema.variants.assign("@kind", &"changed".into());
        m.expressions.borrow_mut().object_rows.insert(rows, schema.into_contract().unwrap());
        let kind = FieldKey::ivar("Node", "@kind");
        let body = FieldKey::ivar("Node", "@body");
        let key = m.expressions.borrow_mut().fresh(Expr::LoadField {
            row: row.clone(), field: kind.clone(), modes: None,
        }, Types::SYMBOL);
        let Value::Dynamic { id, .. } = key else { unreachable!() };
        m.array_facts.fields.remember_load(&row, &kind, id, Types::SYMBOL);
        let arm = |m: &Machine, name: &str| {
            let mut edge = m.clone();
            let test = edge.expressions.borrow_mut().apply(PureOp::Equal,
                vec![key.clone(), Value::Symbol(name.into())], Types::BOOL);
            crate::symbolic::refine(&mut edge, &test, &test, false, true);
            edge
        };
        let word = arm(&m, "word");
        let name = arm(&m, "name");
        let mut common = Versions::merge(&[&word, &name]);
        assert_eq!(common.read(rows, &row, &body, payload), Types::BYTES.union(Types::SYMBOL));
        let mode = |fields: &Versions| fields.modes(&m.expressions.borrow(), &row, &body);
        assert_eq!(mode(&word.array_facts.fields), Some(Modes::one(Encoding::Utf8)));
        assert_eq!(mode(&common), Some(Modes::one(Encoding::Utf8)));
        assert_eq!(mode(&arm(&m, "changed").array_facts.fields), None);
        let binary = m.expressions.borrow_mut().encoded(Value::text("b"), Encoding::Binary, Types::BYTES);
        assert!(!write_permitted(&word, &row, &m.expressions.borrow().object_rows[&rows], "@body", Types::BYTES, &binary));
        let arguments = |edge: &Machine| {
            let arena = edge.expressions.borrow();
            input_fields(edge, &row, live::Shape { rows, member: 0 }, &arena.object_rows[&rows])
        };
        assert!(arguments(&m).is_empty());
        assert_eq!(arguments(&word).as_ref(), &[(body.clone(), Types::BYTES)]);
        let mut joined = m.clone();
        joined.array_facts.fields = common.clone();
        assert_eq!(arguments(&joined).as_ref(), &[(body.clone(), Types::BYTES.union(Types::SYMBOL))]);
        assert_eq!(Versions::merge(&[&word, &m]).read(rows, &row, &body, payload), payload);
        let unknown = m.expressions.borrow_mut().fresh(Expr::Field(b"alias".to_vec()), Types::INSTANCE);
        common.store(&m.expressions.borrow(), &unknown, &body, &Value::int(1));
        assert_eq!(common.read(rows, &row, &body, payload), payload);
        // A possible Integer store widens the Ruby types, but only a
        // different String encoding invalidates the UTF-8 proof.
        assert_eq!(mode(&common), Some(Modes::one(Encoding::Utf8)));
        common.store(&m.expressions.borrow(), &unknown, &body, &binary);
        assert_eq!(mode(&common), Some(Modes::one(Encoding::Utf8).union(Modes::one(Encoding::Binary))));
        m.array_facts.fields.store(&m.expressions.borrow(), &unknown, &kind, &Value::Symbol("changed".into()));
        assert_eq!(arm(&m, "word").array_facts.fields.read(rows, &row, &body, payload), payload);
    }

    #[test]
    fn a_loop_can_keep_a_constructor_tag_only_when_aliases_cannot_change_it() {
        let mut m = Machine::new(crate::world::World::new(serde_json::json!({
            "classes": {}, "objects": [], "methods": {}, "ireps": []
        })).unwrap()).unwrap();
        let mixed = Types::ARRAY.union(Types::OPTIONAL_BYTES);
        let (event, _) = collection_slot(&mut m, Types::ARRAY, Some(Types::INSTANCE));
        let rows = ExprId(event);
        let (_, row) = collection_slot(&mut m, Types::INSTANCE, None);
        live::bind(&mut m.expressions.borrow_mut(), &row, live::Shape { rows, member: 0 });
        let mut entry = super::super::field_versions::Versions::default();
        let key = FieldKey::ivar("Node", "@kind");
        entry.define(&m.expressions.borrow(), rows, &row, &key, &Value::Symbol("word".into()));
        for nullable in [false, true] {
            let tag = if nullable { Types::SYMBOL.union(Types::NIL) } else { Types::SYMBOL };
            let mut schema = Schema {
                class: Some("Node".into()),
                fields: BTreeMap::from([("@kind".into(), tag), ("@body".into(), mixed)]),
                symbol_fields: BTreeMap::from([("@kind".into(), Some(BTreeSet::from(["word".into(), "list".into()])))]),
                ..Schema::default()
            };
            schema.variants.observe("@kind", &"word".into(), "@body", Payload { types: Types::BYTES, modes: Modes::ALL });
            schema.variants.observe("@kind", &"list".into(), "@body", Payload { types: Types::ARRAY, modes: Modes::ALL });
            let layout = schema.into_contract().unwrap();
            m.expressions.borrow_mut().object_rows.insert(rows, layout.clone());
            m.array_facts.fields = Default::default();
            m.array_facts.fields.inherit_invariant_tags(&m.expressions.borrow(), &entry);
            assert_eq!(refine_field(&m, &layout, &row, "@body", mixed),
                if nullable { mixed } else { Types::OPTIONAL_BYTES });
            assert!(!write_permitted(&m, &row, &layout, "@kind", Types::SYMBOL, &Value::Symbol("list".into())));
        }
    }

    #[test]
    fn loop_rechecks_proposals_from_siblings_without_retaining_loop_local_ids() {
        let mut m = Machine::new(crate::world::World::new(serde_json::json!({
            "classes": {}, "objects": [], "methods": {}, "ireps": []
        })).unwrap()).unwrap();
        let root = Value::Dynamic { id: ExprId(3), types: Types::ARRAY };
        let field = |name: &str| Schema {
            class: Some("Item".into()),
            fields: BTreeMap::from([(name.to_string(), Types::INT)]),
            ..Schema::default()
        };
        let mut stop = crate::source_while::Stop::with_latch(Value::Local(1), 2);
        let batch = Discovery::default();
        stop.tree_learning = Some((4, batch.clone()));
        m.source_loop = Some(stop);
        Discovery::propose(&m, root.clone(), field("@left")).unwrap();
        Discovery::propose(&m.clone(), root.clone(), field("@right")).unwrap();
        let local = Value::Dynamic { id: ExprId(4), types: Types::ARRAY };
        assert!(matches!(Discovery::propose(&m, local.clone(), field("@temp")),
            Err(Failure::NeedTreePromotion(id, _)) if id == local));
        let Err(Failure::NeedTreePromotion(owner, merged)) = batch.finish(Ok(())) else { panic!() };
        assert_eq!(owner, root);
        assert_eq!(merged.fields.len(), 2);
        for key in ["@left", "@right"] {
            assert_eq!(merged.fields[key], Types::INT.union(Types::NIL));
        }
    }

    #[test]
    fn nested_queues_share_only_the_discovery_of_an_existing_root() {
        let root = Value::Dynamic { id: ExprId(3), types: Types::ARRAY };
        let schema = |field: &str| Box::new(Schema {
            class: Some("Piece".into()),
            fields: BTreeMap::from([(field.to_string(), Types::INT)]),
            ..Schema::default()
        });
        let parent = Discovery::default();
        let nested = parent.clone();
        nested.0.borrow_mut().suspend(4, root.clone(), schema("@left")).unwrap();
        let result = parent.finish::<()>(Err(Failure::NeedTreePromotion(root.clone(), schema("@right"))));
        let Err(Failure::NeedTreePromotion(array, combined)) = result else { panic!() };
        assert_eq!(array, root);
        assert_eq!(combined.fields["@left"], Types::INT.union(Types::NIL));
        assert_eq!(combined.fields["@right"], Types::INT.union(Types::NIL));
        assert_eq!(parent.finish(Ok(3)), Ok(3));

        nested.0.borrow_mut().suspend(4, root.clone(), schema("@a")).unwrap();
        assert!(matches!(parent.finish(Ok(())), Err(Failure::NeedTreePromotion(..))));
        nested.0.borrow_mut().suspend(4, root, schema("@a")).unwrap();
        assert!(matches!(parent.finish::<()>(Err(Failure::Budget("halt".into()))), Err(Failure::Budget(_))));
    }

    #[test]
    fn discovery_combines_a_new_dictionary_and_its_first_array_store() {
        let root = Value::Dynamic { id: ExprId(3), types: Types::ARRAY };
        let batch = Discovery::default();
        let key = vec![255, b'x'];
        let mut record = Schema {
            class: Some("Node".into()),
            fields: BTreeMap::from([("@record".into(), Types::HASH)]),
            ..Schema::default()
        };
        let mut child = record.clone();
        merge_keys(&mut record.hash_fields, "@record", &Some(BTreeMap::from([(key.clone(), Types::HASH)])));
        merge_partition(&mut child.collectors, "@record", key.clone(), Partition::strings());
        batch.0.borrow_mut().suspend(4, root.clone(), Box::new(record)).unwrap();
        let result = batch.finish::<()>(Err(Failure::NeedTreePromotion(root.clone(), Box::new(child))));
        let Err(Failure::NeedTreePromotion(owner, merged)) = result else { panic!() };
        assert_eq!(root, owner);
        let layout = merged.into_contract().unwrap();
        let (types, regions) = hash_regions(&layout, "@record").key(&key).unwrap();
        assert!(types.contains(Types::HASH));
        assert_eq!(regions, Regions::partitioned_collector());
    }

    #[test]
    fn record_stores_merge_keys_and_values_before_replaying_the_owner() {
        let root = Value::Dynamic { id: ExprId(3), types: Types::ARRAY };
        let batch = Discovery::default();
        for (key, domain) in [(b'a', Types::INT), (b'b', Types::SYMBOL), (b'a', Types::BOOL)] {
            let mut schema = Schema {
                class: Some("Node".into()),
                fields: BTreeMap::from([("@record".into(), Types::HASH)]),
                ..Schema::default()
            };
            merge_keys(&mut schema.hash_fields, "@record", &Some(BTreeMap::from([(vec![255, key], domain)])));
            batch.0.borrow_mut().suspend(4, root.clone(), Box::new(schema)).unwrap();
        }
        let Err(Failure::NeedTreePromotion(owner, combined)) = batch.finish(Ok(())) else { panic!() };
        assert_eq!(owner, root);
        let entries = combined.hash_fields["@record"].as_ref().unwrap();
        assert_eq!(entries[&vec![255, b'a']], Types::NIL.union(Types::INT).union(Types::BOOL));
        assert_eq!(entries[&vec![255, b'b']], Types::NIL.union(Types::SYMBOL));
    }

    #[test]
    fn sibling_stores_widen_once_and_never_publish_the_incomplete_body() {
        let array = Value::Dynamic { id: ExprId(3), types: Types::ARRAY };
        let schema = |encoding| Box::new(Schema {
            class: Some("Piece".into()),
            fields: BTreeMap::from([("@word".into(), Types::BYTES)]),
            encodings: BTreeMap::from([("@word".into(), Some(encoding))]),
            ..Schema::default()
        });
        for (a, b) in [(Encoding::Binary, Encoding::Utf8), (Encoding::Utf8, Encoding::Binary)] {
            let mut pending = Promotions::default();
            assert!(pending.suspend(4, array.clone(), schema(a)).unwrap());
            assert!(pending.suspend(4, array.clone(), schema(b)).unwrap());
            assert!(!pending.suspend(4, array.clone(), schema(a)).unwrap());
            let Err(Failure::NeedTreePromotion(target, combined)) = pending.finish(Ok(())) else { panic!() };
            assert_eq!(target, array);
            assert_eq!(combined.encodings["@word"], None);
        }

        // A new array is private to its branch. Its identity may go away
        // when the queue replays, so its owner must handle the promotion.
        let mut pending = Promotions::default();
        assert!(matches!(pending.suspend(3, array.clone(), schema(Encoding::Ascii)),
            Err(Failure::NeedTreePromotion(..))));
        pending.suspend(4, array, schema(Encoding::Utf8)).unwrap();
        assert!(matches!(pending.finish(Err(Failure::Budget("stop".into()))), Err(Failure::Budget(_))));
    }
}
