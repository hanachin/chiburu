//! State crossing the back edge of an ordered Ruby block. The first analysis
//! finds candidate locations. The ordered analysis must prove the proposed
//! domains on every exit, including the paths that run an ensure and raise.
use crate::arrays::objects::live;
use crate::instance_projection::{slot, slot_presence, slot_value};
use super::{Action, Completion, Expr, Machine, Node, R, State, Types, Value, expr};
use crate::{plan::Plan, runtime_hashes::{Allocation, collection_slot}};
use crate::ids::ExprId;
use std::collections::BTreeMap;

#[derive(Clone, Eq, PartialEq, Ord, PartialOrd)]
enum Location {
    Buffer(ExprId),
    Local(u64, usize),
    Ivar(u64, String),
    Saved(u64, String),
}

impl Location {
    fn read(&self, state: &State) -> R<Value> {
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

    fn write(&self, state: &mut State, value: Value) -> R<()> {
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
    encoding: Option<expr::Encoding>,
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
    slots: BTreeMap<Location, Field>,
    collections: BTreeMap<u64, Types>,
}

impl Changes {
    pub(super) fn has_collections(&self) -> bool { !self.collections.is_empty() }

    pub(crate) fn observe(&mut self, m: &Machine, entry: &State, plan: &Plan, each: Option<ExprId>) {
        self.visits = Some(plan.instruction_visits);
        for node in &plan.nodes {
            let Node::Exit(exit) = node else { continue };
            // A destructive String operation changes the version named by
            // all aliases, even when no captured local was reassigned.
            if let Some(scope) = each {
                let arena = m.expressions.borrow();
                for (key, value) in exit.state.aliases.iter() {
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
                            domain: Domain { types: Types::BYTES, encoding: arena.encoding(key), shape: None },
                        });
                        if field.domain.encoding != arena.encoding(exit.state.resolve_alias(key)) {
                            field.domain.encoding = None;
                        }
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
                    "Instance" => {
                        for (name, new) in &after.ivars {
                            let old = before.ivars.get(name);
                            if old != Some(new) {
                                self.record(m, &exit.state, Location::Ivar(*id, name.clone()), old, new);
                            }
                        }
                    }
                    "Hash" | "Array" if before.class == before.kind && before.ivars.is_empty()
                        && before.pairs.is_empty() && before.default == Value::Nil
                        && (before.data.is_empty() || before.kind == "Array"
                            && after.data.starts_with(&before.data))
                        && !entry.frozen.contains(id) && !entry.escaped_arrays.contains(id)
                        && !entry.runtime_arrays.contains_key(id) && !entry.runtime_hashes.contains_key(id)
                        && (before.pairs != after.pairs || before.data != after.data) => {
                        let items = after.data.iter().chain(after.pairs.iter().map(|(_, value)| value));
                        let domain = self.collections.entry(*id).or_insert(Types(0));
                        for item in items {
                            if let Some(ty) = expr::types(item) { *domain = domain.union(ty); }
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
                        types: a, shape, encoding: (a == Types::BYTES).then(|| arena.encoding(&initial)).flatten(),
                    },
                    initial,
                    presence: (presence != Value::Bool(true)).then_some(presence),
                });
                field.domain.types = field.domain.types.union(b);
                field.domain.shape = field.domain.shape.or(shape);
                if field.domain.encoding != arena.encoding(new) { field.domain.encoding = None; }
            }
        }
    }

