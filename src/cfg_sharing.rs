//! Share exact continuations of the typed Rack control graph.
use crate::{application::Application, ids::NodeId, ir_headers::Header, plan::Node, residual_cfg::Graph, value::Value};
use serde::Serialize;

#[derive(Serialize)]
pub struct Report {
    pub before: usize,
    pub after: usize,
    pub literal_jumps: usize,
    pub redundant_conditions: usize,
    pub shared_reversed_branches: usize,
    pub concatenated_blocks: usize,
    pub key_value_visits: usize,
    pub key_shared_container_hits: usize,
    pub refinement: crate::cfg_partition::Stats,
}

pub(crate) struct Layout {
    pub(crate) root: usize,
    pub(crate) emitted: Vec<usize>,
    pub(crate) report: Report,
    representative: Vec<usize>,
    inline_successor: Vec<Option<usize>>,
}

impl Layout {
    pub(crate) fn target(&self, target: NodeId) -> usize {
        self.canonical(target.0 as usize)
    }

    pub(crate) fn canonical(&self, target: usize) -> usize {
        self.representative[target]
    }

    #[cfg(test)]
    pub(crate) fn inline_successor(&self, node: usize) -> Option<usize> {
        self.inline_successor[node]
    }

    pub(crate) fn live_nodes(&self) -> impl Iterator<Item = usize> + Clone + '_ {
        self.emitted.iter().copied().chain(self.inline_successor.iter().flatten().copied())
    }
}

