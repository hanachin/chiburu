//! Logical input requirements at a scheduler boundary. A proposal is never
//! a proof: replay checks every store, and exits still have to agree after
//! the represented outputs have been removed. No Wasm slot numbers here.
use crate::{
    arrays::objects::live, builtins::Failure,
    expr::{self, Types}, heap_strings::{Modes, expression_modes},
    ids::ExprId, instance_projection::{slot_presence, slot_value},
    machine::Machine, plan::{Node, Plan}, state::{Instance, State}, value::Value,
};
use std::{collections::{BTreeMap, BTreeSet, HashSet}, rc::Rc};

type R<T> = Result<T, Failure>;

/// Compare states after the owner has projected away private temporaries.
/// A change of binding is distinct from a mutation of the same object.
/// All comparisons retain the zero-trip state and exceptional successors.
pub(crate) struct Transition<'a> {
    entry: &'a State,
    exit: &'a State,
}

impl<'a> Transition<'a> {
    pub(crate) fn new(entry: &'a State, exit: &'a State) -> Self { Self { entry, exit } }

    pub(crate) fn mutations(&self) -> impl Iterator<Item = (&'a u64, &'a Instance, &'a Instance)> {
        let Self { entry, exit } = *self;
        entry.heap.iter().filter_map(move |(id, before)| {
            let after = exit.heap.get(id)?;
            if Rc::ptr_eq(before, after) || before == after { return None; }
            Some((id, before.as_ref(), after.as_ref()))
        })
    }

    pub(crate) fn unchanged(&self) -> bool { self.entry == self.exit }

    /// The consumer supplies its value transport proof. No other heap
    /// mutation, including a new alias or changed capture, is discharged.
    pub(crate) fn fields_only(&self, accepts: impl Fn(&Value, &Value) -> bool) -> bool {
        if self.unchanged() { return true; }
        if self.entry.heap.len() != self.exit.heap.len() { return false; }
        let mut projected = self.exit.clone();
        for (id, old) in &self.entry.heap {
            let Some(new) = self.exit.heap.get(id) else { return false };
            if Rc::ptr_eq(old, new) { continue; }
            if !old.ivars.keys().eq(new.ivars.keys()) { return false; }
            if old == new { continue; }
            if old.kind != "Instance" || !old.ivars.values().zip(new.ivars.values())
                .all(|(a, b)| accepts(a, b)) { return false; }
            let mut shape = new.as_ref().clone();
            shape.ivars.clone_from(&old.ivars);
            if &shape != old.as_ref() { return false; }
            projected.heap.insert(*id, old.clone());
        }
        &projected == self.entry
    }

    pub(crate) fn differences(&self) -> Vec<&'static str> {
        let mut result = Vec::new();
        macro_rules! compare {
            ($($name:literal => $($part:ident),+;)+) => {
                // A new State component also needs a diagnostic.
                let State { $($($part: _,)+)+ } = self.entry;
                $(if $(self.entry.$part != self.exit.$part)||+ { result.push($name); })+
            }
        }
        compare! {
            "heap" => heap;
            "identity" => next_id;
            "shared Arrays" => runtime_arrays;
            "Array contents" => array_contents;
            "shared Hashes" => runtime_hashes;
            "escaped Strings" => escaped_bytes;
            "escaped Arrays" => escaped_arrays;
            "frozen Arrays" => frozen_arrays;
            "frozen objects" => frozen;
            "frozen strings" => frozen_bytes;
            "captured values" => capture_cells, capture_slots, captures;
            "environment" => env, env_presence;
            "saved objects" => world_ivars, forbidden_saved_reads;
            "code" => code;
            "aliases" => aliases;
            "exceptions" => exception_pointers, exception_causes;
            "assumptions" => assumptions;
            "String writes" => string_write_end;
        }
        result
    }
}

/// An empty key set is a valid loop input only when the complete body,
/// including nested callbacks and called functions, cannot grow it.
/// Unresolved calls and writes through possible aliases invalidate it.
pub(crate) fn preserves_empty_tables(m: &Machine, plan: &Plan, first: usize) -> bool {
    crate::hash_read_facts::Insertions::from_body(plan, first)
        .and_then(|writes| writes.reachable(&m.recursive_methods.borrow().functions))
        .is_some_and(|keys| keys.is_empty())
}

