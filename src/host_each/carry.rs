//! State crossing the back edge of an ordered Ruby block. The first analysis
//! finds candidate locations. The ordered analysis must prove the proposed
//! domains on every exit, including the paths that run an ensure and raise.
use crate::arrays::objects::live;
use crate::instance_projection::{slot, slot_presence, slot_value};
use super::{Action, Completion, Expr, Machine, Node, R, State, Types, Value, expr};
use crate::{plan::Plan, runtime_hashes::{Allocation, collection_slot}};
use crate::ids::ExprId;
use crate::heap_strings::{Modes, expression_modes};
use std::{collections::{BTreeMap, BTreeSet}, rc::Rc};

#[derive(Clone, Debug, Eq, PartialEq, Ord, PartialOrd)]
pub enum Location {
    Buffer(ExprId),
    Local(u64, usize),
    Ivar(u64, String),
    Saved(u64, String),
}

impl Location {
    pub(crate) fn read(&self, state: &State) -> R<Value> {
        let value = match self {
            Self::Buffer(id) => {
                let key = Value::Dynamic { id: *id, types: Types::BYTES };
                return Ok(state.resolve_alias(&key).clone());
            }
            Self::Local(id, index) => state.heap.get(id).and_then(|o| o.data.get(*index)),
            Self::Saved(id, name) => state.world_ivars.get(&Value::Saved(*id)).and_then(|fields| fields.get(name)),
            Self::Ivar(id, name) => state.heap.get(id).and_then(|o| o.ivars.get(name)),
        };
        Ok(value.ok_or("iterator lost a carried location")?.clone())
    }

    pub(crate) fn write(&self, state: &mut State, value: Value) -> R<()> {
        match self {
            Self::Buffer(id) => {
                *state = state.put_alias(Value::Dynamic { id: *id, types: Types::BYTES }, value)?;
            }
            Self::Local(id, index) => state.write_frame_slot(&Value::Local(*id), *index, value)?,
            Self::Saved(id, name) => {
                state.world_ivars.entry(Value::Saved(*id)).or_default().insert(name.clone(), value);
            }
            Self::Ivar(id, name) => *state = state.write(&Value::Local(*id), name, value)?,
        }
        Ok(())
    }
}

// A branch records type refinements in the same table as mutations.
// Only forget a refinement when the original operand still has exactly
// the same runtime value. Inspect the end of the chain to detect writes
// through the narrowed reference.
fn unchanged_operand(state: &State, value: &Value) -> bool {
    if !state.aliases.contains_key(value) { return true; }
    match (value, state.resolve_alias(value)) {
        (Value::Dynamic { id, types }, Value::Dynamic { id: refined, types: subset }) =>
            id == refined && subset.subset(*types),
        (Value::Dynamic { types, .. }, Value::Nil) => types.contains(Types::NIL),
        (Value::Dynamic { types: Types::BOOL, .. }, Value::Bool(_)) => true,
        _ => false,
    }
}

#[derive(Clone, Copy)]
struct Domain {
    types: Types,
    modes: Modes,
    shape: Option<live::Shape>,
}

// A virtual field has a stable owner, but neither its payload nor its
// existence has to be known at the loop header. An absent field reads nil.
struct Field {
    domain: Domain,
    initial: Value,
    presence: Option<Value>,
}

#[derive(Default)]
pub(crate) struct Changes {
    pub visits: Option<u64>,
    pub(crate) frozen_strings: BTreeSet<u64>,
    slots: BTreeMap<Location, Field>,
    collections: BTreeMap<u64, Types>,
    records: BTreeMap<u64, Option<BTreeMap<Vec<u8>, Types>>>,
    trees: BTreeMap<u64, crate::arrays::objects::tree::Schema>,
}

// A candidate bound to an allocation in a previous invocation cannot
// retain local IDs, existing elements or links into that invocation's arena.
#[derive(Clone, Debug)]
pub(crate) enum CollectionHint {
    Children(Box<crate::arrays::objects::tree::Schema>),
    Record { prefix: Vec<(Rc<str>, Types)>, values: Types, keys: BTreeMap<Vec<u8>, Types> },
}

