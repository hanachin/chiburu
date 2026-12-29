//! Choose the results carried by each group of connected control continuations.
use crate::{cfg_sharing, plan::Node, residual_cfg::Graph};
use serde::Serialize;
use std::collections::HashSet;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Results {
    #[default]
    Status,
    Value,
    Entry,
}

#[chiburu_wasm_templates::lower]
impl Results {
    pub(crate) fn signature(self) -> crate::wasm_commands::Code {
        match self {
            Self::Status => "(result i32)",
            Self::Value => "(result i32 i32)",
            Self::Entry => "(result i32 i32 i32)",
        }
    }

    pub(crate) fn has_value(self) -> bool { self != Self::Status }

    pub(crate) fn padding(self) -> crate::wasm_commands::Code {
        match self {
            Self::Status => Default::default(),
            Self::Value => "(i32.const 0)",
            Self::Entry => "(i32.const 0)(i32.const 0)",
        }
    }
}

#[derive(Default, Serialize)]
pub(crate) struct Report {
    pub(crate) status_only_functions: usize,
    pub(crate) status_value_functions: usize,
    pub(crate) unobserved_region_values: usize,
}

fn representative(parents: &mut [usize], mut id: usize) -> usize {
    while id != parents[id] {
        parents[id] = parents[parents[id]];
        id = parents[id];
    }
    id
}

pub(crate) fn for_application(
    nodes: &[Node], graph: &Graph, control: &cfg_sharing::Layout, reads: Option<&HashSet<u32>>,
) -> Vec<Results> {
    solve(nodes, graph, control.root, control.live_nodes(), |id| control.canonical(id), reads)
}

fn solve(
    nodes: &[Node], graph: &Graph, root: usize, live: impl Iterator<Item = usize> + Clone,
    canonical: impl Fn(usize) -> usize, reads: Option<&HashSet<u32>>,
) -> Vec<Results> {
    // A tail edge forwards results unchanged, so both ends use the same
    // signature. A region call consumes results and can use a narrower one.
    let mut parents: Vec<_> = (0..nodes.len()).collect();
    for id in live.clone() {
        for &target in &graph.edges[id].next {
            let source = representative(&mut parents, id);
            let target = representative(&mut parents, canonical(target));
            parents[source] = target;
        }
    }
    let mut results = vec![Results::Status; nodes.len()];
    results[representative(&mut parents, root)] = Results::Entry;
    for id in live.clone() {
        match &nodes[id] {
            Node::TextResult(_) | Node::Response | Node::RackResult(_) => {
                results[representative(&mut parents, id)] = Results::Entry;
            }
            Node::Region { entry, next: Some(_), .. }
                if observes_value(reads, id as u32) =>
            {
                let group = representative(&mut parents, canonical(entry.0 as usize));
                results[group] = results[group].max(Results::Value);
            }
            _ => {}
        }
    }
    for id in live {
        results[id] = results[representative(&mut parents, id)];
    }
    results
}

pub(crate) fn observes_value(reads: Option<&HashSet<u32>>, event: u32) -> bool {
    reads.is_none_or(|reads| reads.contains(&event))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ids::NodeId, plan::Plan, value::Value};

    #[test]
    fn joins_share_the_widest_caller_result_and_rack_keeps_its_abi() {
        let mut plan = Plan::default();
        let region = |entry, next| Node::Region {
            entry: NodeId(entry), next: Some(NodeId(next)), failures: vec![],
        };
        plan.nodes = vec![
            region(3, 1), region(4, 2), region(5, 6),
            Node::Jump(NodeId(7)), Node::Jump(NodeId(7)),
            Node::RegionReturn(Value::Nil), Node::Response, Node::RegionReturn(Value::Nil),
        ];
        plan.root = Some(NodeId(0));
        let graph = Graph::application(&plan).unwrap();
        let results = solve(&plan.nodes, &graph, 0, 0..8, |id| id, Some(&HashSet::from([1])));
        assert_eq!(results, [
            Results::Entry, Results::Entry, Results::Entry, Results::Value,
            Results::Value, Results::Status, Results::Entry, Results::Value,
        ]);
    }

    #[test]
    fn emits_a_status_only_region_and_keeps_an_observed_payload() {
        use crate::{application::{Application, Response, ResponseBody, ResponseHeaders},
            expr::{Expr, Types}};

        let mut plan = Plan::default();
        let (ignored, returned, observed) = {
            let mut arena = plan.expressions.borrow_mut();
            let ignored = arena.intern(Expr::Field(b"QUERY_STRING".to_vec()), Types::BYTES);
            let returned = arena.intern(Expr::Field(b"PATH_INFO".to_vec()), Types::BYTES);
            let observed = arena.fresh(Expr::RegionValue {
                event: 1, field: None, modes: Default::default(), alphabet: None, integer_bounds: None,
            }, Types::BYTES);
            (ignored, returned, observed)
        };
        plan.nodes = vec![
            Node::Region { entry: NodeId(3), next: Some(NodeId(1)), failures: vec![NodeId(4)] },
            Node::Region { entry: NodeId(5), next: Some(NodeId(2)), failures: vec![NodeId(4)] },
            Node::Response, Node::RegionReturn(ignored),
            Node::Response, Node::RegionReturn(returned),
        ];
        plan.root = Some(NodeId(0));
        let app = Application {
            source_records: 0, nested_shared_arrays: false, plan, regexp_definitions: None,
            responses: [(2, Some(Response {
                status: Value::int(200),
                headers: ResponseHeaders::Fields(vec![]),
                body: ResponseBody::Chunks(vec![observed]),
            })), (4, None)].into_iter().collect(),
        };
        let symbols = crate::wasm::Symbols::default();
        let module = crate::wasm::lower(&app, None, &symbols).unwrap();
        let global = |name: &str| module.fields().iter().any(|field|
            matches!(field, wast::core::ModuleField::Global(g) if g.id.is_some_and(|id| id.name() == name)));
        assert!(!global("region0"));
        assert!(global("region1"));
        let output = module.assemble(None).unwrap();
        wasmparser::Validator::new().validate_all(&output.wasm).unwrap();
        assert_eq!(output.emission_optimization["control_results"]["status_only_functions"], 1);
        assert_eq!(output.emission_optimization["control_results"]["status_value_functions"], 1);
        assert_eq!(output.emission_optimization["control_results"]["unobserved_region_values"], 1);
    }
}
