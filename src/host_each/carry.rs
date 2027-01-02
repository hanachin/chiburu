//! State crossing the back edge of an ordered Ruby block. The first analysis
//! finds candidate locations. The ordered analysis must prove the proposed
//! domains on every exit, including the paths that run an ensure and raise.
use crate::arrays::objects::live;
use crate::instance_projection::{slot, slot_presence, slot_value};
use super::{Action, Completion, Expr, Machine, Node, R, State, Types, Value, expr};
use crate::{plan::Plan, runtime_hashes::{Allocation, collection_slot}};
use crate::heap_strings::{Modes, expression_modes};
use std::collections::BTreeMap;
use crate::symbolic::join::{Changes, Domain, Field, Location};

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

impl Changes {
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
            { return Err(crate::builtins::Failure::NeedArrayPromotion(id, *items)); }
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
            // A virtual Hash seen after a probe has the same storage
            // obligations as one observed directly at the assignment.
            if self.key_domains.get(&id) == Some(&Types::SYMBOL) {
                if let Some(Some(shape)) = self.nested_collectors.remove(&id) {
                    let scalar = Types(items.0 & !Types::ARRAY.union(Types::HASH).0);
                    let base = crate::heap_regions::Regions::collector(Types::SYMBOL, scalar, None)
                        .ok_or("unsupported scalar collector")?;
                    let regions = shape.combine_collectors(&base).ok_or("incompatible nested collector domains")?;
                    if items.subset(regions.whole.writes(Types::HASH)) {
                        crate::runtime_hashes::allocate_dictionary(m, id, regions, &mut allocations)?;
                        continue;
                    }
                }
            }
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
                if items.contains(Types::BYTES) && items.subset(Types::OPTIONAL_BYTES) {
                    crate::heap_strings::annotate(&mut m.expressions.borrow_mut(), &array,
                        crate::heap_strings::Slot::StoredArray);
                }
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
                if prefix.pairs.is_empty() {
                    // A probe of an initially empty table must retain the
                    // key tags observed on every outgoing arm. Replay still
                    // checks overwritten and subsequently deleted entries.
                    if let Some(&keys) = self.key_domains.get(&id).filter(|k| k.contains(Types::SYMBOL)) {
                        let regions = crate::heap_regions::Regions::collector(keys, domain, None)
                            .ok_or("loop Hash needs a represented child domain")?;
                        m.expressions.borrow_mut().set_heap_regions(&hash, regions);
                    }
                } else {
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
    let Domain { types, modes, shape, collection } = domain;
    if types.contains(Types::INSTANCE) && (!types.subset(Types::INSTANCE.union(Types::NIL)) || shape.is_none()) {
        return Err("iterator needs a stable instance layout".into());
    }
    let mut arena = m.expressions.borrow_mut();
    let value = arena.fresh(Expr::HandlerValue {
        event, field: field.try_into().map_err(|_| "too many iterator state slots")?,
        non_ascii: None, joined_string: false, shared_heap_read, encoding: modes.singleton(),
        modes: types.contains(Types::BYTES).then_some(modes), element: collection.and_then(|r| r.values(types)).filter(|_| types == Types::ARRAY).map(|items| (items, None)),
    }, types);
    if let Some(regions) = collection {
        arena.set_heap_regions(&value, crate::heap_regions::Regions::wide(regions));
    }
    if let Some(shape) = shape { live::bind(&mut arena, &value, shape); }
    if types == Types::INT {
        // check_integers discharges this assumption on every outgoing edge.
        return Ok(arena.apply(expr::PureOp::BoundedInteger {
            low: crate::integer_limits::MINIMUM as i64, high: crate::integer_limits::MAXIMUM as i64,
        }, vec![value], types));
    }
    Ok(value)
}

const PRESENCE: Domain = Domain { types: Types::BOOL, modes: Modes::EMPTY, shape: None, collection: None };

impl Field {
    // Both source loops and block callbacks need the zero-trip header.
    // The callback may also have saved its entry state before this step.
    pub(crate) fn prepare_initial(&mut self, m: &mut Machine, location: &Location,
        allocations: &mut Vec<Allocation>) -> R<Option<(u64, Value)>>
    {
        let mut binding = None;
        let Some(bounds) = &mut self.domain.collection else { return Ok(None) };
        let types = self.domain.types;
        if types == Types::ARRAY.union(Types::NIL) && self.initial == Value::Nil { return Ok(None); }
        if let Value::Local(id) = self.initial {
            let owned = m.iterator_local_start.is_none_or(|first| id >= first)
                && m.native_frame.as_ref().is_none_or(|frame| id >= frame.first_local)
                && m.source_loop.as_ref().map(|stop| stop.first_local).or(m.suspended_loop)
                    .is_none_or(|first| id >= first)
                && !m.state.aliases.values().any(|v| v == &self.initial);
            if types == Types::HASH && owned && crate::runtime_hashes::empty_collector(&m.state, id) {
                let initial = crate::runtime_hashes::allocate_dictionary(m, id,
                    crate::heap_regions::Regions::writable_hash(Types::OPTIONAL_BYTES), allocations)?;
                binding = Some((id, initial));
            }
        }
        let (pointer, initial) = crate::symbolic::join::collection_operand(m, &m.state, &self.initial)
            .filter(|(pointer, _)| expr::types(pointer) == Some(types))
            .ok_or_else(|| format!("iterator needs a shared initial collection at {location:?} ({:?})", self.initial))?;
        *bounds = bounds.carried(initial);
        self.initial = pointer;
        if types == Types::ARRAY {
            crate::array_contents::publish(&mut m.expressions.borrow_mut(), &self.initial);
        }
        Ok(binding)
    }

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
    // Allocations made after the probe saved the callback's entry state.
    // The ordered replay must see the same bindings as its caller.
    initial_hashes: BTreeMap<u64, Value>,
}

impl Carry {
    pub(super) fn add_storage(&mut self, storage: Self) {
        // Widening can replace the initial scalar transfer on the next
        // retry. Keep it last, after all of the collector allocations.
        debug_assert!(!storage.has_fields());
        self.add_inputs(storage.before);
        self.arrays.extend(storage.arrays);
    }