impl CollectionHint {
    fn prefix(m: &Machine, id: u64) -> Option<Vec<(Rc<str>, Types)>> {
        let o = m.state.heap.get(&id)?;
        if o.kind != "Hash" || o.pairs.is_empty() { return None; }
        o.pairs.iter().map(|(key, item)| {
            let Value::Symbol(name) = key else { return None };
            Some((name.clone(), expr::types(&m.resolve(item))?))
        }).collect()
    }

    fn local(m: &Machine, id: u64) -> bool {
        m.native_frame.as_ref().is_some_and(|f| id >= f.first_local)
            && !m.state.runtime_arrays.contains_key(&id) && !m.state.runtime_hashes.contains_key(&id)
            && !m.state.frozen.contains(&id) && !m.state.escaped_arrays.contains(&id)
            && !m.state.aliases.contains_key(&Value::Local(id))
            && m.state.heap.get(&id).is_some_and(|o| o.kind == o.class && o.ivars.is_empty()
                && o.site.is_empty() && o.data.is_empty() && o.default == Value::Nil)
    }

    pub(crate) fn bind(&self, m: &Machine, id: u64, changes: &mut Changes) -> bool {
        if !Self::local(m, id) || changes.collections.contains_key(&id) { return false; }
        match self {
            Self::Children(schema) => {
                let o = &m.state.heap[&id];
                if o.kind != "Array" || !o.pairs.is_empty() { return false; }
                changes.collections.insert(id, Types::INSTANCE);
                changes.trees.insert(id, (**schema).clone());
            }
            Self::Record { prefix, values, keys } => {
                if Self::prefix(m, id).as_ref() != Some(prefix) { return false; }
                changes.collections.insert(id, *values);
                changes.records.insert(id, Some(keys.clone()));
            }
        }
        true
    }
}

impl Changes {
    pub(crate) fn hints(&self, m: &Machine) -> Option<Vec<(u64, CollectionHint)>> {
        self.collections.iter().map(|(&id, &items)| {
            if !CollectionHint::local(m, id) { return None; }
            let hint = if items == Types::INSTANCE {
                let schema = self.trees.get(&id)?;
                if schema.linked() || schema.clone().into_contract().is_err() { return None; }
                CollectionHint::Children(Box::new(schema.clone()))
            } else {
                let prefix = CollectionHint::prefix(m, id)?;
                let keys = self.records.get(&id)?.as_ref()?.clone();
                if !prefix.iter().all(|(_, ty)| ty.subset(items)) { return None; }
                CollectionHint::Record { prefix, values: items, keys }
            };
            Some((id, hint))
        }).collect()
    }

    pub(crate) fn tree(id: u64, schema: crate::arrays::objects::tree::Schema) -> Self {
        let mut changes = Self::default();
        changes.collections.insert(id, Types::INSTANCE);
        changes.trees.insert(id, schema);
        changes
    }

    pub(crate) fn empty_hash(id: u64) -> Self {
        Self::scalar_collector(id)
    }

