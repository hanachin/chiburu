//! State crossing the back edge of an ordered Ruby block. The first analysis
//! finds candidate locations. The ordered analysis must prove the proposed
//! domains on every exit, including the paths that run an ensure and raise.
use super::{Action, Expr, Machine, Node, R, State, Types, Value, expr};
use crate::{plan::Plan, runtime_hashes::{Allocation, collection_slot}};
use std::collections::BTreeMap;

#[derive(Clone, Eq, PartialEq, Ord, PartialOrd)]
enum Location {
    Local(u64, usize),
    Ivar(u64, String),
}

impl Location {
    fn read(&self, state: &State) -> R<Value> {
        let value = match self {
            Self::Local(id, index) => state.heap.get(id).and_then(|o| o.data.get(*index)),
            Self::Ivar(id, name) => state.heap.get(id).and_then(|o| o.ivars.get(name)),
        };
        Ok(value.ok_or("iterator lost a carried location")?.clone())
    }

    fn write(&self, state: &mut State, value: Value) -> R<()> {
        match self {
            Self::Local(id, index) => state.write_frame_slot(&Value::Local(*id), *index, value)?,
            Self::Ivar(id, name) => *state = state.write(&Value::Local(*id), name, value)?,
        }
        Ok(())
    }
}

#[derive(Clone, Copy)]
struct Domain {
    types: Types,
    encoding: Option<expr::Encoding>,
}

#[derive(Default)]
pub(crate) struct Changes {
    pub visits: Option<u64>,
    slots: BTreeMap<Location, Domain>,
    collections: BTreeMap<u64, Types>,
}