pub(crate) fn share(app: &Application, graph: &Graph) -> Result<Layout, String> {
    let nodes = &app.plan.nodes;
    let mut headers = Vec::with_capacity(nodes.len());
    let mut successors = Vec::with_capacity(nodes.len());
    let mut jumps = Vec::with_capacity(nodes.len());
    let mut reversed = vec![false; nodes.len()];
    let arena = app.plan.expressions.borrow();
    let mut keys = crate::structural_keys::Builder::default();
    for (id, edges) in graph.edges.iter().enumerate() {
        let jump = match &nodes[id] {
            Node::Jump(_) => Some(edges.next[0]),
            Node::Branch { test: test @ (Value::Bool(_) | Value::Nil), .. } => {
                Some(edges.next[usize::from(test.truth_known() == Some(false))])
            }
            _ => None,
        };
        if let Some(chosen) = jump {
            jumps.push(Some(chosen));
            headers.push(Header::Jump);
            successors.push(vec![chosen]);
        } else {
            jumps.push(None);
            let mut targets: Vec<_> = edges.ordered().collect();
            let header = if let Node::Branch { test, .. } = &nodes[id] {
                let (key, swap) = keys.branch(&arena, test);
                reversed[id] = swap;
                if swap {
                    targets.swap(0, 1);
                }
                Header::Branch(key)
            } else {
                Header::for_node(app, id, &mut keys)?
            };
            headers.push(header);
            successors.push(targets);
        }
    }
    let (key_value_visits, key_shared_container_hits) = (keys.visits, keys.hits);
    drop(keys);
    let root = graph.root;
    let destinations = crate::cfg_cleanup::destinations(&jumps);
    for target in successors.iter_mut().flatten() {
        *target = destinations[*target];
    }
    let partition = crate::cfg_partition::refine(&headers, &successors)?;
    let representative: Vec<_> = destinations.iter()
        .map(|&destination| partition.representatives[partition.colors[destination]])
        .collect();
    let shared_reversed_branches = reversed.iter().enumerate().filter(|&(id, &swap)| {
        let peer = representative[id];
        matches!(headers[id], Header::Branch(_)) && swap != reversed[peer]
    }).count();
    for (targets, swap) in successors.iter_mut().zip(reversed) {
        if swap {
            targets.swap(0, 1);
        }
    }
    let root = representative[root];
    let mut reachable = vec![false; nodes.len()];
    let mut pending = vec![root];
    let mut incoming = vec![0; nodes.len()];
    let mut forwarding = vec![None; nodes.len()];
    let mut redundant_conditions = 0;
    while let Some(id) = pending.pop() {
        if std::mem::replace(&mut reachable[id], true) {
            continue;
        }
        let edges = &successors[id];
        if matches!(headers[id], Header::Branch(_))
            && representative[edges[0]] == representative[edges[1]]
        {
            let target = representative[edges[0]];
            redundant_conditions += 1;
            forwarding[id] = Some(target);
            incoming[target] += 1;
            pending.push(target);
        } else {
            for &edge in edges {
                let target = representative[edge];
                incoming[target] += 1;
                pending.push(target);
            }
        }
    }
    let inline_successor = forwarding.into_iter().map(|target| {
        target.filter(|&target| target != root && incoming[target] == 1)
    }).collect::<Vec<_>>();
    let mut concatenated_blocks = 0;
    for &target in inline_successor.iter().flatten() {
        reachable[target] = false;
        concatenated_blocks += 1;
    }
    let emitted: Vec<_> = reachable.into_iter().enumerate()
        .filter_map(|(id, live)| live.then_some(id))
        .collect();
    let report = Report {
        before: nodes.len(),
        after: emitted.len(),
        literal_jumps: jumps.iter().flatten().count(),
        redundant_conditions,
        shared_reversed_branches,
        concatenated_blocks,
        key_value_visits,
        key_shared_container_hits,
        refinement: partition.stats,
    };
    Ok(Layout { root, emitted, report, representative, inline_successor })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{application::Response, expr::{Expr, PureOp, Types}, plan::{Node, Plan}};

    #[test]
    fn shares_identical_collection_actions_with_the_same_successor() {
        let mut plan = Plan::default();
        let test = plan.expressions.borrow_mut().intern(Expr::Field(b"x".to_vec()), Types::OPTIONAL_BYTES);
        plan.root = Some(plan.push(Node::Branch { test, yes: NodeId(1), no: NodeId(2) }));
        for _ in 0..2 {
            plan.push(Node::IteratorHash {
                action: (crate::runtime_hashes::Action::HandlerValues { event: 7, values: vec![Value::int(1)] }).into(),
                next: NodeId(3),
            });
        }
        plan.push(Node::Response);
        let mut app = Application {
            source_records: 0, nested_shared_arrays: false, plan,
            regexp_definitions: None,
            responses: [(3, None)].into_iter().collect(),
        };
        let graph = Graph::new(&app.plan).unwrap();
        let layout = share(&app, &graph).unwrap();
        assert_eq!(layout.canonical(1), layout.canonical(2));
        let Node::IteratorHash { action, .. } = &mut app.plan.nodes[2] else { unreachable!() };
        let crate::runtime_hashes::Action::HandlerValues { values, .. } = std::rc::Rc::make_mut(action)
            else { unreachable!() };
        values[0] = Value::int(2);
        let layout = share(&app, &graph).unwrap();
        assert_ne!(layout.canonical(1), layout.canonical(2));
    }

    #[test]
    fn shares_complementary_branches_only_with_swapped_successors() {
        let mut plan = Plan::default();
        let (field, test, inverse) = {
            let mut arena = plan.expressions.borrow_mut();
            let field = arena.intern(Expr::Field(b"x".to_vec()), Types::OPTIONAL_BYTES);
            let test = arena.apply(PureOp::IsNil, vec![field.clone()], Types::BOOL);
            let inverse = arena.apply(PureOp::Not, vec![test.clone()], Types::BOOL);
            (field, test, inverse)
        };
        plan.root = Some(plan.push(Node::Branch { test: field, yes: NodeId(1), no: NodeId(2) }));
        plan.push(Node::Branch { test, yes: NodeId(3), no: NodeId(4) });
        plan.push(Node::Branch { test: inverse, yes: NodeId(4), no: NodeId(3) });
        plan.push(Node::Response);
        plan.push(Node::Response);
        let mut app = Application {
            source_records: 0, nested_shared_arrays: false, plan, regexp_definitions: None,
            responses: [
                (3, Some(Response { status: Value::int(200), headers: crate::application::ResponseHeaders::Fields(vec![]), body: crate::application::ResponseBody::Chunks(vec![]) })),
                (4, None),
            ].into_iter().collect(),
        };
        let graph = Graph::new(&app.plan).unwrap();
        let layout = share(&app, &graph).unwrap();
        assert_eq!(layout.canonical(1), layout.canonical(2));
        assert_eq!(layout.report.shared_reversed_branches, 1);
        let Node::Branch { yes, no, .. } = &mut app.plan.nodes[2] else { unreachable!() };
        std::mem::swap(yes, no);
        let graph = Graph::new(&app.plan).unwrap();
        let layout = share(&app, &graph).unwrap();
        assert_ne!(layout.canonical(1), layout.canonical(2));
    }

    #[test]
    fn keeps_evaluation_when_concatenating_equal_successors() {
        let mut plan = Plan::default();
        let predicates = {
            let mut arena = plan.expressions.borrow_mut();
            [b"x".to_vec(), b"y".to_vec()].map(|name| {
                let field = arena.intern(Expr::Field(name), Types::OPTIONAL_BYTES);
                arena.apply(PureOp::IsNil, vec![field], Types::BOOL)
            })
        };
        plan.root = Some(plan.push(Node::Branch {
            test: predicates[0].clone(), yes: NodeId(1), no: NodeId(2),
        }));
        for _ in 0..2 {
            plan.push(Node::Branch {
                test: predicates[1].clone(), yes: NodeId(3), no: NodeId(4),
            });
        }
        plan.push(Node::Response);
        plan.push(Node::Response);
        let app = Application {
            source_records: 0,
            nested_shared_arrays: false,
            plan,
            regexp_definitions: None,
            responses: [
                (3, Some(Response { status: Value::int(200), headers: crate::application::ResponseHeaders::Fields(vec![]), body: crate::application::ResponseBody::Chunks(vec![]) })),
                (4, None),
            ].into_iter().collect(),
        };
        let graph = Graph::new(&app.plan).unwrap();
        let layout = share(&app, &graph).unwrap();
        assert_eq!(layout.emitted, [0, 3, 4]);
        assert_eq!(layout.inline_successor(0), Some(1));
        assert_eq!(layout.report.concatenated_blocks, 1);
        use wast::core::{ModuleField, FuncKind, Instruction as I};
        let symbols = crate::wasm::Symbols::default();
        let module = crate::wasm::lower(&app, None, &symbols).unwrap();
        let mut dropped = false;
        for field in module.fields() {
            let ModuleField::Func(f) = field else { continue };
            assert!(!f.id.is_some_and(|id| id.name() == "n1"));
            if let FuncKind::Inline { expression, .. } = &f.kind {
                dropped |= expression.instrs.windows(2).any(|pair| matches!(pair, [I::i32_eqz, I::drop]));
            }
        }
        assert!(dropped);
        assert_eq!(module.assemble(None).unwrap().emitted_control_nodes, 3);
    }
}
