//! Promote a collection owned by a completed native activation.
use crate::{
    builtins::Failure, expr::{self, Expr, Types}, machine::Machine,
    runtime_hashes::{Action, Allocation}, value::Value,
};
use std::{borrow::Cow, collections::{HashMap, HashSet}};

use crate::heap_regions::{Layer, Regions, Site, COLLECTIONS};

pub(crate) fn collection(
    m: &Machine, value: &Value, first_local: u64, first_expression: usize,
) -> Result<Option<(Value, Vec<Allocation>)>, Failure> {
    Ok(prepare(m, value, first_local, first_expression, false, false)?
        .map(|(value, graph)| (value, graph.allocations)))
}

/// Install caller-owned plain collections in runtime storage without
/// changing their local IDs. All aliases then use the same runtime headers.
pub(crate) fn share(
    m: &mut Machine, value: &Value,
) -> Result<Option<(Value, Vec<Allocation>)>, Failure> {
    share_storage(m, value, false)
}

pub(crate) fn share_hash_receiver(
    m: &mut Machine, value: &Value,
) -> Result<Option<(Value, Vec<Allocation>)>, Failure> {
    share_storage(m, value, true)
}

fn share_storage(
    m: &mut Machine, value: &Value, hash_receiver: bool,
) -> Result<Option<(Value, Vec<Allocation>)>, Failure> {
    let Some((pointer, graph)) = prepare(m, value, 0, 0, true, hash_receiver)? else {
        return Ok(None);
    };
    let Graph { slots, allocations, strings, m: source, .. } = graph;
    // Publish aliases only once the complete graph has been accepted.
    if let Cow::Owned(staged) = source {
        m.state = staged.state;
        m.region_materializations = staged.region_materializations;
    }
    let arrays = slots.values().filter(|slot| expr::types(slot) == Some(Types::ARRAY))
        .filter_map(|array| {
            let Value::Dynamic { id, .. } = array else { return None };
            let items = allocations.iter().find_map(|allocation| match allocation {
                Allocation::Array { event, items, .. } if *event == id.0 => Some(items),
                _ => None,
            })?;
            Some((array, items))
        });
    for (array, items) in arrays {
        m.array_facts.note_array_allocation(
            &m.expressions.borrow(), array, items, &allocations, &mut m.iterator_hash_reads,
        );
    }
    for (id, slot) in slots {
        if expr::types(&slot) == Some(Types::ARRAY) {
            m.state.runtime_arrays.insert(id, slot);
        } else {
            if let Some(object) = m.state.heap.get(&id) {
                let arena = m.expressions.borrow();
                let keys = object.pairs.iter().map(|(key, _)| m.resolve(key)).collect::<Vec<_>>();
                m.iterator_hash_reads.keys(&slot, &arena, keys.iter());
            }
            m.state.runtime_hashes.insert(id, slot);
        }
    }
    for (_, item) in strings {
        crate::runtime_hashes::mark_escape(m, &item);
    }
    Ok(Some((pointer, allocations)))
}

fn prepare<'a>(
    m: &'a Machine, value: &Value, first_local: u64, first_expression: usize, share: bool, hash_receiver: bool,
) -> Result<Option<(Value, Graph<'a>)>, Failure> {
    let Value::Local(id) = value else { return Ok(None) };
    if m.state.runtime_arrays.contains_key(id) || m.state.runtime_hashes.contains_key(id)
        || m.state.object(value).is_err() || *id < first_local
    {
        return Ok(None);
    }
    let object = m.state.object(value)?;
    if !matches!(object.kind.as_str(), "Array" | "Hash")
        || object.kind != object.class && !(hash_receiver && object.kind == "Hash")
    {
        return Ok(None);
    }
    let checkpoint = m.expressions.borrow().nodes.len();
    let mut graph = Graph { m: Cow::Borrowed(m), first_local, first_expression, share, hash_receiver, slots: HashMap::new(),
        active: HashSet::new(), allocations: Vec::new(), nodes: HashMap::new(), strings: Vec::new() };
    let value = match graph.value(value, 0) {
        Ok(value) => value,
        Err(error) => {
            m.expressions.borrow_mut().truncate(checkpoint);
            return Err(error);
        }
    };
    for (slot, item) in &graph.strings {
        crate::heap_strings::store(&graph.m, *slot, item);
    }
    for slot in graph.slots.values() {
        let arena = m.expressions.borrow();
        let domains = Regions::for_allocation(slot, &graph.nodes, |value| arena.heap_regions(value).cloned());
        drop(arena);
        m.expressions.borrow_mut().set_heap_regions(slot, domains);
    }
    Ok(Some((value, graph)))
}