    pub(crate) fn scalar_collector(id: u64) -> Self {
        let mut changes = Self::default();
        changes.collections.insert(id, Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL));
        changes
    }

    pub(crate) fn tree_ids(&self) -> impl Iterator<Item = u64> + '_ { self.trees.keys().copied() }

    pub(crate) fn has_collections(&self) -> bool { !self.collections.is_empty() }

    pub(crate) fn observe(&mut self, m: &Machine, entry: &State, plan: &Plan, each: Option<ExprId>) {
        self.visits = Some(plan.instruction_visits);
        for node in &plan.nodes {
            let Node::Exit(exit) = node else { continue };
            // A destructive String operation changes the version named by
            // all aliases, even when no captured local was reassigned.
            if let Some(scope) = each.filter(|_| !entry.aliases.ptr_eq(&exit.state.aliases)) {
                let arena = m.expressions.borrow();
                for (key, value) in exit.state.aliases.iter() {
                    // Collect first reads across all paths. Discovering one
                    // snapshot at a time during exit projection would replay
                    // the entire loop for every distinct branch.
                    if let Value::Saved(id) = key {
                        if !entry.aliases.contains_key(key) && m.world.objects.get(id)
                            .is_some_and(|o| o["kind"] == "String" && o["frozen"] == true)
                        {
                            self.frozen_strings.insert(*id);
                        }
                        continue;
                    }
                    let Value::Dynamic { id, types: Types::BYTES } = key else { continue };
                    if *id < scope && !entry.aliases.contains_key(key) && key != value
                        && expr::types(value) == Some(Types::BYTES)
                        && super::private_string(&arena, key, 0, &[], 0)
                        && !crate::string_mutability::shared(m, key)
                        && !crate::string_mutability::freeze_snapshot(&arena, key, value)
                    {
                        let field = self.slots.entry(Location::Buffer(*id)).or_insert_with(|| Field {
                            initial: key.clone(),
                            presence: None,
                            domain: Domain { types: Types::BYTES, modes: expression_modes(&arena, key, 32), shape: None },
                        });
                        field.domain.modes = field.domain.modes.union(
                            expression_modes(&arena, exit.state.resolve_alias(key), 32));
                    }
                }
            }
            for (id, before) in &entry.heap {
                let Some(after) = exit.state.heap.get(id) else { continue };
                if std::rc::Rc::ptr_eq(before, after) || before == after { continue; }
                match before.kind.as_str() {
                    "Frame" => {
                        for (index, (old, new)) in before.data.iter().zip(&after.data).enumerate() {
                            if old != new && matches!(crate::capture::slot(entry, *id, 0, index), Ok(Some((_, None)))) {
                                self.record(m, &exit.state, Location::Local(*id, index), Some(old), new);
                            }
                        }
                    }
                    "Instance" | "StringScanner" => {
                        for (name, new) in &after.ivars {
                            let old = before.ivars.get(name);
                            if old != Some(new) {
                                self.record(m, &exit.state, Location::Ivar(*id, name.clone()), old, new);
                            }
                        }
                    }
                    "Hash" | "Array" if before.class == before.kind && before.ivars.is_empty()
                        && (before.pairs.is_empty() || before.kind == "Hash" && before.site.is_empty()
                            && before.pairs.iter().all(|(key, value)| matches!(key, Value::Symbol(_))
                                && expr::types(value).is_some_and(|ty| ty.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL)))))
                        && before.default == Value::Nil
                        && (before.data.is_empty() || before.kind == "Array"
                            && after.data.starts_with(&before.data))
                        && !entry.frozen.contains(id) && !entry.escaped_arrays.contains(id)
                        && !entry.runtime_arrays.contains_key(id) && !entry.runtime_hashes.contains_key(id)
                        && (before.pairs != after.pairs || before.data != after.data) => {
                        // Entries overwritten on every backedge are still visible
                        // on the first trip and when the loop never runs.
                        let items = after.data.iter().chain(before.pairs.iter().chain(&after.pairs).map(|(_, value)| value));
                        // Keep the keys of a symbol record populated before
                        // a loop. Its header may later be published as an
                        // instance variable. The ordered pass checks stores
                        // against this proposal, including intermediate ones.
                        if !before.pairs.is_empty() {
                            let record = self.records.entry(*id).or_insert_with(|| Some(BTreeMap::new()));
                            for (key, value) in before.pairs.iter().chain(&after.pairs) {
                                let Some(keys) = record.as_mut() else { break };
                                let known = crate::runtime_hashes::indexed_key(&m.expressions.borrow(), key);
                                let Some((key, ty)) = known.zip(expr::types(value)) else { *record = None; break };
                                keys.entry(key).or_insert(Types::NIL).0 |= ty.0;
                                if keys.len() > crate::heap_regions::INDEX_LIMIT { *record = None; break; }
                            }
                        }
                        let domain = self.collections.entry(*id).or_insert(Types(0));
                        for item in items {
                            if let Some(ty) = expr::types(item) { *domain = domain.union(ty); }
                            else if before.kind == "Array" && matches!(item, Value::Local(_)) {
                                self.trees.entry(*id).or_default().observe(m, &exit.state, if before.data.contains(item) { 0 } else { entry.next_id }, item);
                                *domain = domain.union(Types::INSTANCE);
                            }
                        }
                    }
                    _ => {}
                }
            }
            for (owner, fields) in &exit.state.world_ivars {
                let Value::Saved(id) = owner else { continue };
                if entry.forbidden_saved_reads.contains(owner) { continue; }
                let Some(object) = m.world.objects.get(id) else { continue };
                if object["kind"] != "Instance" { continue; }
                for (name, new) in fields {
                    let previous = entry.world_ivars.get(owner).and_then(|old| old.get(name));
                    if previous == Some(new) { continue; }
                    let initial = match previous {
                        Some(value) => Some(value.clone()),
                        None => match object["ivars"].get(name) {
                            None => None,
                            Some(raw) => match m.world.decode(raw) {
                                Ok(value) => Some(value),
                                Err(_) => continue,
                            },
                        },
                    };
                    self.record(m, &exit.state, Location::Saved(*id, name.clone()), initial.as_ref(), new);
                }
            }
        }
    }

    fn record(&mut self, m: &Machine, exit: &State, location: Location, old: Option<&Value>, new: &Value) {
        let presence = old.map_or(Value::Bool(false), slot_presence);
        let initial = old.map_or(Value::Nil, |v| m.resolve(slot_value(v)));
        if presence == Value::Bool(true) {
            if initial == *new { return; }
            // Restoring the same buffer after a nested call can write a newer
            // version of the String back to the field. Only its contents vary.
            if expr::types(&initial) == Some(Types::BYTES)
                && old.is_some_and(|old| exit.resolve_alias(old) == exit.resolve_alias(new))
            {
                return;
            }
        }
        let new = slot_value(new);
        if let (Some(a), Some(b)) = (expr::types(&initial), expr::types(new)) {
            let domain = a.union(b);
            if domain.subset(Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT))
                || domain.subset(Types::INSTANCE.union(Types::NIL))
            {
                let arena = m.expressions.borrow();
                let shape = live::shape(&arena, &initial).or_else(|| live::shape(&arena, new));
                let field = self.slots.entry(location).or_insert_with(|| Field {
                    domain: Domain {
                        types: a, shape, modes: expression_modes(&arena, &initial, 32),
                    },
                    initial,
                    presence: (presence != Value::Bool(true)).then_some(presence),
                });
                field.domain.types = field.domain.types.union(b);
                field.domain.shape = field.domain.shape.or(shape);
                field.domain.modes = field.domain.modes.union(expression_modes(&arena, new, 32));
            }
        }
    }

    // Source loops widen integer intervals independently. Discover
    // the same write locations as ordered collection blocks, then let that
    // widening prove each value at all latches and exits.
    pub(crate) fn loop_locations(&self, home: u64) -> impl Iterator<Item = Location> + '_ {
        self.slots.iter().filter_map(move |(location, field)| {
            // The current frame has its own live register vector. Other
            // lexical frames are accessed through their capture locations.
            match location {
                Location::Buffer(_) if field.domain.types == Types::BYTES => return Some(location.clone()),
                Location::Ivar(..) => {}
                Location::Local(id, _) if *id != home => {}
                _ => return None,
            }
            (field.presence.is_none()
                && field.domain.types.subset(Types::INT.union(Types::BOOL).union(Types::OPTIONAL_BYTES)))
                .then(|| location.clone())
        })
    }

    // A later trip can expose a second collector behind a test on
    // the first one. Preserve previously bound scalar parameters. Only
    // storage owned by a caller can be lifted out of this callback.
    pub(super) fn extend_collections(mut self, m: &mut Machine, carry: &mut Carry) -> R<bool> {
        self.collections.retain(|id, _| m.state.heap.contains_key(id)
            && !m.state.runtime_arrays.contains_key(id) && !m.state.runtime_hashes.contains_key(id));
        if self.collections.is_empty() { return Ok(false); }
        for (&id, items) in &self.collections {
            if m.source_loop.as_ref().is_some_and(|outer| id < outer.first_local)
                && items.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL))
                && m.state.heap[&id].kind == "Array"
            { return Err(crate::builtins::Failure::NeedArrayPromotion(id)); }
        }
        self.slots.clear();
        let extra = self.prepare(m)?;
        carry.add_storage(extra);
        Ok(true)
    }

    pub(crate) fn prepare_collections(mut self, m: &mut Machine) -> R<Vec<Action>> {
        // The source loop supplies its own parameters for scalar locations.
        self.slots.clear();
        Ok(self.prepare(m)?.before)
    }

    pub(super) fn prepare(mut self, m: &mut Machine) -> R<Carry> {
        let mut carry = Carry::default();
        let mut allocations = Vec::new();
        for (id, items) in self.collections {
            let rows = items == Types::ARRAY && m.state.heap[&id].kind == "Array"
                && m.state.heap[&id].data.iter().all(|v| crate::runtime_hashes::capture_list(m, &m.resolve(v)));
            if items == Types(0) || !rows && items != Types::INSTANCE && !items.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL)) {
                return Err(format!("iterator collector {} {id} needs represented items ({items:?}); at {}",m.state.heap[&id].kind, crate::analysis_limits::stack(m)).into());
            }
            if m.state.heap[&id].kind == "Array" {
                // Preserve the initial prefix even on a zero-trip loop. A
                // String already reachable through the Array must keep its
                // shared identity, not a second private loop-carried buffer.
                let mut prefix: Vec<_> = m.state.heap[&id].data.iter().map(|item| m.resolve(item)).collect();
                let (event, array) = collection_slot(m, Types::ARRAY, Some(items));
                if items == Types::INSTANCE {
                    self.trees.remove(&id).ok_or("collector has no instance schema")?.install(m, &array)?;
                    for item in &mut prefix {
                        *item = crate::arrays::objects::tree::pack(m, &array, item, &mut allocations, 0)?;
                    }
                }
                let row_mode = if rows {
                    let arena = m.expressions.borrow();
                    let mut modes = prefix.iter().map(|row| arena.element(row).and_then(|(_, mode)| mode));
                    modes.next().flatten().filter(|mode| modes.all(|next| next == Some(*mode)))
                } else { None };
                for item in &prefix {
                    if rows { crate::runtime_hashes::publish_captures(m, item); }
                    if !expr::types(item).is_some_and(|types| types.subset(items)) {
                        return Err("iterator collector needs a represented initial element".into());
                    }
                    if let Value::Dynamic { id, types: Types::BYTES } = item {
                        self.slots.remove(&Location::Buffer(*id));
                    }
                    crate::runtime_hashes::mark_escape(m, item);
                    crate::heap_strings::store(m, crate::heap_strings::Slot::Array, item);
                }
                let regions = if rows {
                    // A promoted prefix can include pre-existing captures.
                    // Only promise freshness when all of it was allocated
                    // after the callback saved its subject.
                    let first = m.stack.iter().rev().find_map(|frame| match &frame.return_to {
                        crate::machine::ReturnTo::RegexpSubstitution(sub) => sub.snapshot(),
                        _ => None,
                    }).filter(|saved| prefix.iter().all(|row|
                        matches!(row, Value::Dynamic { id, .. } if id > saved)))
                        .map(|saved| crate::ids::ExprId(saved.0 + 1))
                        // Outside a substitution, retain the allocation bound
                        // of this activation for the projected write check.
                        .or_else(|| m.native_frame.as_ref()
                            .map(|frame| crate::ids::ExprId(frame.first_expression as u32))
                            .filter(|first| prefix.iter().all(|row|
                                matches!(row, Value::Dynamic { id, .. } if id >= first))))
                        .unwrap_or(crate::ids::ExprId(0));
                    crate::heap_regions::Regions::string_rows(row_mode, first)
                } else { crate::heap_regions::Regions::writable_array(items) };
                allocations.push(Allocation::Array { event, items: prefix, frozen: false });
                carry.arrays.push(array.clone());
                m.expressions.borrow_mut().set_heap_regions(&array, regions);
                m.state.runtime_arrays.insert(id, array);
            } else {
                let keys = self.records.get(&id).and_then(Option::as_ref);
                let contract = keys.and_then(|keys| crate::arrays::objects::tree::record_contract(m, id, keys));
                let domain = contract.as_ref().and_then(|r| r.whole.values(Types::HASH)).unwrap_or(items.union(Types::NIL));
                let (event, hash) = collection_slot(m, Types::HASH, Some(domain));
                let prefix = m.state.heap[&id].clone();
                let mut pairs = Vec::with_capacity(prefix.pairs.len());
                if !prefix.pairs.is_empty() {
                    let regions = contract.unwrap_or_else(|| {
                        let mut regions = crate::heap_regions::Regions::decoded_tree(
                            domain, Types::SYMBOL.union(Types::OPTIONAL_BYTES),
                        );
                        if let Some(keys) = keys { regions.index_values(keys, None); }
                        regions
                    });
                    m.expressions.borrow_mut().set_heap_regions(&hash, regions);
                    for (key, item) in &prefix.pairs {
                        let value = m.resolve(item);
                        if !matches!(key, Value::Symbol(_)) || !expr::types(&value).is_some_and(|t| t.subset(items)) {
                            return Err("iterator Hash prefix is outside its domain".into());
                        }
                        if let Value::Dynamic { id, types: Types::BYTES } = &value {
                            self.slots.remove(&Location::Buffer(*id));
                        }
                        crate::runtime_hashes::mark_escape(m, &value);
                        crate::heap_strings::store(m, crate::heap_strings::Slot::Hash, &value);
                        pairs.push(crate::runtime_hashes::pair(m, key.clone(), value));
                    }
                }
                allocations.push(Allocation::Hash { event, pairs, types: Types::HASH, frozen: false });
                m.state.runtime_hashes.insert(id, hash);
            }
        }
        if !allocations.is_empty() { carry.before.push(Action::Materialize { allocations }); }
        carry.slots = self.slots;
        if !carry.slots.is_empty() { carry.initialize(m)?; }
        Ok(carry)
    }
}