/// A freeze of a pre-existing, private string needs one stable reference
/// before the first iteration. Capture its identity, never a frozen flag:
/// the actual freeze stays at the original program point, possibly on no trip.
pub(crate) fn freeze_inputs(plan: &Plan, first: usize) -> Vec<Value> {
    let mut inputs = indexmap::IndexSet::new();
    let arena = plan.expressions.borrow();
    for node in &plan.nodes {
        crate::string_mutability::visit_freezes(node, |value, event| {
            let Value::Dynamic { id, types: Types::BYTES } = value else { return };
            if (id.0 as usize) < first {
                if event.is_some() { inputs.insert(value.clone()); }
                return;
            }
            // A nested loop may already have captured the same reference.
            // Move the capture out once per enclosing loop, stopping at
            // the loop which actually creates the String.
            if let expr::Expr::Snapshot { value: source, frozen: false, .. } = &arena.nodes[id.0 as usize] {
                if matches!(source, Value::Dynamic { id, types: Types::BYTES } if (id.0 as usize) < first)
                    && plan.nodes.iter().any(|node| matches!(node, Node::Exit(exit)
                        if exit.state.aliases.get(source) == Some(value) && exit.state.escaped_bytes.contains(value)))
                {
                    inputs.insert(source.clone());
                }
            }
        });
    }
    inputs.into_iter().collect()
}

pub(crate) fn bind_freeze_inputs(m: &mut Machine, values: Vec<Value>) -> R<Vec<crate::runtime_hashes::Action>> {
    let mut before = Vec::new();
    for value in values {
        if m.resolve(&value) != value || crate::string_mutability::shared(m, &value) {
            return Err("loop freeze input no longer names its original String".into());
        }
        let (pointer, action) = crate::predicate_values::snapshot(m, value.clone())?;
        m.expressions.borrow_mut().note_string_escape(&pointer);
        m.state.escaped_bytes.insert(pointer.clone());
        m.state.aliases.insert(value, pointer);
        before.push(action);
    }
    Ok(before)
}

/// Expression dependencies that can keep an iteration-local allocation
/// observable after a return, exception or backedge.
pub(crate) fn dependencies(arena: &expr::Expressions, values: &[Value]) -> HashSet<ExprId> {
    dependencies_until(arena, values, |_, _| false)
}

fn dependencies_until(arena: &expr::Expressions, values: &[Value],
    stop: impl Fn(&expr::Expr, Types) -> bool,
) -> HashSet<ExprId> {
    let mut seen = HashSet::new();
    let mut pending = values.to_vec();
    while let Some(value) = pending.pop() {
        if let Value::Dynamic { id, types } = value {
            let node = &arena.nodes[id.0 as usize];
            if seen.insert(id) && !stop(node, types) {
                node.visit_inputs(|value| pending.push(value.clone()));
            }
        }
    }
    seen
}

pub(crate) fn project_callback_freezes(entry: &State, exit: &mut State,
    arena: &expr::Expressions, scope: Option<ExprId>, result: &Value,
) {
    if entry.frozen_bytes.ptr_eq(&exit.frozen_bytes) { return; }
    // Keep the result itself live. Neither an immediate nor a newly
    // extracted capture can expose the String header that supplied its
    // bytes, even if the result depends on a frozen MatchData subject.
    let live = crate::runtime_hashes::type_with_symbol(result).map(|_| {
        let immediate = Types::INT.union(Types::BOOL).union(Types::NIL).union(Types::SYMBOL);
        dependencies_until(arena, std::slice::from_ref(result), |node, types|
            types.0 != 0 && types.subset(immediate) || matches!(node, expr::Expr::MatchCapture { .. }))
    });
    project_freezes(entry, exit, arena, scope, live.as_ref());
}

/// Project evidence, never the freeze operation itself. Intrinsic freeze
/// facts follow the expression on every path, including the zero-trip path.
/// An allocated copy belongs to the iteration only if no outgoing operand
/// depends on it. A missing set of roots means unknown, not empty.
pub(crate) fn project_freezes(entry: &State, exit: &mut State, arena: &expr::Expressions,
    scope: Option<ExprId>, live: Option<&HashSet<ExprId>>,
) {
    if entry.frozen_bytes.ptr_eq(&exit.frozen_bytes) { return; }
    exit.frozen_bytes.retain(|value| {
        if entry.frozen_bytes.contains(value) { return true; }
        let Value::Dynamic { id, .. } = value else { return true };
        // Materialized saved strings have a separate identity check.
        if arena.saved_strings.contains(id) { return true; }
        if matches!(arena.nodes[id.0 as usize], expr::Expr::ClassName { .. })
            || arena.frozen_strings.contains(id) && matches!(arena.nodes[id.0 as usize],
                expr::Expr::Encoded { value: Value::Bytes(_), .. } | expr::Expr::HandlerValue { .. })
        {
            return false;
        }
        !scope.zip(live).is_some_and(|(scope, live)| !live.contains(id) && private_copy(arena, value, scope))
    });
}

