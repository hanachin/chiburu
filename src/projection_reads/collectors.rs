//! A projected empty Hash is a read-only copy. A dynamic store must
//! allocate the real Hash where its aliases are still visible.
use super::{Demand, field_value};
use crate::{builtins::Failure, heap_regions::Regions, machine::Machine,
    runtime_hashes::{self, Allocation}, value::Value};

pub(crate) fn request(m: &Machine, target: &Value, contract: &Regions) -> Option<Failure> {
    let formal = &m.native_frame.as_ref()?.projection.as_ref()?.0;
    if !contract.symbol_collector() { return None; }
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
        dictionary: false, collector: Some(Box::new(contract.clone())), domain: None,
        token: formal.token.clone(), following: vec![], reader: None, siblings: Default::default(),
    }))
}

pub(crate) fn prepare(m: &mut Machine, receiver: &Value, demand: Demand, pending: &mut Vec<Allocation>)
    -> Result<(), Failure>
{
    let contract = demand.collector.ok_or("missing projected Hash storage contract")?;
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