fn operand(m: &Machine, event: u32, field: usize, domain: Domain, shared_heap_read: bool) -> R<Value> {
    let Domain { types, modes, shape } = domain;
    if types.contains(Types::INSTANCE) && (!types.subset(Types::INSTANCE.union(Types::NIL)) || shape.is_none()) {
        return Err("iterator needs a stable instance layout".into());
    }
    let mut arena = m.expressions.borrow_mut();
    let value = arena.fresh(Expr::HandlerValue {
        event, field: field.try_into().map_err(|_| "too many iterator state slots")?,
        joined_string: false, shared_heap_read, encoding: modes.singleton(),
        modes: types.contains(Types::BYTES).then_some(modes), element: None,
    }, types);
    if let Some(shape) = shape { live::bind(&mut arena, &value, shape); }
    if types == Types::INT {
        // check_integers discharges this assumption on every outgoing edge.
        return Ok(arena.apply(expr::PureOp::BoundedInteger {
            low: crate::integer_limits::MINIMUM as i64, high: crate::integer_limits::MAXIMUM as i64,
        }, vec![value], types));
    }
    Ok(value)
}

const PRESENCE: Domain = Domain { types: Types::BOOL, modes: Modes::EMPTY, shape: None };

impl Field {
    // Keep the two projections independent. Unobserved presence can be
    // removed by dead-value elimination, including its initialization.
    fn bind(&self, m: &Machine, location: &Location, event: u32, values: &mut Vec<Value>, source: Option<u32>) -> R<Value> {
        let private = matches!(location, Location::Buffer(_));
        let mut project = |domain: Domain, initial: &Value| -> R<Value> {
            let index = values.len();
            let value = operand(m, event, index, domain, !private)?;
            values.push(match source {
                Some(from) => operand(m, from, index, domain, !private)?,
                None => initial.clone(),
            });
            Ok(value)
        };
        let value = project(self.domain, &self.initial)?;
        if private {
            // Give the current contents a private identity for the next
            // symbolic append. All caller aliases still use the same slot.
            Ok(m.expressions.borrow_mut().fresh_copy(value))
        } else if let Some(presence) = &self.presence {
            Ok(slot(value, project(PRESENCE, presence)?).expect("symbolic field presence"))
        } else {
            Ok(value)
        }
    }
}

