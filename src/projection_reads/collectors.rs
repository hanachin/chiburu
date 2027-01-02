//! A projected empty Hash is a read-only copy. A dynamic store must
//! allocate the real Hash where its aliases are still visible.
use super::{Demand, field_value};
use crate::{builtins::Failure, heap_regions::Regions, machine::Machine,
    runtime_hashes::{self, Allocation}, value::Value};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Request {
    Hash(Box<Regions>),
    ObjectIndex(crate::ids::ExprId),
    FrozenArray(u64),
}

pub(crate) fn request(m: &Machine, target: &Value, contract: &Regions) -> Option<Failure> {
    if !contract.symbol_collector() { return None; }
    storage(m, target, Request::Hash(Box::new(contract.clone())))
}

pub(crate) fn object_index(m: &Machine, target: &Value, rows: crate::ids::ExprId) -> Option<Failure> {
    storage(m, target, Request::ObjectIndex(rows))
}

fn storage(m: &Machine, target: &Value, request: Request) -> Option<Failure> {
    let formal = &m.native_frame.as_ref()?.projection.as_ref()?.0;
    let path = if let Some(object) = formal.object(target) {
        if object.argument.is_some() || object.frozen || !object.exact_collection { return None; }
        object.path.clone()
    } else {
        // A second store can widen a child layout after the original
        // field has already been replaced by a shared parameter.
        formal.objects.iter().filter(|o| o.argument.is_none()).find_map(|o| {
            let (key, _) = o.object.ivars.iter().find(|(_, v)| *v == target)?;
            let mut path = o.path.clone();
            path.push(key.clone());
            Some(path)
        })?
    };
    if path.is_empty() { return None; }
    Some(Failure::NeedProjection(Demand {
        record: formal.record, function: formal.function, argument: None, path, writable: true,
        dictionary: false, storage: Some(request), domain: None,
        token: formal.token.clone(), following: vec![], reader: None, siblings: Default::default(),
    }))
}

pub(crate) fn prepare(m: &mut Machine, receiver: &Value, demand: Demand, pending: &mut Vec<Allocation>,
    frozen: &mut std::collections::BTreeSet<u64>) -> Result<(), Failure>
{
    let contract = match demand.storage {
        Some(Request::Hash(contract)) => contract,
        Some(Request::ObjectIndex(rows)) => {
            // Rebase the path, never the callee's local object number.
            let mut target = receiver;
            for name in &demand.path {
                target = field_value(m.state.object(target)?, name).ok_or("projected index owner is missing")?;
            }
            if let Some(outer) = object_index(m, target, rows) { return Err(outer); }
            let id = target.local()?;
            if m.source_loop.as_ref().map(|stop| stop.first_local).or(m.suspended_loop)
                .is_some_and(|first| id < first)
            {
                return Err(Failure::NeedLoopInputs(vec![crate::source_while::Input::ObjectIndex { id, rows }]));
            }
            return Err("object index needs its allocating loop".into());
        }
        Some(Request::FrozenArray(saved)) => {
            if !frozen.insert(saved) { return Err("unresolved frozen Array parameter".into()); }
            return Ok(());
        }
        None => return Err("missing storage demand".into()),
    };
    let mut target = receiver;
    for name in &demand.path {
        target = field_value(m.state.object(target)?, name).ok_or("projected Hash owner is missing")?;
    }
    if let Some(outer) = request(m, target, &contract) { return Err(outer); }
    let id = target.local()?;
    if m.source_loop.as_ref().map(|stop| stop.first_local).or(m.suspended_loop)
        .is_some_and(|first| id < first)
    {
        return Err(Failure::NeedHashPromotion(id, Some(contract)));
    }
    if let Some(hash) = m.state.runtime_hashes.get(&id) {
        let mut arena = m.expressions.borrow_mut();
        if !pending.iter().any(|item| matches!(item, Allocation::Hash { event, .. }
            if matches!(hash, Value::Dynamic { id, .. } if id.0 == *event)))
            || !arena.heap_regions(hash).is_some_and(|old| contract.widens_collector(old))
        {
            return Err("cannot widen a projected Hash outside its allocation".into());
        }
        arena.set_heap_regions(hash, *contract);
    } else {
        runtime_hashes::allocate_dictionary(m, id, *contract, pending)?;
    }
    Ok(())
}

