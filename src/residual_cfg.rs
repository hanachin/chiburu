//! Typed control edges after analysis. A region entry is a call, while its
//! outcomes are continuations of the caller. Collection loops own their body.
use crate::{plan::{Node, Plan}, ids::NodeId};
use std::collections::BTreeMap;

pub(crate) struct Edges {
    pub(crate) call: Option<usize>,
    pub(crate) next: Vec<usize>,
    pub(crate) resume: Option<usize>,
}

impl Edges {
    pub(crate) fn ordered(&self) -> impl Iterator<Item = usize> + '_ {
        self.call.into_iter().chain(self.next.iter().copied()).chain(self.resume)
    }
}

pub(crate) struct Graph {
    pub(crate) root: usize,
    pub(crate) edges: Vec<Edges>,
}

impl Graph {
    pub(crate) fn application(plan: &Plan) -> Result<Self, String> {
        if plan.nodes.iter().any(|node| matches!(node, Node::Loop { .. } | Node::LoopNext { .. } | Node::Exit(_))) {
            return Err("residual loop not lowered to Wasm".into());
        }
        let graph = Self::new(plan)?;
        for (id, edges) in graph.edges.iter().enumerate() {
            if edges.ordered().any(|target| target <= id) {
                return Err("cyclic application control graph".into());
            }
        }
        Ok(graph)
    }

    pub(crate) fn new(plan: &Plan) -> Result<Self, String> {
        let root = plan.root.ok_or("plan root missing")?.0 as usize;
        if root >= plan.nodes.len() {
            return Err("invalid plan root".into());
        }
        let mut loops = BTreeMap::new();
        for (index, node) in plan.nodes.iter().enumerate() {
            if let Node::Loop { id, .. } = node {
                if loops.insert(*id, index).is_some() {
                    return Err("duplicate residual loop identity".into());
                }
            }
        }
        let edges = plan.nodes.iter().map(|node| {
            let (call, next): (Option<NodeId>, Vec<NodeId>) = match node {
                Node::TextResult(_) | Node::Response | Node::Exit(_) | Node::RackResult(_) | Node::RegionReturn(_)
                | Node::RegionExit(_) | Node::LoopNext { .. } => {
                    (None, Vec::new())
                }
                Node::Jump(next) => (None, vec![*next]),
                Node::Branch { yes, no, .. } => (None, vec![*yes, *no]),
                Node::Host { success, error, range, .. } => (None, vec![*success, *error, *range]),
                Node::RackHeaders { success, failure, .. } => (None, vec![*success, *failure]),
                Node::RackEncode { success, failure, invalid_name } => {
                    (None, vec![*success, *failure, *invalid_name])
                }
                Node::IteratorHash { next, .. } => (None, vec![*next]),
                Node::ArrayEach { next, failures, .. } => {
                    (None, std::iter::once(*next).chain(failures.iter().copied()).collect())
                }
                Node::Region { entry, next, failures } => {
                    (Some(*entry), next.iter().chain(failures).copied().collect())
                }
                Node::Loop { body, next, .. } => (None, vec![*body, *next]),
            };
            let edges = Edges {
                call: call.map(|target| target.0 as usize),
                next: next.into_iter().map(|target| target.0 as usize).collect(),
                resume: match node {
                    Node::LoopNext { id, .. } => Some(*loops.get(id)
                        .ok_or("residual loop continuation outside activation")?),
                    _ => None,
                },
            };
            for target in edges.ordered() {
                if target >= plan.nodes.len() {
                    return Err("invalid control target".into());
                }
            }
            Ok(edges)
        }).collect::<Result<_, String>>()?;
        Ok(Self { root, edges })
    }
}

/// Propagate definite facts along every reachable edge and intersect the normal exits.
pub(crate) fn normal_returns<T: Default + Clone + Eq>(
    plan: &Plan, transfer: impl Fn(&mut T, &Node), intersect: impl Fn(&mut T, &T),
) -> T {
    let Ok(graph) = Graph::new(plan) else { return T::default() };
    let mut incoming = vec![None; plan.nodes.len()];
    let mut pending = std::collections::VecDeque::from([graph.root]);
    let mut queued = vec![false; plan.nodes.len()];
    incoming[graph.root] = Some(T::default());
    queued[graph.root] = true;
    while let Some(id) = pending.pop_front() {
        queued[id] = false;
        let mut facts = incoming[id].as_ref().unwrap().clone();
        transfer(&mut facts, &plan.nodes[id]);
        let edges = &graph.edges[id];
        for next in edges.next.iter().copied().chain(edges.resume) {
            let changed = if let Some(existing) = &mut incoming[next] {
                let before = existing.clone();
                intersect(existing, &facts);
                before != *existing
            } else {
                incoming[next] = Some(facts.clone());
                true
            };
            if changed && !queued[next] {
                pending.push_back(next);
                queued[next] = true;
            }
        }
    }
    let mut normals = plan.nodes.iter().zip(incoming).filter_map(|(node, facts)| {
        if matches!(node, Node::Exit(exit) if matches!(exit.completion, crate::machine::Completion::Return(_))) {
            facts
        } else {
            None
        }
    });
    let mut facts = normals.next().unwrap_or_default();
    for normal in normals {
        intersect(&mut facts, &normal);
    }
    facts
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ids::LoopId, state::State, value::Value};

    #[test]
    fn loop_resumes_at_its_own_head() {
        let mut plan = Plan::default();
        let id = LoopId(4);
        let body = plan.push(Node::LoopNext {
            id, state: std::rc::Rc::new(State::default()), effects: Vec::new(),
        });
        let next = plan.push(Node::Response);
        let head = plan.push(Node::Loop { id, array: Value::Nil, reverse: false, body, next });
        plan.root = Some(head);
        let graph = Graph::new(&plan).unwrap();
        assert_eq!(graph.edges[head.0 as usize].next, vec![0, 1]);
        assert_eq!(graph.edges[body.0 as usize].resume, Some(head.0 as usize));
        assert!(Graph::application(&plan).is_err());
        plan.nodes[head.0 as usize] = Node::Response;
        assert!(Graph::new(&plan).is_err());
    }
}