struct Graph<'a> {
    m: Cow<'a, Machine>,
    first_local: u64,
    first_expression: usize,
    share: bool,
    hash_receiver: bool,
    slots: HashMap<u64, Value>,
    active: HashSet<u64>,
    allocations: Vec<Allocation>,
    nodes: HashMap<Value, Site>,
    strings: Vec<(crate::heap_strings::Slot, Value)>,
}

impl Graph<'_> {
    // An initialized collection may still contain snapshot references.
    // Resolve each through the same request-local alias map, including
    // repeated elements and members also referenced outside the collection.
    fn member(&mut self, value: &Value) -> Result<Value, Failure> {
        let value = self.m.resolve(value);
        if self.share && matches!(value, Value::Saved(_)) {
            return self.m.to_mut().materialize(&value).map_err(Failure::from);
        }
        Ok(value)
    }

    fn value(&mut self, value: &Value, depth: usize) -> Result<Value, Failure> {
        let value = self.member(value)?;
        if self.share {
            crate::saved::require_shared_array(&self.m, &value)?;
        }
        let value = if self.share {
            if let Value::Local(id) = &value {
                if let Some(shared) = self.m.state.runtime_arrays.get(id).or_else(|| self.m.state.runtime_hashes.get(id)) {
                    let class = self.m.state.heap.get(id).ok_or("runtime collection object missing")?.class.as_str();
                    if !matches!(class, "Array" | "Hash") && !self.m.world.runtime_classes.represented_hash(class) {
                        return Err("shared collection element needs its receiver class".into());
                    }
                    shared.clone()
                } else {
                    value
                }
            } else {
                value
            }
        } else {
            value
        };
        let types = crate::runtime_hashes::type_with_symbol(&value);
        let fail = || Failure::from(format!(
            "native collection result needs fresh plain storage and represented elements (depth {depth}, types {types:?})"
        ));
        if depth == 64 { return Err(fail()); }
        if types == Some(Types::INT) {
            let Some((low, high)) = self.m.expressions.borrow().integer_interval(&value, 64) else {
                return Err("native collection result has an unbounded Integer".into());
            };
            if low < crate::integer_limits::MINIMUM || high > crate::integer_limits::MAXIMUM {
                return Err("native collection result Integer exceeds the runtime range".into());
            }
            return Ok(value);
        }
        if types.is_some_and(|types| types.subset(Types::NIL.union(Types::BOOL).union(Types::SYMBOL))) {
            return Ok(value);
        }
        if types.is_some_and(|types| types.subset(Types::OPTIONAL_BYTES)) {
            let arena = self.m.expressions.borrow();
            if self.share || arena.encoding(&value).is_some() &&
                (crate::return_region::private_string(&arena, &value, self.first_expression, &[], 0)
                    || arena.shared_string(&value, 64)
                    || arena.hash_pair_field(&value, 0)
                    || self.m.native_frame.as_ref().is_some_and(|frame| frame.arguments.contains(&value)))
            {
                return Ok(value);
            }
            return Err(format!("native collection result needs a borrowable String at depth {depth}, encoding {:?}",
                arena.encoding(&value)).into());
        }
        if types.is_some_and(|types| types.subset(COLLECTIONS.union(Types::NIL)))
            && crate::runtime_hashes::collection_origin(&self.m, &value)
        {
            return Ok(value);
        }
        let id = value.local().map_err(|_| fail())?;
        if self.active.contains(&id) {
            return Err("cyclic argument collection needs allocation before fill".into());
        }
        if let Some(slot) = self.slots.get(&id) {
            return Ok(slot.clone());
        }
        let object = self.m.state.object_ref(&value)?.clone();
        let ordinary = object.class == object.kind || (depth == 0 && self.hash_receiver && object.kind == "Hash");
        if id < self.first_local || !ordinary || !object.ivars.is_empty()
            || object.default != Value::Nil
            || self.m.state.escaped_arrays.contains(&id)
        {
            return Err(format!("native collection result needs fresh plain storage at depth {depth} (class {}, fresh {}, escaped {})",
                object.class, id >= self.first_local, self.m.state.escaped_arrays.contains(&id)).into());
        }
        let frozen = self.m.state.frozen.contains(&id);
        if frozen && !self.m.expressions.borrow().shared_collection_freeze {
            return Err(Failure::NeedSharedCollectionFreeze);
        }
        // Publish the slot before walking children so aliases and cycles refer
        // to one header. All headers are allocated before the fill effects.
        let types = match object.kind.as_str() {
            "Array" => Types::ARRAY,
            "Hash" => Types::HASH,
            _ => return Err(fail()),
        };
        let mut arena = self.m.expressions.borrow_mut();
        let event = arena.nodes.len() as u32;
        let slot = arena.fresh(Expr::CollectionSlot { event, values: None }, types);
        drop(arena);
        self.slots.insert(id, slot.clone());
        let index = self.allocations.len();
        if self.share {
            self.active.insert(id);
        } else {
            self.allocations.push(Allocation::Array { event, items: Vec::new(), frozen });
        }
        let mut elements = Types(0);
        let mut children = Vec::new();
        let mut known_keys = Vec::new();
        let mut observe = |item: &Value| -> Result<(), Failure> {
            let types = crate::runtime_hashes::type_with_symbol(item).ok_or_else(fail)?;
            elements = elements.union(types);
            if types.contains(COLLECTIONS) {
                children.push(item.clone());
            }
            Ok(())
        };
        let allocation = if types == Types::ARRAY {
            let mut items = Vec::new();
            for item in &object.data {
                let item = self.value(item, depth + 1)?;
                observe(&item)?;
                self.strings.push((crate::heap_strings::Slot::Array, item.clone()));
                items.push(item);
            }
            Allocation::Array { event, items, frozen }
        } else {
            let mut pairs = Vec::new();
            for (key, item) in &object.pairs {
                let key = self.member(key)?;
                if expr::types(&key) != Some(Types::BYTES) {
                    return Err("native collection result Hash needs String keys".into());
                }
                let item = self.value(item, depth + 1)?;
                self.strings.push((crate::heap_strings::Slot::Hash, item.clone()));
                observe(&item)?;
                if let Some(key_bytes) = self.m.expressions.borrow().literal_bytes(&key).filter(|bytes| bytes.is_ascii()) {
                    known_keys.push((key_bytes, item.clone()));
                }
                let pair = self.m.expressions.borrow_mut().fresh(Expr::ArrayLiteral { items: vec![key, item] }, Types::ARRAY);
                pairs.push(pair);
            }
            Allocation::Hash { event, pairs, types, frozen }
        };
        let values = elements.union(if depth == 0 && self.hash_receiver {
            Types::OPTIONAL_BYTES
        } else {
            Types::NIL
        });
        let items = match &allocation {
            Allocation::Array { items, .. } if values.contains(COLLECTIONS) => Some(items.clone()),
            _ => None,
        };
        let pairs = match &allocation {
            Allocation::Hash { pairs, .. } if values.contains(COLLECTIONS)
                && pairs.len() == known_keys.len() => Some(known_keys),
            _ => None,
        };
        // An unindexed alias can write only values compatible with every
        // index another alias can read precisely. Hash keys also need a
        // complete schema for a shallow merge.
        let array_writes = items.as_ref().map_or(values.0, |items| {
            items.iter().fold(values.0, |allowed, item| {
                allowed & crate::runtime_hashes::type_with_symbol(item).expect("represented array element").union(Types::NIL).0
            })
        });
        let hash_writes = if pairs.is_some() { Types::NIL.0 } else { values.0 };
        let layer = if types == Types::ARRAY {
            Layer { arrays: values.0, array_writes, ..Default::default() }
        } else {
            Layer { hashes: values.0, hash_writes, ..Default::default() }
        };
        self.nodes.insert(slot.clone(), Site { layer, edges: children, items, pairs });
        self.m.expressions.borrow_mut().nodes[event as usize] = Expr::CollectionSlot { event, values: Some(values) };
        if self.share {
            self.active.remove(&id);
            self.allocations.push(allocation);
        } else {
            self.allocations[index] = allocation;
        }
        Ok(slot)
    }
}

