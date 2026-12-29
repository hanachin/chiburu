//! Splice a freshly analyzed prefix into the entry graph. Node IDs are
//! topological positions. Only the entry graph moves, never native bodies
//! or the independently numbered code of collection callbacks.
use crate::{
    ids::NodeId,
    plan::{Node, Plan},
    residual_cfg::Graph,
};
use std::{collections::BTreeMap, mem};

fn edges(node: &mut Node, mut visit: impl FnMut(&mut NodeId)) {
    use Node::*;
    match node {
        Jump(to) | IteratorHash { next: to, .. } => visit(to),
        Branch { yes, no, .. }
        | RackHeaders {
            success: yes,
            failure: no,
            ..
        } => {
            visit(yes);
            visit(no);
        }
        Host {
            success, error, range, ..
        }
        | RackEncode {
            success,
            failure: error,
            invalid_name: range,
        } => {
            visit(success);
            visit(error);
            visit(range);
        }
        ArrayEach { next, failures, .. } => {
            visit(next);
            failures.iter_mut().for_each(visit);
        }
        Region { entry, next, failures } => {
            visit(entry);
            next.iter_mut().chain(failures).for_each(visit);
        }
        TextResult(_) | Response | RackResult(_) | RegionExit(_) | RegionReturn(_) => {}
        Loop { .. } | LoopNext { .. } | Exit(_) => unreachable!("validated entry graph"),
    }
}

// A Ruby read can produce an ordered snapshot even when the register
// holding its result is dead. Only discard total scalar reads of existing
// inputs. A new snapshot cannot be referenced by the old continuation.
// The rejoin proof already checked all live values and the projected heap.
pub(super) fn identity(plan: &Plan, old: usize, redirects: &BTreeMap<u32, NodeId>, first_new_expr: usize) -> bool {
    use crate::{
        expr::{Expr, PureOp},
        runtime_hashes::Action,
        value::Value,
    };
    let arena = plan.expressions.borrow();
    let mut at = old;
    for (&slot, &root) in redirects {
        if root.0 as usize != at {
            return false;
        }
        loop {
            let Some(node) = plan.nodes.get(at) else { return false };
            at += 1;
            match node {
                Node::Jump(to) if to.0 == slot => break,
                Node::IteratorHash { action, next } if next.0 as usize == at => {
                    let Action::Snapshot {
                        event,
                        value: Value::Dynamic { id, .. },
                    } = action.as_ref()
                    else {
                        return false;
                    };
                    if (*event as usize) < first_new_expr {
                        return false;
                    }
                    let Some(Expr::Apply {
                        op:
                            PureOp::ByteSize
                            | PureOp::CharacterLength
                            | PureOp::Empty
                            | PureOp::AsciiOnly
                            | PureOp::ValidEncoding
                            | PureOp::ArrayLength
                            | PureOp::Truth
                            | PureOp::Not
                            | PureOp::IsNil,
                        args,
                    }) = arena.nodes.get(id.0 as usize)
                    else {
                        return false;
                    };
                    if !matches!(&args[..], [Value::Dynamic { id, .. }] if (id.0 as usize) < first_new_expr) {
                        return false;
                    }
                }
                _ => return false,
            }
        }
    }
    at == plan.nodes.len()
}

pub(super) fn connect(plan: &mut Plan, old: usize, redirects: &BTreeMap<u32, NodeId>) -> Result<(), String> {
    // Only redirect edges coming from the old graph. A new jump can
    // explicitly target the original body of a redirected slot.
    let redirect = |to: &mut NodeId| {
        if let Some(next) = redirects.get(&to.0) {
            *to = *next
        }
    };
    redirect(plan.root.as_mut().ok_or("no application root")?);
    for node in &mut plan.nodes[..old] {
        edges(node, redirect);
    }
    let graph = Graph::new(plan)?;
    // Place only nodes reachable from the reused suffix after the new
    // nodes. All three runs individually retain their original order.
    let mut late = vec![false; old];
    for edge in &graph.edges[old..] {
        for target in edge.ordered().filter(|&v| v < old) {
            late[target] = true;
        }
    }
    for id in 0..old {
        if late[id] {
            for next in graph.edges[id].ordered() {
                if next >= old || next <= id {
                    return Err("continuation reaches another edit".into());
                }
                late[next] = true;
            }
        }
    }
    let n = plan.nodes.len();
    let order = (0..old)
        .filter(|&i| !late[i])
        .chain(old..n)
        .chain((0..old).filter(|&i| late[i]));
    let mut ids = vec![NodeId(0); n];
    for (id, prior) in order.enumerate() {
        ids[prior] = NodeId(id as u32);
    }
    let map = |v: &mut NodeId| *v = ids[v.0 as usize];
    let index = |i: usize| ids[i].0 as usize;
    map(plan.root.as_mut().unwrap());
    let mut nodes = vec![Node::Response; n];
    for (i, mut node) in plan.nodes.drain(..).enumerate() {
        edges(&mut node, map);
        if let Node::RackResult(event) = &mut node {
            map(event);
        }
        nodes[index(i)] = node;
    }
    plan.nodes = nodes;
    plan.rack_responses = mem::take(&mut plan.rack_responses)
        .into_iter()
        .map(|(id, mut value)| {
            if let Some(r) = &mut value {
                if let crate::application::ResponseHeaders::Snapshot(event) = &mut r.headers {
                    map(event);
                }
            }
            (index(id), value)
        })
        .collect();
    plan.iterator_materializations = mem::take(&mut plan.iterator_materializations)
        .into_iter()
        .map(|(i, v)| (index(i), v))
        .collect();
    plan.native_exit_hash_keys = mem::take(&mut plan.native_exit_hash_keys)
        .into_iter()
        .map(|(i, v)| (ids[i.0 as usize], v))
        .collect();
    plan.native_exit_array_shapes = mem::take(&mut plan.native_exit_array_shapes)
        .into_iter()
        .map(|(i, v)| (ids[i.0 as usize], v))
        .collect();
    // Region values are fresh (never interned), with an event local to
    // their function. Host and iterator events use separate namespaces.
    for expr in &mut plan.expressions.borrow_mut().nodes {
        if let crate::expr::Expr::RegionValue { event, .. } = expr {
            if crate::return_region::native_event_parts(*event).is_none() {
                *event = ids.get(*event as usize).ok_or("missing region event")?.0;
            }
        }
    }
    Graph::application(plan)?;
    Ok(())
}