pub(crate) fn private_copy(arena: &expr::Expressions, value: &Value, scope: ExprId) -> bool {
    use expr::{Expr, PureOp};
    let Value::Dynamic { id, .. } = value else { return false };
    if arena.saved_strings.contains(id) { return false; }
    // An interned encoding annotation has no scope of its own. The
    // allocation that supplies its bytes must belong to this iteration.
    if let Expr::Encoded { value, request_input: false, .. } = &arena.nodes[id.0 as usize] {
        return private_copy(arena, value, scope);
    }
    if arena.scopes.get(id) != Some(&scope) { return false; }
    match &arena.nodes[id.0 as usize] {
        // Captures and repetition allocate a new String on every visit,
        // including when the repetition count is one.
        Expr::Copy { .. } | Expr::MatchCapture { .. }
        | Expr::Apply { op: PureOp::StringRepeat, .. }
        | Expr::HashReadSlot { owned_string: true, .. } => true,
        Expr::Snapshot { value, .. } | Expr::KnownBytes { value, .. } => private_copy(arena, value, scope),
        _ => false,
    }
}

/// A live Symbol can select both the conversion and the destination of a
/// later store. Keep its proven spelling in the projected state. Comparing
/// those states partitions the exits by key until the last use. The key
/// itself remains a runtime value, so its identity and lookup order survive.
pub(crate) fn retain_keys(edge: &Machine, projected: &mut Machine) {
    if edge.state.assumptions.is_empty() || edge.state.assumptions.ptr_eq(&projected.state.assumptions) { return; }
    // The current frame has been pruned at the join. In a suspended
    // caller, use the registers read after the pending send. Its result
    // will replace the destination, so the old receiver is not an input.
    let top = projected.stack.len().saturating_sub(1);
    for (depth, frame) in projected.stack.iter().enumerate().rev() {
        let mut live = None;
        for (register, key) in frame.registers.iter().enumerate() {
            if !matches!(key, Value::Dynamic { types: Types::SYMBOL, .. }) { continue; }
            if depth != top {
                if projected.stack[depth + 1].destination == Some(register) { continue; }
                let mask = live.get_or_insert_with(|| edge.register_liveness(frame));
                if mask.as_ref().and_then(|l| l.after.get(frame.pc)).is_some_and(|bits| !bits.bit(register as u64)) {
                    continue;
                }
            }
            let Some((test, truth, _)) = crate::branch_facts::symbol_proof(edge, key) else { continue };
            if projected.state.assumptions.get(test) == Some(&Value::Bool(truth)) { continue; }
            projected.state.assume(test.clone(), truth);
        }
    }
}

pub(crate) fn forward(first: &Machine, other: &Machine) -> bool {
    first.same_forward_continuation(other) && Transition::new(&first.state, &other.state).unchanged()
}

#[derive(Clone, Debug, Eq, PartialEq, Ord, PartialOrd)]
pub enum Location {
    Buffer(ExprId),
    Local(u64, usize),
    Ivar(u64, String),
    Entry(u64, Rc<str>),
    Saved(u64, String),
}