#[derive(Default)]
pub(super) struct Carry {
    pub before: Vec<Action>,
    pub arrays: Vec<Value>,
    event: u32,
    slots: BTreeMap<Location, Field>,
}

impl Carry {
    pub(super) fn add_storage(&mut self, storage: Self) {
        // Widening can replace the initial scalar transfer on the next
        // retry. Keep it last, after all of the collector allocations.
        debug_assert!(!storage.has_fields());
        let at = self.before.len() - usize::from(self.has_fields());
        self.before.splice(at..at, storage.before);
        self.arrays.extend(storage.arrays);
    }

    fn initialize(&mut self, m: &mut Machine) -> R<()> {
        self.event = m.expressions.borrow().nodes.len() as u32;
        let mut values = vec![];
        // A literal may have a known encoding while a shared HandlerValue
        // holding it can alias a retagged string. Start with the guarantee
        // of the actual loop operand so that this alone needs no retry.
        let shared_retags = m.expressions.borrow().shared_string_retags;
        for (location, field) in &mut self.slots {
            if !matches!(location, Location::Buffer(_)) {
                if shared_retags && field.domain.types.contains(Types::BYTES) {
                    field.domain.modes = Modes::ALL;
                }
                crate::runtime_hashes::mark_escape(m, &field.initial);
            }
            // A zero-trip loop retains the original reference and presence.
            let input = field.bind(m, location, self.event, &mut values, None)?;
            location.write(&mut m.state, input)?;
        }
        self.before.push(Action::HandlerValues { event: self.event, values });
        m.reload()?;
        Ok(())
    }