pub(crate) fn lower(
    completion: crate::machine::Completion, allocations: Vec<Allocation>, plan: &mut crate::plan::Plan,
    slot: crate::ids::NodeId, machine: Machine, parameters: &[crate::ids::ExprId], first_expression: usize,
) {
    let shape = crate::array_facts::returned_shape(
        &completion, &plan.expressions.borrow(), &machine.array_facts, &machine.iterator_hash_reads, &allocations, first_expression, parameters,
    );
    let keys = crate::hash_read_facts::returned_keys(&completion, &plan.expressions.borrow(), &allocations);
    let exit = plan.push(crate::plan::Node::Exit(std::rc::Rc::new(crate::plan::Exit {
        completion, state: machine.state, effects: Vec::new(),
    })));
    if let Some(shape) = shape { plan.native_exit_array_shapes.insert(exit, shape); }
    if let Some(keys) = keys { plan.native_exit_hash_keys.insert(exit, keys); }
    plan.nodes[slot.0 as usize] = crate::plan::Node::IteratorHash {
        action: (Action::FreshCollection { allocations }).into(), next: exit,
    };
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::World;

    fn with_saved_elements() -> Machine {
        Machine::new(World::new(serde_json::json!({
            "classes": {"String": {"id": 1}, "Array": {"id": 2}}, "methods": {}, "ireps": [],
            "objects": [
                {"id": 10, "kind": "Array", "frozen": false, "elements": [{"ref": 11}, {"ref": 11}]},
                {"id": 11, "kind": "String", "frozen": false, "bytes": "6162"},
                {"id": 12, "kind": "Array", "frozen": false, "elements": [{"ref": 11}, {"ref": 13}]},
                {"id": 13, "kind": "Object"}
            ]
        })).unwrap()).unwrap()
    }

    #[test]
    fn publishing_an_initialized_array_reuses_the_same_member_inside_and_outside_the_array() {
        let mut m = with_saved_elements();
        let local = m.materialize(&Value::Saved(10)).unwrap();
        let (_, allocations) = share(&mut m, &local).unwrap().unwrap();
        let [Allocation::Array { items, .. }] = allocations.as_slice() else { panic!() };
        let external = m.materialize(&Value::Saved(11)).unwrap();
        assert_eq!(items, &[external.clone(), external]);
    }

    #[test]
    fn a_rejected_member_does_not_leave_an_alias_to_a_discarded_expression() {
        let mut m = with_saved_elements();
        let local = m.materialize(&Value::Saved(12)).unwrap();
        let first = m.expressions.borrow().nodes.len();
        assert!(matches!(share(&mut m, &local), Err(Failure::Refusal(_))));
        assert_eq!(m.resolve(&Value::Saved(11)), Value::Saved(11));
        assert_eq!(m.expressions.borrow().nodes.len(), first);
        assert!(m.state.runtime_arrays.is_empty());
    }
}