impl Location {
    pub(crate) fn read(&self, state: &State) -> R<Value> {
        let value = match self {
            Self::Buffer(id) => {
                let key = Value::Dynamic { id: *id, types: Types::BYTES };
                return Ok(state.resolve_alias(&key).clone());
            }
            Self::Entry(id, name) => state.heap.get(id).and_then(|table| table.pairs.iter()
                .find(|(key, _)| matches!(key, Value::Symbol(k) if k == name)).map(|(_, value)| value)),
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
            Self::Entry(id, name) => {
                let table = Value::Local(*id);
                let position = state.object(&table)?.pairs.iter()
                    .position(|(key, _)| matches!(key, Value::Symbol(k) if k == name))
                    .ok_or("loop lost a required Hash entry")?;
                *state = state.update(&table, |o| o.pairs[position].1 = value)?;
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

// An indexed or heterogeneous record can have an invariant key set and
// mutable values. Leave unrelated children at their original identities.
// Each access still executes Ruby's normal key and dispatch checks.
pub(crate) fn field_table(table: &Instance) -> bool {
    table.kind == "Hash" && table.class == "Hash" && !table.pairs.is_empty()
        && table.default == Value::Nil && table.ivars.is_empty() && table.data.is_empty()
        && table.pairs.iter().all(|(k, _)| matches!(k, Value::Symbol(_)))
        && crate::hash_keys::covers_symbol_entries(table)
}

#[derive(Clone, Copy)]
pub(crate) struct Domain {
    pub(crate) types: Types,
    pub(crate) modes: Modes,
    pub(crate) shape: Option<live::Shape>,
    pub(crate) collection: Option<crate::heap_regions::Domains>,
}

// Carry an existing header only. If another store already published a
// dense value, all of its aliases must use that same header at the latch.
// Element types grow by union, write permissions shrink by intersection.
pub(crate) fn collection_operand(m: &Machine, state: &State, value: &Value)
    -> Option<(Value, crate::heap_regions::Domains)>
{
    let pointer = match state.resolve_alias(value) {
        Value::Local(id) => state.runtime_arrays.get(id).or_else(|| state.runtime_hashes.get(id))?,
        Value::Saved(id) => m.shared_saved_collections.get(id)?,
        other => other,
    };
    let ty = expr::types(pointer)?;
    let optional = ty == Types::ARRAY.union(Types::NIL);
    if !(matches!(ty, Types::ARRAY | Types::HASH) || optional && state.array_contents.is_empty())
        || !crate::runtime_hashes::collection_origin(m, pointer) { return None; }
    let arena = m.expressions.borrow();
    let pointer = if ty == Types::ARRAY && !state.array_contents.is_empty() {
        state.array_contents.check_read(&arena, pointer).ok()?;
        state.array_contents.read(&arena, pointer)
    } else { pointer };
    let regions = arena.heap_regions(pointer)?;
    if *regions != crate::heap_regions::Regions::wide(regions.whole)
        || ty.contains(Types::ARRAY) && !regions.whole.scalar_array()
        || optional && regions.whole.writes(Types::ARRAY) != Types(0)
        || ty == Types::HASH && regions.whole.values(ty).is_none() { return None; }
    Some((pointer.clone(), regions.whole))
}

/// A recursive body can borrow the current view of an initialized Array.
/// Only its RubyState identity and read/write bounds cross the boundary.
/// Reconstruct the view in each proof, never carry a caller's allocation
/// event into another function. Other aliases still go through check_read.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct SavedArrays(BTreeMap<u64, Borrowed>);

#[derive(Clone, Debug, PartialEq, Eq)]
struct Borrowed {
    domain: crate::heap_regions::Domains,
    writes: Types,
    // Number arguments by source binding, not by expression id. A formal
    // can receive a saved Array, a separate allocation, or an unknown alias.
    parameters: Vec<(usize, crate::array_contents::Relation)>,
}

impl SavedArrays {
    pub(crate) fn capture(m: &Machine, args: &[Value]) -> Option<Self> {
        let mut saved = BTreeMap::new();
        for key in m.state.array_contents.headers() {
            let arena = m.expressions.borrow();
            let expr::Expr::SavedArray(id) = arena.nodes[key.0 as usize] else { return None };
            let base = m.shared_saved_collections.get(&id)?;
            if crate::array_contents::identity(&arena, base) != Some(key) { return None; }
            let (_, domain) = collection_operand(m, &m.state, base)?;
            let parameters = args.iter().enumerate().filter_map(|(i, arg)|
                Some((i, m.state.array_contents.relation(&arena, key, arg)?))).collect();
            let writes = m.state.array_contents.writes(&arena, key);
            saved.insert(id, Borrowed { domain, writes, parameters });
        }
        Some(Self(saved))
    }

    pub(crate) fn bind(&self, m: &mut Machine, formals: &[ExprId]) -> R<()> {
        for (&id, input) in &self.0 {
            let base = m.shared_saved_collections.get(&id).ok_or("missing borrowed Array")?;
            let header = crate::array_contents::Header::resolve(m, base, base)?;
            let view = crate::host_each::in_place::version(m, header.event, input.domain, &[])?;
            let mut parameters = BTreeMap::new();
            for &(index, relation) in &input.parameters {
                parameters.insert(*formals.get(index).ok_or("missing borrowed Array parameter")?, relation);
            }
            header.bind(&mut m.state, view, input.writes, parameters);
        }
        Ok(())
    }

    pub(crate) fn restored(&self, m: &Machine) -> bool {
        let contents = &m.state.array_contents;
        if contents.is_empty() { return self.is_empty(); }
        let arena = m.expressions.borrow();
        self.0.len() == contents.headers().count() && contents.headers().all(|key| {
            let expr::Expr::SavedArray(id) = arena.nodes[key.0 as usize] else { return false };
            let Some(input) = self.0.get(&id) else { return false };
            let Some(base) = m.shared_saved_collections.get(&id) else { return false };
            crate::array_contents::identity(&arena, base) == Some(key)
                && contents.writes(&arena, key) == input.writes
                && collection_operand(m, &m.state, base).is_some_and(|(_, domain)| domain == input.domain)
        })
    }

    pub(crate) fn is_empty(&self) -> bool { self.0.is_empty() }
}

// A virtual field has a stable owner, but neither its payload nor its
// existence has to be known at the loop header. An absent field reads nil.
pub(crate) struct Field {
    pub(crate) domain: Domain,
    pub(crate) initial: Value,
    pub(crate) presence: Option<Value>,
}

#[derive(Default)]
pub(crate) struct Changes {
    pub visits: Option<u64>,
    pub(crate) frozen_strings: BTreeSet<u64>,
    pub(crate) slots: BTreeMap<Location, Field>,
    pub(crate) collections: BTreeMap<u64, Types>,
    pub(crate) key_domains: BTreeMap<u64, Types>,
    // Inner Array or Hash references need their own read and write bounds.
    // A failed join is sticky so the last exit cannot determine the layout.
    pub(crate) nested_collectors: Collectors,
    pub(crate) records: BTreeMap<u64, Option<BTreeMap<Vec<u8>, Types>>>,
    pub(crate) trees: BTreeMap<u64, crate::arrays::objects::tree::Schema>,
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

    /// A call in the body may publish an incoming String. The next trip
    /// must then treat it as shared even before reaching that call.
    pub(crate) fn escaping(entry: &State, plan: &Plan, first: usize) -> indexmap::IndexSet<Value> {
        let mut shared = indexmap::IndexSet::new();
        for node in &plan.nodes {
            let Node::Exit(exit) = node else { continue };
            if entry.escaped_bytes.ptr_eq(&exit.state.escaped_bytes) { continue; }
            for value in &exit.state.escaped_bytes {
                if matches!(value, Value::Dynamic { id, types }
                    if (id.0 as usize) < first && types.contains(Types::BYTES))
                    && !entry.escaped_bytes.contains(value)
                {
                    shared.insert(value.clone());
                }
            }
        }
        shared
    }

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
                        && crate::return_region::private_string(&arena, key, 0, &[], 0)
                        && !crate::string_mutability::shared(m, key)
                        && !crate::string_mutability::freeze_snapshot(&arena, key, value)
                    {
                        let field = self.slots.entry(Location::Buffer(*id)).or_insert_with(|| Field {
                            initial: key.clone(),
                            presence: None,
                            domain: Domain { types: Types::BYTES, modes: expression_modes(&arena, key, 32), shape: None, collection: None },
                        });
                        field.domain.modes = field.domain.modes.union(
                            expression_modes(&arena, exit.state.resolve_alias(key), 32));
                    }
                }
            }
            for (id, before, after) in Transition::new(entry, &exit.state).mutations() {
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
                    "Hash" if !entry.runtime_hashes.contains_key(id) && !entry.frozen.contains(id)
                        && field_table(before)
                        && (!before.site.is_empty() || before.pairs.iter().any(|(_, value)|
                            !expr::types(value).is_some_and(|t| t.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL)))))
                        && before.pairs.iter().map(|p| &p.0).eq(after.pairs.iter().map(|p| &p.0)) =>
                    {
                        // A value assignment has no effect on membership,
                        // order, or on the aliases of other entries. The
                        // remaining state must still match after projection.
                        for ((key, old), (_, new)) in before.pairs.iter().zip(&after.pairs) {
                            let Value::Symbol(name) = key else { unreachable!() };
                            if old != new {
                                self.record(m, &exit.state, Location::Entry(*id, name.clone()), Some(old), new);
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
                        if before.kind == "Hash" && before.pairs.is_empty() {
                            let domain = self.key_domains.entry(*id).or_insert(Types(0));
                            for (key, value) in &after.pairs {
                                let Some(kind) = crate::runtime_hashes::type_with_symbol(key) else { continue };
                                *domain = domain.union(kind);
                                if kind != Types::SYMBOL { continue; }
                                let Some(ty) = expr::types(value).filter(|t| t.contains(Types::ARRAY.union(Types::HASH))) else { continue };
                                let shape = crate::runtime_hashes::collector_contract(m, kind, ty, value);
                                self.nested_collectors.entry(*id).and_modify(|old| {
                                    *old = old.as_ref().zip(shape.as_ref())
                                        .and_then(|(a, b)| a.combine_collectors(b)).map(Box::new);
                                }).or_insert_with(|| shape.map(Box::new));
                            }
                        } else if !before.pairs.is_empty() {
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
                            if let Some(ty) = expr::types(item) {
                                *domain = domain.union(ty);
                                // An initially empty collector may mix original
                                // rows and new siblings. The input constrains
                                // the layout, never the identity of the output.
                                // Replay verifies every fresh row against it.
                                if ty == Types::INSTANCE && before.kind == "Array" && before.data.is_empty()
                                    && matches!(item, Value::Dynamic { id, .. } if Some(*id) == each)
                                {
                                    if let Some(shape) = crate::arrays::objects::live::shape(&m.expressions.borrow(), item) {
                                        self.trees.insert(*id, crate::arrays::objects::tree::Schema::same_layout(shape));
                                    }
                                }
                            } else if before.kind == "Array" && matches!(item, Value::Local(_)) {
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
        if let Some((next, incoming)) = collection_operand(m, exit, new) {
            // A conditional binding also has to preserve its presence on zero trips.
            let types = expr::types(&next).unwrap();
            let (initial, collection) = match collection_operand(m, &m.state, &initial) {
                Some((pointer, old)) if expr::types(&pointer) == Some(types) => (pointer, old.carried(incoming)),
                None if initial == Value::Nil && types == Types::ARRAY.union(Types::NIL) => (initial, incoming),
                None if matches!(initial, Value::Saved(_) | Value::Local(_)) => (initial, incoming),
                _ => return,
            };
            let field = self.slots.entry(location).or_insert_with(|| Field {
                domain: Domain { types, modes: Modes::EMPTY, shape: None, collection: Some(collection) },
                initial, presence: (presence != Value::Bool(true)).then_some(presence),
            });
            if let Some(old) = field.domain.collection { field.domain.collection = Some(old.carried(collection)); }
            return;
        }
        if let (Some(a), Some(b)) = (crate::runtime_hashes::type_with_symbol(&initial), crate::runtime_hashes::type_with_symbol(new)) {
            let domain = a.union(b);
            if domain.subset(Types::SYMBOL.union(Types::NIL)) || domain.subset(Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT))
                || domain.subset(Types::INSTANCE.union(Types::NIL))
            {
                let arena = m.expressions.borrow();
                let shape = live::shape(&arena, &initial).or_else(|| live::shape(&arena, new));
                let field = self.slots.entry(location).or_insert_with(|| Field {
                    domain: Domain {
                        types: a, shape, collection: None, modes: expression_modes(&arena, &initial, 32),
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
                Location::Ivar(..) | Location::Entry(..) => {}
                Location::Local(id, _) if *id != home => {}
                _ => return None,
            }
            (field.presence.is_none()
                && (field.domain.types.subset(Types::INT.union(Types::BOOL).union(Types::OPTIONAL_BYTES))
                    || field.domain.types.subset(Types::SYMBOL.union(Types::NIL))
                    || field.domain.collection.is_some()))
                .then(|| location.clone())
        })
    }

}

/// Queries, including negative lookups, made by one residual program.
/// Source coordinates are translated when linking another capture.
#[derive(Default, Clone, Debug)]
pub(crate) struct Dependencies {
    pub(crate) copies: BTreeSet<crate::runtime_hashes::CopySite>,
    pub(crate) array_policy: bool,
}

impl Dependencies {
    pub(crate) fn include(&mut self, other: &Self) {
        self.copies.extend(&other.copies);
        self.array_policy |= other.array_policy;
    }

    pub(crate) fn relink(&mut self, links: &crate::load_hints::links::Links) -> Result<(), &'static str> {
        self.copies = self.copies.iter().map(|s| s.relink(links)).collect::<Result<_, _>>()?;
        Ok(())
    }
}

/// The same check is used for a recursive transition, a retained child
/// and a re-linked body. Opaque journals must pin the entire input.
pub(crate) fn compatible(
    pass: &crate::native_admission::Pass,
    old: &crate::native_admission::Pass,
    journal: Option<&crate::load_hints::inputs::Inputs>,
) -> bool {
    let same_policy = pass.shared_saved_arrays_disabled == old.shared_saved_arrays_disabled;
    let Some(inputs) = journal.filter(|j| !j.opaque) else {
        return same_policy && pass.shared_saved_arrays == old.shared_saved_arrays
            && pass.shared_saved_hashes == old.shared_saved_hashes
            && pass.hash_copy_domains == old.hash_copy_domains;
    };
    let dependencies = &inputs.representations;
    (same_policy || !dependencies.array_policy)
        && dependencies.copies.iter().all(|site|
            pass.hash_copy_domains.get(site) == old.hash_copy_domains.get(site))
        && inputs.objects.iter().all(|id|
            pass.shared_saved_hashes.get(id) == old.shared_saved_hashes.get(id)
            && pass.shared_saved_arrays.contains(id) == old.shared_saved_arrays.contains(id))
}

use crate::heap_regions::Regions;
pub(crate) type Collectors = BTreeMap<u64, Option<Box<Regions>>>;

/// New owners or a strictly wider read domain (with no new permission
/// through an alias) are the only reasons to replay an iterator body.
pub(crate) fn check_growth(old: &Regions, next: &Regions) -> R<()> {
    if next.widens_collector(old) { Ok(()) } else { Err("loop Hash collector did not widen".into()) }
}

pub(crate) fn require_collector(known: &mut Collectors, id: u64, contract: Option<Box<Regions>>) -> R<()> {
    if let Some(prior) = known.get(&id) {
        let (Some(old), Some(next)) = (prior, &contract) else {
            return Err("Hash iterator requires a wider collector contract".into());
        };
        check_growth(old, next)?;
    }
    known.insert(id, contract);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn freeze_projection_preserves_inputs_and_only_discharges_unobservable_copies() {
        let mut arena = expr::Expressions::default();
        let caller = arena.fresh_copy(Value::text("caller"));
        let scope = ExprId(1);
        arena.scope = Some(scope);
        let temporary = arena.fresh_copy(Value::text("private"));
        let carried = arena.fresh_copy(Value::text("result"));
        let result = arena.fresh_copy(carried.clone());
        let name = arena.intern(expr::Expr::ClassName {
            class: "Example".into(), display: "Example".into(),
        }, Types::BYTES);
        let mut entry = State::default();
        entry.frozen_bytes.insert(Value::text("already frozen"));
        let mut exit = entry.clone();
        for value in [&name, &temporary, &carried, &caller] {
            exit.frozen_bytes.insert(value.clone());
        }
        let mut projected = exit.clone();
        project_callback_freezes(&entry, &mut projected, &arena, Some(scope), &result);
        assert!(projected.frozen_bytes.contains(&caller));
        assert!(projected.frozen_bytes.contains(&carried));
        assert!(!projected.frozen_bytes.contains(&temporary));
        assert!(!projected.frozen_bytes.contains(&name));
        let mut literal = exit.clone();
        project_callback_freezes(&entry, &mut literal, &arena, Some(scope), &Value::Symbol("done".into()));
        assert!(!literal.frozen_bytes.contains(&temporary));
        assert!(literal.frozen_bytes.contains(&caller));
        assert_eq!(Transition::new(&entry, &projected).differences(), ["frozen strings"]);
        projected.frozen_bytes.remove(&caller);
        projected.frozen_bytes.remove(&carried);
        assert!(Transition::new(&entry, &projected).unchanged());

        let mut unknown = exit.clone();
        project_freezes(&entry, &mut unknown, &arena, Some(scope), None);
        assert!(unknown.frozen_bytes.contains(&temporary));
        assert!(exit.frozen_bytes.contains(&name));
    }

    #[test]
    fn recursive_inputs_rebind_saved_headers_by_identity_and_check_both_bounds() {
        use crate::{array_contents::Header, expr::Expr, heap_regions::Regions};

        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "ireps": [], "objects": []
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        let base = m.expressions.borrow_mut().intern(Expr::SavedArray(7), Types::ARRAY);
        Rc::make_mut(&mut m.shared_saved_collections).insert(7, base.clone());
        let header = Header::resolve(&m, &base, &base).unwrap();
        let mut domain = Regions::writable_array(Types::SYMBOL.union(Types::NIL)).whole;
        let changed = crate::host_each::in_place::version(&m, header.event, domain, &[]).unwrap();
        header.install(&mut m.state, changed.clone());
        let inputs = SavedArrays::capture(&m, &[]).unwrap();
        let mut child = m.clone();
        child.state = State::default();
        assert_ne!(SavedArrays::capture(&child, &[]).unwrap(), inputs);
        inputs.bind(&mut child, &[]).unwrap();
        let current = collection_operand(&child, &child.state, &Value::Saved(7)).unwrap();
        assert_ne!(current.0, changed);
        assert_eq!(current.1, domain);
        assert_eq!(SavedArrays::capture(&child, &[]).unwrap(), inputs);

        domain.levels[0].array_writes = 0;
        let narrower = crate::host_each::in_place::version(&child, header.event, domain, &[]).unwrap();
        header.install(&mut child.state, narrower);
        assert_ne!(SavedArrays::capture(&child, &[]).unwrap(), inputs);
        assert_eq!(SavedArrays::capture(&m, &[]).unwrap(), inputs);
        Rc::make_mut(&mut child.shared_saved_collections).remove(&7);
        assert!(SavedArrays::capture(&child, &[]).is_none());
        assert!(inputs.bind(&mut child, &[]).is_err());
    }

    #[test]
    fn recursive_array_bindings_distinguish_alias_separation_and_uncertainty() {
        use crate::{array_contents::Header, expr::Expr, heap_regions::Regions};

        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "ireps": [], "objects": []
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        let make_parameter = || m.expressions.borrow_mut().fresh(Expr::HeapParameter { values: Types::INT }, Types::ARRAY);
        let base = m.expressions.borrow_mut().intern(Expr::SavedArray(9), Types::ARRAY);
        let fresh = {
            let mut arena = m.expressions.borrow_mut();
            let event = arena.nodes.len() as u32;
            arena.fresh(Expr::CollectionSlot { event, values: Some(Types::INT) }, Types::ARRAY)
        };
        Rc::make_mut(&mut m.shared_saved_collections).insert(9, base.clone());
        let header = Header::resolve(&m, &base, &base).unwrap();
        let domain = Regions::writable_array(Types::SYMBOL).whole;
        let current = crate::host_each::in_place::version(&m, header.event, domain, &[]).unwrap();
        header.install(&mut m.state, current);
        let args = [base.clone(), fresh.clone(), make_parameter()];
        let inputs = SavedArrays::capture(&m, &args).unwrap();
        let swapped = [fresh, base, args[2].clone()];
        assert_ne!(SavedArrays::capture(&m, &swapped).unwrap(), inputs);

        let formals = [make_parameter(), make_parameter(), make_parameter()];
        let ids = formals.each_ref().map(|v| match v { Value::Dynamic { id, .. } => *id, _ => unreachable!() });
        let mut child = m.clone();
        child.state = State::default();
        inputs.bind(&mut child, &ids).unwrap();
        let arena = child.expressions.borrow();
        let contents = &child.state.array_contents;
        assert!(contents.check_read(&arena, &formals[0]).is_ok());
        assert_eq!(arena.heap_regions(contents.read(&arena, &formals[0])).unwrap().whole, domain);
        assert!(contents.check_read(&arena, &formals[1]).is_ok());
        assert_eq!(contents.read(&arena, &formals[1]), &formals[1]);
        assert!(contents.check_read(&arena, &formals[2]).is_err());
        // Reading through the uncertain alias still fails. Writing a value
        // accepted by the current header does not require a read.
        assert!(crate::array_contents::check_append(&child, &formals[2], &[Value::Symbol("x".into())]).is_ok());
        assert!(crate::array_contents::check_append(&child, &formals[2], &[Value::Nil]).is_err());
        assert_eq!(SavedArrays::capture(&child, &formals).unwrap(), inputs);
        assert!(inputs.restored(&child));
    }

    #[test]
    fn fields_do_not_hide_identity_alias_or_presence_changes() {
        let (object, empty) = State::default().allocate("Box", "Instance", Default::default(), vec![]);
        let entry = empty.write(&object, "@x", Value::Nil).unwrap();
        let after = entry.write(&object, "@x", Value::int(7)).unwrap();
        let transfer = Transition::new(&entry, &after);
        assert!(transfer.fields_only(|old, new| old == &Value::Nil && new == &Value::int(7)));
        assert_eq!(transfer.mutations().count(), 1);
        assert!(!transfer.fields_only(|_, _| false));
        assert!(!Transition::new(&empty, &entry).fields_only(|_, _| true));
        let mut changed = after.clone();
        changed.frozen.insert(object.local().unwrap());
        assert!(!Transition::new(&entry, &changed).fields_only(|_, _| true));
        changed = after;
        changed.aliases.insert(Value::Saved(10), object);
        assert!(!Transition::new(&entry, &changed).fields_only(|_, _| true));
        assert!(Transition::new(&entry, &changed).differences().contains(&"aliases"));
    }

    #[test]
    fn an_unobserved_header_change_does_not_invalidate_the_transfer() {
        use crate::{native_admission::Pass, load_hints::inputs::Inputs};
        let mut old = Pass::default();
        old.shared_saved_arrays.insert(42);
        let mut current = old.clone();
        assert!(current.disable_shared_saved_arrays());
        let mut inputs = Inputs::default();
        inputs.objects.insert(9);
        assert!(compatible(&current, &old, Some(&inputs)));
        assert!(!compatible(&current, &old, None));
        inputs.opaque = true;
        assert!(!compatible(&current, &old, Some(&inputs)));
        inputs.opaque = false;
        inputs.objects.insert(42);
        assert!(!compatible(&current, &old, Some(&inputs)));
        inputs.objects.clear();
        inputs.representations.array_policy = true;
        assert!(!compatible(&current, &old, Some(&inputs)));
    }

    #[test]
    fn repeated_identical_requirements_cannot_restart_a_body() {
        let mut known = Collectors::new();
        let a = Regions::collector(Types::SYMBOL, Types::INT, None).unwrap();
        let b = Regions::collector(Types::SYMBOL, Types::BOOL, None).unwrap();
        let ab = a.combine_collectors(&b).unwrap();
        require_collector(&mut known, 9, Some(Box::new(a.clone()))).unwrap();
        require_collector(&mut known, 9, Some(Box::new(ab.clone()))).unwrap();
        assert!(require_collector(&mut known, 9, Some(Box::new(ab))).is_err());
        assert!(require_collector(&mut known, 9, Some(Box::new(a))).is_err());
    }
}

/// The site is the persistent dependency. The current expression frontier
/// is only a witness that all observed allocations belong to this replay.
/// An alias of a producer outside the boundary must suspend its owner.
pub(crate) fn owns_copy(m: &Machine, first: usize, site: crate::runtime_hashes::CopySite) -> bool {
    let arena = m.expressions.borrow();
    arena.hash_copy_sites.iter().find(|(_, owner)| **owner == site)
        .is_some_and(|(id, _)| id.0 as usize >= first)
}