    pub fn has_fields(&self) -> bool { !self.slots.is_empty() }

    // The first trip through "previous = current; current = item" can
    // observe only nil for previous. Feed the ordered exits back to the
    // header until every field is closed under the block. This grows a
    // finite set of locations and type bits and only forgets encodings.
    // Neither a back-edge value nor its presence replaces the entry value.
    pub fn widen(&mut self, m: &mut Machine, entry: &State, plan: &Plan, scope: Option<ExprId>) -> R<bool> {
        let initialized = self.has_fields();
        let mut next = Changes::default();
        // Shared rows enter ordered iteration without a pure discovery
        // pass. Include changes to pre-existing String buffers on entry.
        next.observe(m, entry, plan, scope.filter(|_| !initialized));
        let mut changed = false;
        for (location, observed) in next.slots {
            if let Some(field) = self.slots.get_mut(&location) {
                let types = field.domain.types.union(observed.domain.types);
                field.domain.shape = field.domain.shape.or(observed.domain.shape);
                changed |= types != field.domain.types;
                field.domain.types = types;
                let modes = field.domain.modes.union(observed.domain.modes);
                changed |= modes != field.domain.modes;
                field.domain.modes = modes;
            } else {
                self.slots.insert(location, observed);
                changed = true;
            }
        }
        // The probe may have seen only the first iteration. A fixed
        // encoding must also hold after every path through the loop body.
        for (location, field) in &mut self.slots {
            if !matches!(location, Location::Buffer(_)) || field.domain.modes == Modes::ALL { continue; }
            for node in &plan.nodes {
                let Node::Exit(exit) = node else { continue };
                let modes = expression_modes(&m.expressions.borrow(), &location.read(&exit.state)?, 32);
                let joined = field.domain.modes.union(modes);
                changed |= joined != field.domain.modes;
                field.domain.modes = joined;
            }
        }
        if changed {
            // Only the stable transfer is emitted. Keep any collection
            // allocations that precede the initial scalar assignments.
            if initialized {
                debug_assert!(matches!(self.before.last(), Some(Action::HandlerValues { .. })));
                self.before.pop();
            }
            self.initialize(m)?;
        }
        Ok(changed)
    }