    pub(super) fn prepare(mut self, m: &mut Machine) -> R<Carry> {
        let mut carry = Carry::default();
        let mut allocations = Vec::new();
        for (id, items) in self.collections {
            if items == Types(0) || !items.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL)) {
                return Err("iterator collector needs represented scalar items".into());
            }
            if m.state.heap[&id].kind == "Array" {
                // Preserve the initial prefix even on a zero-trip loop. A
                // String already reachable through the Array must keep its
                // shared identity, not a second private loop-carried buffer.
                let prefix: Vec<_> = m.state.heap[&id].data.iter().map(|item| m.resolve(item)).collect();
                for item in &prefix {
                    if !expr::types(item).is_some_and(|types| types.subset(items)) {
                        return Err("iterator collector needs a represented initial element".into());
                    }
                    if let Value::Dynamic { id, types: Types::BYTES } = item {
                        self.slots.remove(&Location::Buffer(*id));
                    }
                    crate::runtime_hashes::mark_escape(m, item);
                    crate::heap_strings::store(m, crate::heap_strings::Slot::Array, item);
                }
                let (event, array) = collection_slot(m, Types::ARRAY, Some(items));
                allocations.push(Allocation::Array { event, items: prefix, frozen: false });
                carry.arrays.push(array.clone());
                m.expressions.borrow_mut().set_heap_regions(&array, crate::heap_regions::Regions::writable_array(items));
                m.state.runtime_arrays.insert(id, array);
            } else {
                let (event, hash) = collection_slot(m, Types::HASH, Some(items.union(Types::NIL)));
                allocations.push(Allocation::Hash { event, pairs: vec![], types: Types::HASH, frozen: false });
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
    let Domain { types, encoding, shape } = domain;
    if types.contains(Types::INSTANCE) && (!types.subset(Types::INSTANCE.union(Types::NIL)) || shape.is_none()) {
        return Err("iterator needs a stable instance layout".into());
    }
    let mut arena = m.expressions.borrow_mut();
    let value = arena.fresh(Expr::HandlerValue {
        event, field: field.try_into().map_err(|_| "too many iterator state slots")?,
        joined_string: false, shared_heap_read, encoding, modes: None, element: None,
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

const PRESENCE: Domain = Domain { types: Types::BOOL, encoding: None, shape: None };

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
    fn initialize(&mut self, m: &mut Machine) -> R<()> {
        self.event = m.expressions.borrow().nodes.len() as u32;
        let mut values = vec![];
        // A literal may have a known encoding while a shared HandlerValue
        // holding it can alias a retagged string. Start with the guarantee
        // of the actual loop operand so that this alone needs no retry.
        let shared_retags = m.expressions.borrow().shared_string_retags;
        for (location, field) in &mut self.slots {
            if !matches!(location, Location::Buffer(_)) {
                if shared_retags { field.domain.encoding = None; }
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
    pub fn widen(&mut self, m: &mut Machine, entry: &State, plan: &Plan) -> R<bool> {
        let initialized = self.has_fields();
        let mut next = Changes::default();
        next.observe(m, entry, plan, None);
        let mut changed = false;
        for (location, observed) in next.slots {
            if let Some(field) = self.slots.get_mut(&location) {
                let types = field.domain.types.union(observed.domain.types);
                field.domain.shape = field.domain.shape.or(observed.domain.shape);
                changed |= types != field.domain.types;
                field.domain.types = types;
                if field.domain.encoding.is_some() && field.domain.encoding != observed.domain.encoding {
                    field.domain.encoding = None;
                    changed = true;
                }
            } else {
                self.slots.insert(location, observed);
                changed = true;
            }
        }
        // The probe may have seen only the first iteration. A fixed
        // encoding must also hold after every path through the loop body.
        for (location, field) in &mut self.slots {
            if !matches!(location, Location::Buffer(_)) || field.domain.encoding.is_none() { continue; }
            for node in &plan.nodes {
                let Node::Exit(exit) = node else { continue };
                if m.expressions.borrow().encoding(&location.read(&exit.state)?) != field.domain.encoding {
                    field.domain.encoding = None;
                    changed = true;
                    break;
                }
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
            let encoding = child.expressions.borrow().encoding(argument);
            let input = operand(child, event, values.len(), Domain { types: Types::BYTES, encoding, shape: None }, true)?;
            values.push(std::mem::replace(argument, input));
            crate::runtime_hashes::mark_escape(child, argument);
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
                || domain.encoding.is_some_and(|enc| m.expressions.borrow().encoding(&value) != Some(enc))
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
