//! Reaching field definitions on a symbolic path. A physical row keeps its
//! identity when the value in a column changes. The version is an analysis
//! fact only: a join still loads from the row, with no runtime version tag.
use crate::{expr::{Expr, Expressions, FieldKey, Types}, heap_strings::Modes, ids::ExprId, value::Value};
use im_rc::HashMap;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Definition {
    source: Option<ExprId>,
    types: Types,
    modes: Modes,
}

impl Definition {
    const EMPTY: Self = Self { source: None, types: Types(0), modes: Modes::EMPTY };

    fn new(arena: &Expressions, value: &Value) -> Option<Self> {
        let source = match value { Value::Dynamic { id, .. } => Some(*id), _ => None };
        Some(Self { source, types: super::tree::scalar(value)?, modes: crate::heap_strings::expression_modes(arena, value, 32) })
    }

    fn join(self, other: Self) -> Self {
        Self {
            source: self.source.filter(|_| self.source == other.source),
            types: self.types.union(other.types),
            modes: self.modes.union(other.modes),
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Versions {
    rows: HashMap<(ExprId, FieldKey), Definition>,
    tags: HashMap<(ExprId, FieldKey), std::rc::Rc<str>>,
    // Fresh Array header on exit from its producer, then the current
    // element on entry to a checked iterator. Never key by class layout.
    variants: HashMap<ExprId, std::rc::Rc<super::tree::Variants>>,
    // Entries here describe a particular header, not all the rows that
    // share its class layout. A possible edit kills these facts.
    members: HashMap<(ExprId, FieldKey), (ExprId, Value)>,
}

fn fresh(arena: &Expressions, id: ExprId) -> bool {
    matches!(arena.nodes.get(id.0 as usize), Some(Expr::CollectionSlot { event, values: None }) if *event == id.0)
}

impl Versions {
    pub(crate) fn is_empty(&self) -> bool { self.rows.is_empty() && self.tags.is_empty() && self.members.is_empty() && self.variants.is_empty() }

    pub(crate) fn tag(&self, row: &Value, class: &str, name: &str) -> Option<&str> {
        self.tags.get(&(row_id(row)?, FieldKey::ivar(class, name))).map(AsRef::as_ref)
    }

    pub(crate) fn inherit_invariant_tags(&mut self, arena: &Expressions, entry: &Self) {
        for ((id, field), symbol) in &entry.tags {
            let FieldKey::Ivar { class, name } = field else { continue };
            let Some(shape) = arena.instance_refs.get(id) else { continue };
            let Some(layout) = arena.object_rows.get(&shape.rows) else { continue };
            if shape.member == 0 && fresh(arena, *id) && super::tree::invariant_tag(layout, name)
                && layout.objects[0].class.as_str() == class.as_ref()
            {
                self.tags.insert((*id, field.clone()), symbol.clone());
            }
        }
    }

    pub(crate) fn define(&mut self, arena: &Expressions, owner: ExprId, row: &Value, key: &FieldKey, value: &Value) {
        if let (Some(id), Value::Symbol(symbol)) = (row_id(row), value) {
            self.tags.insert((id, key.clone()), symbol.clone());
        }
        if let (Value::Dynamic { id, .. }, Some(def)) = (row, Definition::new(arena, value)) {
            self.rows.insert((*id, key.clone()), def);
            if let Some(older) = self.rows.get_mut(&(owner, key.clone())) {
                *older = older.join(def);
            }
        }
    }

    pub(crate) fn store(&mut self, arena: &Expressions, row: &Value, key: &FieldKey, value: &Value) {
        let (Value::Dynamic { id, .. }, Some(def)) = (row, Definition::new(arena, value)) else {
            *self = Self::default();
            return;
        };
        // A store through an alias can affect the tag or its payload.
        self.variants.clear();
        // A write to the parent cannot change a child made by a
        // different allocation instruction. Loaded aliases still kill it.
        self.members.retain(|(_, field), (producer, _)| {
            field != key || (*producer != *id && fresh(arena, *id) && fresh(arena, *producer))
        });
        // Distinct fresh allocations in this iteration cannot alias each
        // other. A loaded reference may denote any of them.
        if !self.tags.is_empty() && self.tags.keys().any(|(_, field)| field == key) {
            self.tags.retain(|(other, field), _| field != key
                || (*other != *id && fresh(arena, *id) && fresh(arena, *other)));
        }
        for ((other, field), prior) in self.rows.iter_mut() {
            if field != key || (*other != *id && fresh(arena, *id) && fresh(arena, *other)) { continue; }
            *prior = if other == id { def } else { prior.join(def) };
        }
        if let Value::Symbol(symbol) = value {
            self.tags.insert((*id, key.clone()), symbol.clone());
        }
        if matches!(def.types, Types::ARRAY | Types::HASH) {
            self.rows.insert((*id, key.clone()), def);
        }
    }

    // The value of an assignment (e.g. row.options ||= {}) is the fresh
    // allocation itself. It need not have been loaded back from the row.
    // This proof only identifies the owner to replay on a failed write.
    pub(super) fn assigned_hash(&self, arena: &Expressions, hash: ExprId) -> Option<(super::live::Shape, &str)> {
        if !matches!(arena.nodes[hash.0 as usize], Expr::CollectionSlot { event, .. } if event == hash.0) {
            return None;
        }
        self.rows.iter().find_map(|((id, key), def)| {
            if def.types != Types::HASH || def.source != Some(hash) { return None; }
            let FieldKey::Ivar { name, .. } = key else { return None };
            Some((*arena.instance_refs.get(id)?, name.as_ref()))
        })
    }

    // A primitive may suspend on a validation predicate and retry the
    // same instruction. Give the predicate the same load while this
    // definition reaches it. A possible aliasing store kills the load.
    // This is a borrowed read only. Ruby-visible reads take a snapshot.
    pub(crate) fn borrow(&mut self, arena: &mut Expressions, row: &Value, key: &FieldKey, types: Types) -> Value {
        let modes = self.modes(arena, row, key);
        let load = Expr::LoadField { row: row.clone(), field: key.clone(), modes };
        let Value::Dynamic { id, .. } = row else { return arena.fresh(load, types) };
        if let Some(source) = self.rows.get(&(*id, key.clone())).and_then(|def| def.source) {
            if arena.nodes.get(source.0 as usize) == Some(&load) {
                return Value::Dynamic { id: source, types };
            }
        }
        let value = arena.fresh(load, types);
        if let Value::Dynamic { id: source, .. } = value {
            self.rows.insert((*id, key.clone()), Definition {
                source: Some(source), types,
                modes: if types.contains(Types::BYTES) { modes.unwrap_or(Modes::ALL) } else { Modes::EMPTY },
            });
        }
        value
    }

    // An exact definition of an Array-valued field also identifies the
    // producer whose loop exit describes its contents. Never forward the
    // value itself: the Ruby read remains an ordered snapshot.
    pub(crate) fn array_source(&self, row: &Value, key: &FieldKey) -> Option<ExprId> {
        let id = row_id(row)?;
        let def = self.rows.get(&(id, key.clone()))?;
        def.source.filter(|_| def.types == Types::ARRAY)
    }

    // Until a store invalidates this definition, a later snapshot of
    // the same field on the same object still names the same header.
    pub(crate) fn current_load(&self, row: &Value, key: &FieldKey, source: ExprId) -> bool {
        row_id(row).is_some_and(|id| self.rows.get(&(id, key.clone())).is_some_and(|d| d.source == Some(source)))
    }

    pub(super) fn constrain_payload(&mut self, row: &Value, key: &FieldKey, types: Types, modes: Modes) {
        self.constrain(row, key, types);
        if let Some(def) = row_id(row).and_then(|id| self.rows.get_mut(&(id, key.clone()))) {
            if !def.types.contains(Types::BYTES) {
                def.modes = Modes::EMPTY;
            } else if def.types.subset(types) && modes.singleton().is_some() {
                def.modes = modes;
            }
        }
    }

    pub(crate) fn constrain(&mut self, row: &Value, key: &FieldKey, types: Types) {
        let Some(id) = row_id(row) else { return };
        let def = self.rows.entry((id, key.clone())).or_insert(Definition {
            source: None, types, modes: Modes::ALL,
        });
        let possible = Types(def.types.0 & types.0);
        if possible.0 != 0 { def.types = possible; }
    }

    pub(crate) fn remember_load(&mut self, row: &Value, key: &FieldKey, source: ExprId, types: Types) {
        let Some(id) = row_id(row) else { return };
        self.rows.insert((id, key.clone()), Definition {
            source: Some(source), types, modes: Modes::EMPTY,
        });
    }

    // The column describes all stores. A particular load can have fewer
    // reaching definitions. Only narrow its tag if aliases cannot retag it.
    pub(crate) fn modes(&self, arena: &Expressions, row: &Value, key: &FieldKey) -> Option<Modes> {
        if arena.shared_string_retags { return None; }
        let id = row_id(row)?;
        let def = self.rows.get(&(id, key.clone())).or_else(|| {
            let shape = arena.instance_refs.get(&id)?;
            self.rows.get(&(shape.rows, key.clone()))
        })?;
        (def.types.contains(Types::BYTES) && def.modes != Modes::ALL && def.modes != Modes::EMPTY)
            .then_some(def.modes)
    }

    pub(crate) fn read(&self, owner: ExprId, row: &Value, key: &FieldKey, fallback: Types) -> Types {
        let Value::Dynamic { id, .. } = row else { return fallback };
        self.rows.get(&(*id, key.clone())).or_else(|| self.rows.get(&(owner, key.clone())))
            .map(|def| def.types).filter(|ty| ty.subset(fallback)).unwrap_or(fallback)
    }

    // Copy the producer's exit facts only to the current element.
    // Which definitions reach other references depends on the effects of
    // earlier visits. The consumer must check preserves_unvisited below.
    pub(crate) fn for_element(&self, arena: &Expressions, array: &Value, argument: &Value) -> Self {
        let mut result = Self::default();
        let Some(id) = row_id(argument) else { return result };
        let Some(shape) = arena.instance_refs.get(&id) else { return result };
        if shape.member != 0 { return result; }
        for ((owner, field), def) in &self.rows {
            if *owner == shape.rows && def.source.is_none() {
                result.rows.insert((id, field.clone()), *def);
            }
        }
        if let Some(cases) = self.header(arena, array).and_then(|header| self.variants.get(&header)) {
            result.variants.insert(id, cases.clone());
        }
        // A single producer filling a fresh array can establish a much
        // narrower payload than the union of all rows in the layout.
        // Transfer types, never the producer's per-iteration addresses.
        if !self.members.is_empty() {
            if let Some(header) = self.header(arena, array) {
                for ((owner, field), (_, value)) in &self.members {
                    if *owner != header { continue; }
                    if let Value::Symbol(tag) = value {
                        result.tags.insert((id, field.clone()), tag.clone());
                    }
                    if let Some(mut def) = Definition::new(arena, value) {
                        def.source = None;
                        result.rows.insert((id, field.clone()), def);
                    }
                }
            }
        }
        result
    }

    fn header(&self, arena: &Expressions, array: &Value) -> Option<ExprId> {
        let Value::Dynamic { id, types: Types::ARRAY } = array else { return None };
        // A snapshot denotes the address observed at its load, even
        // after a later store into the same field on the same row.
        if let Some(header) = arena.array_headers.get(id) { return Some(*header); }
        match &arena.nodes[id.0 as usize] {
            Expr::LoadField { row, field, .. } => self.array_source(row, field),
            Expr::CollectionSlot { event, .. } | Expr::Snapshot { event, .. } => Some(ExprId(*event)),
            _ => None,
        }
    }

    pub(super) fn variants(&self, row: &Value) -> Option<&super::tree::Variants> {
        self.variants.get(&row_id(row)?).map(AsRef::as_ref)
    }

    pub(crate) fn forget_members(&mut self) {
        self.members.clear();
        self.variants.clear();
    }

    // One append instruction, executed at most once per trip, allocates
    // the row it stores. With an empty input, every visited element came
    // from this producer, including when the loop left early.
    pub(crate) fn appended_members(m: &crate::machine::Machine, nodes: &[crate::plan::Node]) -> Self {
        use crate::plan::Node;
        if m.array_facts.is_empty() { return Self::default(); }
        let arena = m.expressions.borrow();
        let mut result = Self::default();
        let mut seen = false;
        for node in nodes {
            let action = match node {
                Node::IteratorHash { action, .. } => action.as_ref(),
                Node::ArrayEach { .. } | Node::Host { .. } | Node::Loop { .. } => return Self::default(),
                Node::Exit(exit) if !exit.effects.is_empty() => return Self::default(),
                _ => continue,
            };
            let Action::PushArray { array, items, allocations } = action else {
                if matches!(action, Action::NativeCall { .. } | Action::StoreField { .. })
                    || matches!(crate::effect_properties::writes(action), Some(crate::effect_properties::Writes::Array(_))) {
                    return Self::default();
                }
                continue;
            };
            if seen { return Self::default(); }
            seen = true;
            let [Value::Dynamic { id, types: Types::INSTANCE }] = items.as_slice() else { return Self::default() };
            // A callback starts without any observations of mutable fields.
            // Resolve the append against the preheader only if no field
            // store in the body could redirect it to a different array.
            let header = match array {
                Value::Dynamic { id, .. } => match &arena.nodes[id.0 as usize] {
                    Expr::Snapshot { value: Value::Dynamic { id: load, .. }, .. }
                        if !arena.array_headers.contains_key(id) => {
                        let Expr::LoadField { row, field, .. } = &arena.nodes[load.0 as usize]
                            else { return Self::default() };
                        m.array_facts.fields.array_source(row, field)
                    }
                    _ => m.array_facts.fields.header(&arena, array),
                },
                _ => None,
            };
            let Some(header) = header else { return Self::default() };
            if m.array_facts.length(&Value::Dynamic { id: header, types: Types::ARRAY }) != Some(0) {
                return Self::default();
            }
            for allocation in allocations {
                let Allocation::Instance { event, fields, items } = allocation else { continue };
                if *event != id.0 { continue; }
                for (field, item) in fields.iter().zip(items) {
                    result.members.insert((header, field.clone()), (*id, item.clone()));
                }
            }
        }
        result
    }

    // An append of an existing row can introduce a second visit to it.
    // Retain the definitions of individual references but drop summaries.
    pub(crate) fn forget_collectors(&mut self, arena: &Expressions) {
        self.forget_members();
        self.rows.retain(|(id, _), _| !arena.object_rows.contains_key(id));
    }

    pub(crate) fn install(&mut self, other: &Self) {
        self.variants.extend(other.variants.iter().map(|(id, cases)| (*id, cases.clone())));
        self.members.extend(other.members.iter().map(|(key, tag)| (key.clone(), tag.clone())));
        self.tags.extend(other.tags.iter().map(|(key, tag)| (key.clone(), tag.clone())));
        self.rows.extend(other.rows.iter().map(|(key, def)| (key.clone(), *def)));
    }

    // The scheduler may partition the arrivals into several continuations.
    // Only stores on the edges of this particular successor reach it.
    pub(crate) fn merge(edges: &[&crate::machine::Machine]) -> Self {
        let Some((first, rest)) = edges.split_first() else { return Self::default() };
        let mut result = first.array_facts.fields.clone();
        for edge in rest { result.intersect(&edge.array_facts.fields); }
        result
    }

    pub(crate) fn intersect(&mut self, other: &Self) {
        if !self.variants.ptr_eq(&other.variants) {
            self.variants.retain(|id, cases| other.variants.get(id) == Some(cases));
        }
        if !self.members.ptr_eq(&other.members) {
            self.members.retain(|key, symbol| other.members.get(key) == Some(symbol));
        }
        if !self.tags.ptr_eq(&other.tags) {
            self.tags.retain(|key, symbol| other.tags.get(key) == Some(symbol));
        }
        if self.rows.ptr_eq(&other.rows) { return; }
        self.rows = self.rows.iter().filter_map(|(key, def)| {
            Some((key.clone(), def.join(*other.rows.get(key)?)))
        }).collect();
    }
}

// Rows allocated by a loop are distinct at runtime even when the allocation
// instruction is the same. During an iteration the newest row has its own
// definition. At a latch its reaching types enter the summary of older rows.
// A break or exception can precede a store and therefore has its own result.
use crate::{plan::{ArrayEach, EachNode}, runtime_hashes::{Action, Allocation}};
use super::Field;

fn row_id(row: &Value) -> Option<ExprId> {
    match row {
        Value::Dynamic { id, types: Types::INSTANCE } => Some(*id),
        _ => None,
    }
}

// The input contains distinct fresh rows. Updating a visited row or
// another new allocation leaves the as-yet unvisited elements unchanged.
// Check the emitted plan, including the bodies of nested iterators.
pub(crate) fn preserves_unvisited(
    arena: &Expressions, parameter: ExprId, first: usize, nodes: &[crate::plan::Node],
    functions: &[crate::recursive_methods::Function],
) -> bool {
    use crate::effect_properties::{HeapWrites, Writes, writes};
    use crate::plan::Node;
    let safe = |action: &Action| match action {
        Action::StoreField { row, .. } => row_id(row).is_some_and(|id|
            id == parameter || id.0 as usize >= first && fresh(arena, id)),
        Action::NativeCall { function, .. } => {
            let effects = HeapWrites::native(functions, *function);
            !effects.fields && !effects.arrays
        }
        _ => match writes(action) {
            Some(Writes::Array(array)) => crate::array_facts::allocation(arena, array)
                .is_some_and(|site| site as usize >= first) || arena.heap_regions(array).and_then(|r| r.whole.values(Types::ARRAY))
                .is_some_and(|values| !values.contains(Types::INSTANCE)),
            _ => true,
        }
    };
    nodes.iter().all(|node| match node {
        Node::IteratorHash { action, .. } => safe(action),
        Node::ArrayEach { iteration, .. } => {
            let mut ok = iteration.in_place.is_none();
            iteration.walk_nodes(&mut |inside| match inside {
                EachNode::Hash { action, .. } => ok &= safe(action),
                EachNode::Loop { iteration, .. } => ok &= iteration.in_place.is_none(),
                _ => {}
            });
            ok
        }
        Node::Exit(exit) => exit.effects.is_empty(),
        Node::LoopNext { effects, .. } => effects.is_empty(),
        _ => true,
    })
}

struct Column {
    owner: ExprId,
    key: FieldKey,
    older: Definition,
    stops: Vec<Definition>,
}

impl Column {
    // Follow the definitions of one fresh allocation. A write to a
    // different known allocation leaves it alone. Indirect stores are
    // included for the older rows as well as the current one.
    fn reach(&mut self, arena: &Expressions, body: &[EachNode], allocation: ExprId, first: crate::ids::NodeId, value: Definition) -> Option<()> {
        let mut pending = vec![(first, value)];
        let mut seen = vec![Definition::EMPTY; body.len()];
        while let Some((at, mut ty)) = pending.pop() {
            let joined = &mut seen[at.0 as usize];
            let next = joined.join(ty);
            if next == *joined { continue; }
            *joined = next;
            match &body[at.0 as usize] {
                EachNode::Hash { action, next } => {
                    if let Action::StoreField { row, field, value, .. } = action.as_ref() {
                        if field == &self.key && row_id(row) == Some(allocation) {
                            ty = Definition::new(arena, value)?;
                        }
                    }
                    pending.push((*next, ty));
                }
                EachNode::Advance { .. } => self.older = self.older.join(ty),
                EachNode::Stop { index, .. } => self.stops[*index] = self.stops[*index].join(ty),
                EachNode::Jump(next) => pending.push((*next, ty)),
                EachNode::Branch { yes, no, .. } => pending.extend([(*yes, ty), (*no, ty)]),
                EachNode::Host { success, error, range, .. } =>
                    pending.extend([(*success, ty), (*error, ty), (*range, ty)]),
                EachNode::Loop { next, failures, .. } => {
                    pending.push((*next, ty));
                    pending.extend(failures.iter().map(|target| (*target, ty)));
                }
                EachNode::Invalid => {}
            }
        }
        Some(())
    }

    fn summarize(mut self, arena: &Expressions, body: &[EachNode], latch: &mut Versions, exits: &mut [Versions]) {
        for node in body {
            let EachNode::Hash { action, next } = node else { continue };
            match action.as_ref() {
                Action::PushArray { array, items, allocations } => {
                    // A repeated reference would let an earlier callback
                    // change the next element before it is visited.
                    if matches!(array, Value::Dynamic { id, .. } if arena.instance_refs.get(id).is_some_and(|r| r.rows == self.owner)) {
                        let mut seen = std::collections::BTreeSet::new();
                        for item in items {
                            let Some(id) = row_id(item) else { return };
                            if !seen.insert(id) || !allocations.iter().any(|a|
                                matches!(a, Allocation::Instance { event, .. } if *event == id.0))
                            { return; }
                        }
                    }
                    for alloc in allocations {
                        let Allocation::Instance { event, fields, items } = alloc else { continue };
                        let id = ExprId(*event);
                        if arena.instance_refs.get(&id).is_some_and(|shape| shape.rows == self.owner) {
                            let Some(i) = fields.iter().position(|key| *key == self.key) else { return };
                            let Some(ty) = items.get(i).and_then(|v| Definition::new(arena, v)) else { return };
                            if self.reach(arena, body, id, *next, ty).is_none() { return; }
                        }
                    }
                }
                Action::StoreField { row, field, value, .. } if field == &self.key => {
                    if !row_id(row).is_some_and(|id| fresh(arena, id)) {
                        let Some(ty) = Definition::new(arena, value) else { return };
                        self.older = self.older.join(ty);
                    }
                }
                _ => {}
            }
        }
        if self.older.types != Types(0) {
            latch.rows.insert((self.owner, self.key.clone()), self.older);
        }
        for (exit, last) in exits.iter_mut().zip(self.stops) {
            let reaching = self.older.join(last);
            if reaching.types != Types(0) {
                exit.rows.insert((self.owner, self.key.clone()), reaching);
            }
        }
    }
}

pub(crate) fn loop_summary(
    arena: &Expressions, before: &[Action], body: &ArrayEach, count: usize,
) -> (Versions, Vec<Versions>) {
    if body.source_loop_initial().is_none() { return Default::default(); }
    summarize(arena, before, &body.nodes, count)
}

// A suspended consumer has no edge to the latch yet. Only the definitions
// on completed paths are used until the final whole-loop verification.
pub(crate) fn summarize(
    arena: &Expressions, before: &[Action], body: &[EachNode], count: usize,
) -> (Versions, Vec<Versions>) {
    let mut columns = Vec::new();
    for action in before {
        let Action::Materialize { allocations } = action else { continue };
        for alloc in allocations {
            // Only newly allocated empty collectors have no older rows
            // supplied by the caller, including on zero trips.
            let Allocation::Array { event, items, .. } = alloc else { continue };
            if !items.is_empty() { continue; }
            let owner = ExprId(*event);
            let Some(layout) = arena.object_rows.get(&owner) else { continue };
            if arena.instance_refs.get(&owner).is_none_or(|s| s.rows != owner) { continue; }
            for (_, field) in &layout.objects[0].fields {
                let Field::Column { key, ty, .. } = field else { continue };
                if ty.contains(Types::BYTES)
                    || ty.contains(Types::NIL) && ty.contains(Types::HASH) {
                    columns.push(Column { owner, key: key.clone(), older: Definition::EMPTY, stops: vec![Definition::EMPTY; count] });
                }
            }
        }
    }
    if columns.is_empty() { return Default::default(); }
    for node in body {
        match node {
            EachNode::Hash { action, .. } if matches!(action.as_ref(), Action::NativeCall { .. } | Action::ClearArray { .. } | Action::ConcatArray { .. }) => return Default::default(),
            EachNode::Loop { iteration, .. } => {
                let mut affects = false;
                iteration.walk_nodes(&mut |inner| {
                    if let EachNode::Hash { action, .. } = inner {
                        affects |= matches!(action.as_ref(), Action::NativeCall { .. } | Action::ClearArray { .. } | Action::ConcatArray { .. } | Action::StoreField { .. })
                            || matches!(action.as_ref(), Action::PushArray { allocations, .. } if !allocations.is_empty());
                    }
                });
                if affects { return Default::default(); }
            }
            _ => {}
        }
    }
    let mut exits = vec![Versions::default(); count];
    let mut latch = Versions::default();
    // Only the exits can use a completed producer's tag/payload pairs.
    // A caller-provided Array or a write through an alias would introduce
    // other definitions. In those cases keep the wider storage contract.
    if !exits.is_empty() {
        for owner in columns.iter().map(|c| c.owner).collect::<std::collections::BTreeSet<_>>() {
            if let Some(cases) = super::tree::Variants::produced(arena, owner, body) {
                let cases = std::rc::Rc::new(cases);
                for exit in &mut exits { exit.variants.insert(owner, cases.clone()); }
            }
        }
    }
    for column in columns { column.summarize(arena, body, &mut latch, &mut exits); }
    (latch, exits)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ids::NodeId;
    use std::rc::Rc;

    fn allocation(arena: &mut Expressions, values: Option<Types>, types: Types) -> Value {
        let event = arena.nodes.len() as u32;
        arena.fresh(Expr::CollectionSlot { event, values }, types)
    }

    #[test]
    fn only_reaching_string_stores_contribute_to_a_loads_encoding() {
        use crate::expr::Encoding;
        let mut arena = Expressions::default();
        let row = allocation(&mut arena, None, Types::INSTANCE);
        let key = FieldKey::ivar("Row", "@text");
        let mut versions = Versions::default();
        versions.define(&arena, ExprId(10), &row, &key, &Value::Nil);
        let empty = versions.clone();
        versions.store(&arena, &row, &key, &Value::text("猫"));
        versions.intersect(&empty);
        let loaded = versions.borrow(&mut arena, &row, &key, Types::OPTIONAL_BYTES);
        assert_eq!(arena.encoding(&loaded), Some(Encoding::Utf8));

        let binary = arena.encoded(Value::text("b"), Encoding::Binary, Types::BYTES);
        let other = arena.fresh(Expr::Field(b"maybe".to_vec()), Types::INSTANCE);
        versions.store(&arena, &other, &key, &binary);
        let mixed = versions.borrow(&mut arena, &row, &key, Types::OPTIONAL_BYTES);
        assert_ne!(mixed, loaded);
        assert_eq!(arena.encoding(&mixed), None);
        assert_eq!(crate::heap_strings::expression_modes(&arena, &mixed, 8),
            Modes::one(Encoding::Utf8).union(Modes::one(Encoding::Binary)));
        versions.store(&arena, &row, &key, &binary);
        assert_eq!(versions.modes(&arena, &row, &key), Some(Modes::one(Encoding::Binary)));
        arena.shared_string_retags = true;
        assert_eq!(versions.modes(&arena, &row, &key), None);
        assert_eq!(arena.encoding(&loaded), None);
    }

    #[test]
    fn a_must_alias_replaces_the_definition_and_a_may_alias_joins_it() {
        let mut arena = Expressions::default();
        let owner = ExprId(10);
        let one = allocation(&mut arena, None, Types::INSTANCE);
        let two = allocation(&mut arena, None, Types::INSTANCE);
        let array = allocation(&mut arena, Some(Types::BYTES), Types::ARRAY);
        let any = arena.fresh(Expr::Field(b"indirect".to_vec()), Types::INSTANCE);
        let mut versions = Versions::default();
        let domain = Types::BYTES.union(Types::ARRAY);
        for row in [&one, &two] { versions.define(&arena, owner, row, &FieldKey::ivar("Row", "@a"), &Value::text("a")); }
        let before = versions.clone();
        versions.store(&arena, &one, &FieldKey::ivar("Row", "@a"), &array);
        assert_eq!(versions.read(owner, &one, &FieldKey::ivar("Row", "@a"), domain), Types::ARRAY);
        assert_eq!(versions.read(owner, &two, &FieldKey::ivar("Row", "@a"), domain), Types::BYTES);
        let mut branch = versions.clone();
        branch.intersect(&before);
        assert_eq!(branch.read(owner, &one, &FieldKey::ivar("Row", "@a"), domain), domain);
        versions.store(&arena, &any, &FieldKey::ivar("Row", "@a"), &array);
        assert_eq!(versions.read(owner, &two, &FieldKey::ivar("Row", "@a"), domain), domain);
        assert_eq!(versions.read(owner, &one, &FieldKey::ivar("Row", "@a"), domain), Types::ARRAY);
    }

    #[test]
    fn a_validation_retry_sees_the_same_borrow_until_an_alias_can_write() {
        let mut arena = Expressions::default();
        let mut versions = Versions::default();
        let row = allocation(&mut arena, None, Types::INSTANCE);
        let other = allocation(&mut arena, None, Types::INSTANCE);
        let unknown = arena.fresh(Expr::Field(b"indirect".to_vec()), Types::INSTANCE);
        let first = versions.borrow(&mut arena, &row, &FieldKey::ivar("Row", "@b"), Types::BYTES);
        versions.store(&arena, &other, &FieldKey::ivar("Row", "@b"), &Value::text("other"));
        versions.store(&arena, &row, &FieldKey::ivar("Row", "@c"), &Value::text("another column"));
        assert_eq!(first, versions.borrow(&mut arena, &row, &FieldKey::ivar("Row", "@b"), Types::BYTES));
        versions.store(&arena, &unknown, &FieldKey::ivar("Row", "@b"), &Value::text("new"));
        assert_ne!(first, versions.borrow(&mut arena, &row, &FieldKey::ivar("Row", "@b"), Types::BYTES));
    }

    #[test]
    fn writes_through_another_row_can_change_an_unvisited_element() {
        use crate::plan::Node;
        let mut arena = Expressions::default();
        let row = arena.fresh(Expr::Field(b"row".to_vec()), Types::INSTANCE);
        let other = arena.fresh(Expr::Field(b"later".to_vec()), Types::INSTANCE);
        let parameter = row_id(&row).unwrap();
        let first = arena.nodes.len();
        let fresh = allocation(&mut arena, None, Types::INSTANCE);
        let check = |target| {
            let action = Action::StoreField {
                row: target, field: FieldKey::ivar("Item", "@value"), value: Value::Nil,
                allocations: vec![],
            };
            let nodes = [Node::IteratorHash { action: Rc::new(action), next: NodeId(0) }];
            preserves_unvisited(&arena, parameter, first, &nodes, &[])
        };
        assert!(check(row));
        assert!(check(fresh));
        assert!(!check(other));
    }

    #[test]
    fn a_repeated_reference_does_not_prove_independent_visits() {
        let mut arena = Expressions::default();
        let array = allocation(&mut arena, Some(Types::INSTANCE), Types::ARRAY);
        let row = allocation(&mut arena, None, Types::INSTANCE);
        let shape = super::super::live::Shape { rows: ExprId(0), member: 0 };
        super::super::live::bind(&mut arena, &array, shape);
        super::super::live::bind(&mut arena, &row, shape);
        let key = FieldKey::ivar("Item", "@value");
        let check = |items| {
            let allocation = Allocation::Instance {
                event: 1, fields: vec![key.clone()], items: vec![Value::text("x")],
            };
            let action = Action::PushArray { array: array.clone(), items, allocations: vec![allocation] };
            let body = [
                EachNode::Hash { action: Rc::new(action), next: NodeId(1) },
                EachNode::Advance { append: None, cursor: None },
            ];
            let mut latch = Versions::default();
            let column = Column { owner: ExprId(0), key: key.clone(), older: Definition::EMPTY, stops: vec![] };
            column.summarize(&arena, &body, &mut latch, &mut []);
            !latch.is_empty()
        };
        assert!(check(vec![row.clone()]));
        assert!(!check(vec![row.clone(), row]));
    }

    #[test]
    fn a_stop_before_the_update_does_not_widen_later_normal_exits() {
        let row = ExprId(3);
        let body = ArrayEach {
            array: Value::Nil, hash_input: false, shared_array_input: false, reverse: false,
            in_place: None, indexed: false, input_start: None, hash: None, collect: false,
            shared_output: false, parameter: ExprId(1), root: NodeId(0),
            nodes: vec![
                EachNode::Branch { test: Value::Nil, yes: NodeId(1), no: NodeId(2) },
                EachNode::Stop { index: 0, value: None, append: None, cursor: None },
                EachNode::Hash { action: Rc::new(Action::StoreField {
                    row: Value::Dynamic { id: row, types: Types::INSTANCE }, field: FieldKey::ivar("Item", "@text"),
                    value: Value::Dynamic { id: ExprId(5), types: Types::ARRAY }, allocations: Vec::new(),
                }), next: NodeId(3) },
                EachNode::Branch { test: Value::Nil, yes: NodeId(4), no: NodeId(5) },
                EachNode::Advance { append: None, cursor: None },
                EachNode::Stop { index: 1, value: None, append: None, cursor: None },
            ],
        };
        let mut column = Column { owner: ExprId(0), key: FieldKey::ivar("Item", "@text"), older: Definition::EMPTY, stops: vec![Definition::EMPTY; 2] };
        let arena = Expressions::default();
        let text = Definition::new(&arena, &Value::text("text")).unwrap();
        column.reach(&arena, &body.nodes, row, body.root, text).unwrap();
        assert_eq!(column.older.types, Types::ARRAY);
        assert_eq!(column.stops[0], text);
        assert_eq!(column.stops[1].types, Types::ARRAY);
    }
}