impl Changes {
    pub(crate) fn observe(&mut self, m: &Machine, entry: &State, plan: &Plan) {
        self.visits = Some(plan.instruction_visits);
        for node in &plan.nodes {
            let Node::Exit(exit) = node else { continue };
            for (id, before) in &entry.heap {
                let Some(after) = exit.state.heap.get(id) else { continue };
                if std::rc::Rc::ptr_eq(before, after) || before == after { continue; }
                match before.kind.as_str() {
                    "Frame" => {
                        for (index, (old, new)) in before.data.iter().zip(&after.data).enumerate() {
                            if old != new && matches!(crate::capture::slot(entry, *id, 0, index), Ok(Some((_, None)))) {
                                self.record(m, Location::Local(*id, index), old, new);
                            }
                        }
                    }
                    "Instance" => {
                        for (name, old) in &before.ivars {
                            if let Some(new) = after.ivars.get(name) {
                                if old != new { self.record(m, Location::Ivar(*id, name.clone()), old, new); }
                            }
                        }
                    }
                    "Hash" | "Array" if before.class == before.kind && before.ivars.is_empty()
                        && before.pairs.is_empty() && before.data.is_empty() && before.default == Value::Nil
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
        }
    }

    fn record(&mut self, m: &Machine, location: Location, old: &Value, new: &Value) {
        let old = m.resolve(old);
        if old == *new { return; }
        if let (Some(a), Some(b)) = (expr::types(&old), expr::types(new)) {
            let domain = a.union(b);
            if domain.subset(Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT)) {
                let arena = m.expressions.borrow();
                let slot = self.slots.entry(location).or_insert(Domain {
                    types: a, encoding: (a == Types::BYTES).then(|| arena.encoding(&old)).flatten(),
                });
                slot.types = slot.types.union(b);
                if slot.encoding != arena.encoding(new) { slot.encoding = None; }
            }
        }
    }

    pub(super) fn prepare(self, m: &mut Machine) -> R<Carry> {
        let mut carry = Carry::default();
        let mut allocations = Vec::new();
        for (id, items) in self.collections {
            if items == Types(0) || !items.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL)) {
                return Err("iterator collector needs represented scalar items".into());
            }
            if m.state.heap[&id].kind == "Array" {
                let (event, array) = collection_slot(m, Types::ARRAY, Some(items));
                allocations.push(Allocation::Array { event, items: vec![], frozen: false });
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
        if !self.slots.is_empty() {
            carry.event = m.expressions.borrow().nodes.len() as u32;
            let mut values = vec![];
            // A parallel assignment can move a string into a different
            // slot on the second trip. Keep the encoding only if all
            // string slots agree. Type membership is checked per edge.
            let mut encodings = self.slots.values()
                .filter(|slot| slot.types.contains(Types::BYTES))
                .map(|slot| slot.encoding);
            let encoding = encodings.next().flatten().filter(|e| encodings.all(|other| other == Some(*e)));
            for (location, mut domain) in self.slots {
                if domain.types.contains(Types::BYTES) { domain.encoding = encoding; }
                let initial = m.resolve(&location.read(&m.state)?);
                // With zero trips the outgoing slot still aliases the original.
                crate::runtime_hashes::mark_escape(m, &initial);
                let value = operand(m, carry.event, carry.slots.len(), domain)?;
                location.write(&mut m.state, value)?;
                carry.slots.push((location, domain, initial.clone()));
                values.push(initial);
            }
            carry.before.push(Action::HandlerValues { event: carry.event, values });
            m.reload()?;
        }
        Ok(carry)
    }
}

fn operand(m: &Machine, event: u32, field: usize, domain: Domain) -> R<Value> {
    let Domain { types, encoding } = domain;
    let mut arena = m.expressions.borrow_mut();
    let value = arena.fresh(Expr::HandlerValue {
        event, field: field.try_into().map_err(|_| "too many iterator state slots")?,
        joined_string: false, shared_heap_read: true, encoding, modes: None, element: None,
    }, types);
    if types == Types::INT {
        // check_integers discharges this assumption on every outgoing edge.
        return Ok(arena.apply(expr::PureOp::BoundedInteger {
            low: crate::integer_limits::MINIMUM as i64, high: crate::integer_limits::MAXIMUM as i64,
        }, vec![value], types));
    }
    Ok(value)
}

#[derive(Default)]
pub(super) struct Carry {
    pub before: Vec<Action>,
    pub arrays: Vec<Value>,
    event: u32,
    slots: Vec<(Location, Domain, Value)>,
}

impl Carry {
    // Snapshot the inputs before executing the block. A result or exception
    // message can still use the old values after the parallel assignment.
    pub fn enter(&self, child: &mut Machine, argument: &mut Value) -> R<Option<Action>> {
        let store_argument = self.before.iter().any(|action| matches!(action, Action::Materialize { .. }))
            && expr::types(argument) == Some(Types::BYTES);
        if !store_argument && self.slots.is_empty() { return Ok(None); }
        let event = child.expressions.borrow().nodes.len() as u32;
        let mut values = Vec::new();
        for (location, domain, _) in &self.slots {
            let input = operand(child, event, values.len(), *domain)?;
            location.write(&mut child.state, input)?;
            // A read outside the loop can be memoized for the request.
            // This read belongs to the iteration, even on the first trip.
            values.push(operand(child, self.event, values.len(), *domain)?);
        }
        if store_argument {
            let encoding = child.expressions.borrow().encoding(argument);
            let input = operand(child, event, values.len(), Domain { types: Types::BYTES, encoding })?;
            values.push(std::mem::replace(argument, input));
            crate::runtime_hashes::mark_escape(child, argument);
        }
        Ok(Some(Action::HandlerValues { event, values }))
    }

    pub fn check_integers(&self, m: &Machine, entry: &State, plan: &Plan) -> R<()> {
        for (location, domain, initial) in &self.slots {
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

    pub fn leave(&self, m: &mut Machine, entry: &State, state: &mut State, first: usize) -> R<Option<Action>> {
        let mut values = Vec::new();
        for (location, domain, _) in &self.slots {
            let value = location.read(state)?;
            if !expr::types(&value).is_some_and(|ty| ty.subset(domain.types))
                || domain.encoding.is_some_and(|enc| m.expressions.borrow().encoding(&value) != Some(enc))
                || state.aliases.contains_key(&value)
            {
                return Err("iterator state escapes its carried domain".into());
            }
            if matches!(&value, Value::Dynamic { id, .. } if (id.0 as usize) < first) {
                crate::runtime_hashes::mark_escape(m, &value);
            }
            values.push(value);
            location.write(state, location.read(entry)?)?;
        }
        // Ruby reads follow aliases. Saving and restoring a reference can
        // replace a stale handle with the caller's current handle.
        for (id, before) in &entry.heap {
            if before.kind != "Instance" { continue; }
            for (name, old) in &before.ivars {
                if let Some(new) = state.heap.get(id).and_then(|o| o.ivars.get(name)) {
                    if old != new && m.resolve(old) == *new {
                        *state = state.write(&Value::Local(*id), name, old.clone())?;
                    }
                }
            }
        }
        Ok((!values.is_empty()).then_some(Action::HandlerValues { event: self.event, values }))
    }
}