// A frozen container can still hold mutable objects. If it escapes into
// a shared cell, keep the caller's header even after replacing the cell.
pub(crate) fn frozen_input(m: &Machine, value: &Value) -> Option<Failure> {
    let formal = &m.native_frame.as_ref()?.projection.as_ref()?.0;
    let saved = match value {
        Value::Saved(id) => *id,
        Value::Local(id) if m.state.frozen.contains(id)
            && m.state.heap.get(id)?.kind == "Array" && !m.state.runtime_arrays.contains_key(id) => {
            m.state.aliases.iter().find_map(|(key, alias)| match key {
                Value::Saved(saved) if alias == value => Some(*saved),
                _ => None,
            })?
        }
        _ => return None,
    };
    let obj = m.world.objects.get(&saved)?;
    if obj["kind"] != "Array" || obj["frozen"] != true { return None; }
    Some(Failure::NeedProjection(Demand {
        record: formal.record, function: formal.function, argument: None, path: vec![], writable: true,
        dictionary: false, storage: Some(Request::FrozenArray(saved)), domain: None,
        token: formal.token.clone(), following: vec![], reader: None, siblings: Default::default(),
    }))
}

impl super::Formal {
    pub(crate) fn frozen_inputs<'a>(&self, record: u64, graph: &'a super::Graph) -> impl Iterator<Item = u64> + 'a {
        let same = self.record == record;
        graph.frozen_inputs.keys().copied().filter(move |_| same)
    }
}

impl super::Graph {
    pub(crate) fn frozen_parameter(&self, index: usize) -> bool {
        self.frozen_inputs.values().any(|&slot| slot == index)
    }

    pub(crate) fn borrow_frozen_array(&mut self, m: &mut Machine, saved: u64,
        fields: &mut Vec<Value>, pending: &mut Vec<Allocation>) -> Result<(), Failure>
    {
        use crate::{expr::Types, recursive_methods::{Kind, projected_field}};
        let pointer = published_array(m, saved, pending)?;
        let Some((kind @ Kind::FreshHeap(Types::ARRAY, _), actual)) = projected_field(m, &pointer) else {
            return Err("frozen Array input needs a represented layout".into());
        };
        self.frozen_inputs.insert(saved, self.parameters.len());
        self.parameters.push(kind);
        fields.push(actual);
        Ok(())
    }
}

pub(crate) fn published_array(m: &mut Machine, saved: u64, pending: &mut Vec<Allocation>)
    -> Result<Value, Failure>
{
    use crate::expr::Types;
    let value = m.resolve(&Value::Saved(saved));
    if let Some(outer) = frozen_input(m, &value) { return Err(outer); }
    let value = m.materialize(&value)?;
    let pointer = match value {
        Value::Local(id) if m.state.frozen.contains(&id) => {
            if let Some(published) = m.state.runtime_arrays.get(&id) {
                published.clone()
            } else {
                if m.source_loop.is_some() || m.suspended_loop.is_some() {
                    return Err(Failure::NeedLoopInputs(vec![crate::source_while::Input::FrozenInput(saved)]));
                }
                if m.native_frame.is_some() {
                    return Err("frozen Array requires a projected enclosing allocation".into());
                }
                let (pointer, allocations) = crate::fresh_result::share(m, &value)?
                    .ok_or("frozen Array requires shared storage")?;
                pending.extend(allocations);
                pointer
            }
        }
        Value::Dynamic { types: Types::ARRAY, .. } if m.state.frozen_arrays.contains(&value) => value,
        _ => return Err("frozen input lost its original Array".into()),
    };
    Ok(pointer)
}