    // Snapshot the inputs before executing the block. A result or exception
    // message can still use the old values after the parallel assignment.
    pub fn enter(&self, child: &mut Machine, argument: &mut Value) -> R<Option<Action>> {
        let store_argument = self.before.iter().any(|action| matches!(action, Action::Materialize { .. }))
            && expr::types(argument) == Some(Types::BYTES);
        if !store_argument && self.slots.is_empty() { return Ok(None); }
        let event = child.expressions.borrow().nodes.len() as u32;
        let mut values = Vec::new();
        for (location, field) in &self.slots {
            let input = field.bind(child, location, event, &mut values, Some(self.event))?;
            location.write(&mut child.state, input)?;
        }
        if store_argument {
            let modes = expression_modes(&child.expressions.borrow(), argument, 32);
            let input = operand(child, event, values.len(), Domain { types: Types::BYTES, modes, shape: None }, true)?;
            values.push(std::mem::replace(argument, input));
            crate::runtime_hashes::mark_escape(child, argument);
            // Saving the block argument does not change its current tag.
            // Keep the input contract as a predicate on this iteration's
            // snapshot. Alias writes invalidate it via string_replace.
            if modes.singleton().is_some() && child.expressions.borrow().shared_string_retags {
                child.state.assume(crate::heap_strings::tag_observation(argument), true);
            }
        }
        Ok(Some(Action::HandlerValues { event, values }))
    }

