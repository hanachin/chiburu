//! Pass a private Ruby object graph between consecutive callbacks.
use super::{Node, NodeId, Plan, R, State, Value};
use std::rc::Rc;

/// Caller state has already been proved invariant. Only import objects
/// reachable from the return value. A local id is meaningful in the child
/// heap, and may otherwise be reused by the next callback.
pub(crate) fn retain_result(target: &mut State, source: &State, result: &Value) -> R<()> {
    let Value::Local(root) = result else { return Ok(()) };
    if target.heap.contains_key(root) { return Ok(()); }
    let mut scan = crate::reference_scan::Scan::default();
    let mut pending = vec![*root];
    let first = target.next_id;
    while let Some(id) = pending.pop() {
        if target.heap.contains_key(&id) { continue; }
        let object = source.heap.get(&id).ok_or("missing callback result object")?;
        if id < first || object.kind == "Frame" || source.runtime_arrays.contains_key(&id)
            || source.runtime_hashes.contains_key(&id) || source.escaped_arrays.contains(&id)
        { return Err("callback result needs a live frame or runtime storage".into()); }
        // Install the identity before following edges, including back edges.
        target.heap.insert(id, object.clone());
        if source.frozen.contains(&id) { target.frozen.insert(id); }
        target.next_id = target.next_id.max(id + 1);
        scan.object(object, &mut pending);
    }
    Ok(())
}

/// A local id alone cannot distinguish objects allocated in separate
/// branches. Require matching reference edges and select the scalar fields
/// along the same predicate that chose the original allocation.
pub(super) fn retain_exits(state: &mut State, plan: &Plan, node: NodeId, value: &Value) -> R<()> {
    match plan.get(node) {
        Node::Exit(exit) => retain_result(state, &exit.state, value),
        Node::Branch { test, yes, no } => {
            let first = state.next_id;
            let mut other = state.clone();
            retain_exits(state, plan, *yes, value)?;
            retain_exits(&mut other, plan, *no, value)?;
            if state.heap.len() != other.heap.len() || state.frozen != other.frozen {
                return Err("iterator returns different object graphs".into());
            }
            let mut arena = plan.expressions.borrow_mut();
            for (id, object) in other.heap.iter().filter(|(id, _)| **id >= first) {
                let current = state.heap.get_mut(id).ok_or("iterator allocation differs")?;
                if current == object { continue; }
                let left = Rc::make_mut(current);
                if left.kind != object.kind || left.class != object.class || left.site != object.site
                    || left.pairs != object.pairs || left.default != object.default
                    || left.data.len() != object.data.len() || !left.ivars.keys().eq(object.ivars.keys())
                { return Err("iterator returns different object shapes".into()); }
                for (a, b) in left.ivars.values_mut().zip(object.ivars.values())
                    .chain(left.data.iter_mut().zip(&object.data))
                {
                    if a != b {
                        *a = arena.select(test.clone(), a.clone(), b.clone())?;
                    }
                }
            }
            Ok(())
        }
        _ => Err("iterator requires a normal return".into()),
    }
}