    pub(super) fn add_inputs(&mut self, actions: Vec<Action>) {
        let at = self.before.len() - usize::from(self.has_fields());
        self.before.splice(at..at, actions);
    }

    fn initialize(&mut self, m: &mut Machine) -> R<()> {
        crate::saved::Headers::require(m, self.slots.values())?;
        let mut allocations = vec![];
        for (location, field) in &mut self.slots {
            if let Some((id, header)) = field.prepare_initial(m, location, &mut allocations)? {
                self.initial_hashes.insert(id, header);
            }
        }
        if !allocations.is_empty() { self.before.push(Action::Materialize { allocations }); }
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
    pub fn widen(&mut self, m: &mut Machine, next: Changes, plan: &Plan) -> R<bool> {
        let initialized = self.has_fields();
        let mut changed = false;
        for (location, observed) in next.slots {
            // Once bound, buffer versions are read through the existing
            // slot below. A private copy made on a replay cannot be an input.
            if initialized && matches!(location, Location::Buffer(_)) { continue; }
            if let Some(field) = self.slots.get_mut(&location) {
                if let Some(incoming) = observed.domain.collection {
                    let prior = field.domain.collection.ok_or("iterator field changes representation")?;
                    let joined = prior.carried(incoming);
                    changed |= joined != prior;
                    field.domain.collection = Some(joined);
                }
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
        for (&id, pointer) in &self.initial_hashes {
            if child.state.runtime_hashes.insert(id, pointer.clone()).is_some_and(|prior| &prior != pointer) {
                return Err("iterator changed an initial Hash binding".into());
            }
        }
        let event = child.expressions.borrow().nodes.len() as u32;
        let mut values = Vec::new();
        for (location, field) in &self.slots {
            let input = field.bind(child, location, event, &mut values, Some(self.event))?;
            location.write(&mut child.state, input)?;
        }
        if store_argument {
            let modes = expression_modes(&child.expressions.borrow(), argument, 32);
            let input = operand(child, event, values.len(), Domain { types: Types::BYTES, modes, shape: None, collection: None }, true)?;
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

    // A local Array can reach the same slot as a previously shared one.
    // Allocate it on the edge that publishes it. Going through the exit
    // state keeps one header even when multiple slots return the same Array.
    pub(super) fn publish_arrays(&self, m: &Machine, entry: &State, plan: &mut Plan, first: usize) -> R<()> {
        let arrays = self.slots.iter().filter_map(|(location, field)|
            (field.domain.types == Types::ARRAY && field.domain.collection.is_some()).then_some(location)
        ).collect::<Vec<_>>();
        if arrays.is_empty() { return Ok(()); }
        for index in 0..plan.nodes.len() {
            let Node::Exit(exit) = &mut plan.nodes[index] else { continue };
            let mut allocations = Vec::new();
            for location in &arrays {
                let field = location.read(&exit.state)?;
                let Value::Local(id) = *exit.state.resolve_alias(slot_value(&field)) else { continue };
                if id < entry.next_id || exit.state.runtime_arrays.contains_key(&id)
                    || exit.state.heap.get(&id).is_none_or(|o| o.kind != "Array")
                { continue; }
                let mut owner = m.clone();
                owner.state = exit.state.clone();
                let Some((array, added)) = crate::fresh_result::collection(&owner, &Value::Local(id), entry.next_id, first)?
                    else { continue };
                if !m.expressions.borrow().heap_regions(&array).is_some_and(|r| r.whole.scalar_array()) {
                    return Err("iterator result needs a scalar Array layout".into());
                }
                std::rc::Rc::make_mut(exit).state.runtime_arrays.insert(id, array);
                allocations.extend(added);
            }
            if allocations.is_empty() { continue; }
            let next = plan.push(Node::Response);
            plan.nodes[next.0 as usize] = std::mem::replace(&mut plan.nodes[index], Node::IteratorHash {
                action: Action::Materialize { allocations }.into(), next,
            });
            if let Some(saved) = plan.iterator_materializations.remove(&index) {
                plan.iterator_materializations.insert(next.0 as usize, saved);
            }
        }
        Ok(())
    }

    // A block can preserve its argument on one edge and replace it on
    // another. Separate a result from a changed header only when its
    // initial value and every replacement are independently separate.
    pub(super) fn project_headers(&self, m: &mut Machine, entry: &State, plan: &Plan) -> R<()> {
        use crate::array_contents::{identity, Relation};
        if entry.array_contents.is_empty() { return Ok(()); }
        let arena = m.expressions.borrow();
        for (location, field) in &self.slots {
            if field.domain.types != Types::ARRAY || field.domain.collection.is_none() { continue; }
            let output = location.read(&m.state)?;
            let Some(key) = identity(&arena, slot_value(&output)) else { continue };
            if !matches!(arena.nodes.get(key.0 as usize), Some(Expr::HandlerValue { event, .. }) if *event == self.event) {
                continue;
            }
            let parameter = location.read(entry)?;
            for header in entry.array_contents.headers() {
                let separate = |state: &State, value: &Value| {
                    let value = state.resolve_alias(value);
                    let pointer = match value {
                        Value::Local(id) => state.runtime_arrays.get(id),
                        Value::Saved(id) => m.shared_saved_collections.get(id),
                        other => Some(other),
                    };
                    pointer.is_some_and(|v| state.array_contents.relation(&arena, header, v) == Some(Relation::Separate))
                };
                if !separate(entry, &field.initial) { continue; }
                let mut valid = true;
                for node in &plan.nodes {
                    let Node::Exit(exit) = node else { continue };
                    let next = location.read(&exit.state)?;
                    let value = exit.state.resolve_alias(slot_value(&next));
                    if value != slot_value(&parameter) && !separate(&exit.state, value) {
                        valid = false;
                        break;
                    }
                }
                if valid { m.state.array_contents.separate(header, key); }
            }
        }
        Ok(())
    }

    pub fn leave(&self, m: &mut Machine, entry: &State, state: &mut State, first: usize) -> R<Option<Action>> {
        let mut values = Vec::new();
        for (location, Field { domain, presence, .. }) in &self.slots {
            let field = location.read(state)?;
            let raw = slot_value(&field);
            let value = if domain.types == Types::ARRAY && domain.collection.is_some()
                && entry.array_contents == state.array_contents
                && slot_value(&location.read(entry)?) == raw
                && entry.resolve_alias(raw) == raw && state.resolve_alias(raw) == raw
            {
                // Passing the identical header back is not an element read.
                raw.clone()
            } else if domain.types == Types::ARRAY.union(Types::NIL) && slot_value(&field) == &Value::Nil {
                Value::Nil
            } else if let Some(domain) = domain.collection {
                let (pointer, actual) = crate::symbolic::join::collection_operand(m, state, slot_value(&field))
                    .ok_or_else(|| format!("iterator lost a shared collection reference at {location:?} ({:?})", slot_value(&field)))?;
                if domain.carried(actual) != domain { return Err("iterator changed its collection bounds".into()); }
                if expr::types(&pointer) == Some(Types::ARRAY) { crate::array_contents::publish(&mut m.expressions.borrow_mut(), &pointer); }
                pointer
            } else { slot_value(&field).clone() };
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
            if !crate::runtime_hashes::type_with_symbol(&value).is_some_and(|ty| ty.subset(domain.types))
                || !expression_modes(&m.expressions.borrow(), &value, 32).subset(domain.modes)
                || (value != Value::Nil && live::shape(&m.expressions.borrow(), &value) != domain.shape)
                || !unchanged_operand(state, &value)
            {
                let arena = m.expressions.borrow();
                return Err(format!(
                    "iterator state escapes its carried domain at {location:?} (types {:?} vs {:?}, modes {:?} vs {:?}, shape {:?} vs {:?}, aliased {})",
                    crate::runtime_hashes::type_with_symbol(&value), domain.types,
                    expression_modes(&arena, &value, 32), domain.modes,
                    live::shape(&arena, &value), domain.shape, !unchanged_operand(state, &value),
                ).into());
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
            // A block can reassign its accumulator to the result of a
            // destructive operation on that same object. The Buffer
            // location already carries the new bytes. Keep the original
            // handle in every direct local that names that version.
            if before.kind == "Frame" {
                let Some(after) = state.heap.get(id).cloned() else { continue };
                if std::rc::Rc::ptr_eq(before, &after) { continue; }
                for (index, (old, new)) in before.data.iter().zip(&after.data).enumerate() {
                    if matches!(old, Value::Dynamic { types: Types::BYTES, .. })
                        && old != new && state.resolve_alias(old) == state.resolve_alias(new)
                        && matches!(crate::capture::slot(entry, *id, 0, index), Ok(Some((_, None))))
                    {
                        Location::Local(*id, index).write(state, old.clone())?;
                    }
                }
            }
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