    pub fn check_integers(&self, m: &Machine, entry: &State, plan: &Plan) -> R<()> {
        for (location, Field { domain, initial, .. }) in &self.slots {
            if domain.types != Types::INT { continue; }
            let Value::Dynamic { id, .. } = location.read(entry)? else {
                return Err("iterator integer input missing".into());
            };
            let outputs = plan.nodes.iter().filter_map(|node| match node {
                Node::Exit(exit) => Some(location.read(&exit.state)),
                _ => None,
            }).collect::<R<Vec<_>>>()?;
            m.expressions.borrow().ordered_integer(initial, id, &outputs)
                .ok_or("iterator integer updates exceed the proven range")?;
        }
        Ok(())
    }

    // A break or nonlocal return may return the buffer itself. Refer to
    // the caller's slot after the transfer so later writes stay visible.
    pub fn returned_buffer(&self, m: &Machine, exit: &crate::plan::Exit) -> R<Option<Value>> {
        let Completion::Control(Value::Transfer { value, .. }) = &exit.completion else { return Ok(None) };
        for location in self.slots.keys() {
            if matches!(location, Location::Buffer(_)) && &location.read(&exit.state)? == exit.state.resolve_alias(value) {
                return Ok(Some(location.read(&m.state)?));
            }
        }
        Ok(None)
    }

    pub fn leave(&self, m: &mut Machine, entry: &State, state: &mut State, first: usize) -> R<Option<Action>> {
        let mut values = Vec::new();
        for (location, Field { domain, presence, .. }) in &self.slots {
            let field = location.read(state)?;
            let value = slot_value(&field).clone();
            if matches!(location, Location::Buffer(_)) {
                if state.escaped_bytes.iter().chain(&state.frozen_bytes)
                    .any(|other| state.resolve_alias(other) == &value)
                {
                    return Err("iterator exposes a private String version".into());
                }
                // Two independent slots cannot preserve a newly acquired
                // alias across subsequent mutations.
                for other in self.slots.keys() {
                    if other != location && state.resolve_alias(slot_value(&other.read(state)?)) == &value {
                        return Err("iterator creates an alias to a carried String".into());
                    }
                }
            }
            if !expr::types(&value).is_some_and(|ty| ty.subset(domain.types))
                || !expression_modes(&m.expressions.borrow(), &value, 32).subset(domain.modes)
                || (value != Value::Nil && live::shape(&m.expressions.borrow(), &value) != domain.shape)
                || !unchanged_operand(state, &value)
            {
                return Err("iterator state escapes its carried domain".into());
            }
            if matches!(&value, Value::Dynamic { id, .. } if (id.0 as usize) < first) {
                crate::runtime_hashes::mark_escape(m, &value);
            }
            values.push(value);
            if presence.is_some() {
                values.push(slot_presence(&field));
            } else if slot_presence(&field) != Value::Bool(true) {
                return Err("iterator lost a required field".into());
            }
            if !matches!(location, Location::Buffer(_)) { location.write(state, location.read(entry)?)?; }
        }
        // Ruby reads follow aliases. Saving and restoring a reference can
        // replace a stale handle with the caller's current handle.
        let restored = |state: &State, old: &Value, new: &Value| {
            old != new && (m.resolve(old) == *new || (expr::types(old) == Some(Types::BYTES)
                && state.resolve_alias(old) == state.resolve_alias(new)))
        };
        for (id, before) in &entry.heap {
            if before.kind != "Instance" { continue; }
            for (name, old) in &before.ivars {
                if let Some(new) = state.heap.get(id).and_then(|o| o.ivars.get(name)) {
                    if restored(state, old, new) {
                        *state = state.write(&Value::Local(*id), name, old.clone())?;
                    }
                }
            }
        }
        if !entry.world_ivars.ptr_eq(&state.world_ivars) {
            for (owner, fields) in &entry.world_ivars {
                for (name, old) in fields {
                    let Some(new) = state.world_ivars.get(owner).and_then(|o| o.get(name)) else { continue };
                    if restored(state, old, new) {
                        state.world_ivars.get_mut(owner).unwrap().insert(name.clone(), old.clone());
                    }
                }
            }
        }
        for location in self.slots.keys() {
            if matches!(location, Location::Buffer(_)) { location.write(state, location.read(entry)?)?; }
        }
        Ok((!values.is_empty()).then_some(Action::HandlerValues { event: self.event, values }))
    }
}
