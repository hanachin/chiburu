use crate::{
    machine::Completion,
    plan::{EachNode, Node, Plan},
    runtime_hashes::Action,
};
use std::collections::{BTreeMap, BTreeSet};

pub(crate) struct NativeReturnAbi {
    pub(crate) value_only_functions: BTreeSet<usize>,
    fixed_zero_events: BTreeSet<u32>,
}

impl NativeReturnAbi {
    pub(crate) fn new(plan: &Plan) -> Self {
        let candidates = plan.native_functions.iter().filter(|function| {
            // The environment path returns directly. Other paths restore the
            // caller's event slots at a shared epilogue.
            function.environment
                && function.summary.returns_only_status_zero()
                && function.body.as_ref().is_some_and(|body| {
                    body.nodes.iter().all(|node| match node {
                        Node::Exit(exit) => matches!(&exit.completion, Completion::Return(_)),
                        _ => true,
                    })
                })
        }).map(|function| function.id).collect();
        let nodes = plan.nodes.iter().chain(
            plan.native_functions.iter().filter_map(|function| function.body.as_ref())
                .flat_map(|body| &body.nodes),
        );
        Self::for_calls(candidates, nodes)
    }

    fn for_calls<'a>(
        mut candidates: BTreeSet<usize>,
        nodes: impl Iterator<Item = &'a Node>,
    ) -> Self {
        let mut calls = BTreeMap::new();
        let mut visit = |action: &Action| {
            if let Action::NativeCall { event, function, .. } = action {
                let first = *calls.entry(*event).or_insert(*function);
                // Status expressions identify the call by event alone. An
                // ambiguous event cannot change the ABI of either callee.
                if first != *function {
                    candidates.remove(&first);
                    candidates.remove(function);
                }
            }
        };
        for node in nodes {
            match node {
                Node::IteratorHash { action, .. } => visit(action),
                Node::ArrayEach { iteration, .. } => iteration.walk_nodes(&mut |node| {
                    if let EachNode::Hash { action, .. } = node {
                        visit(action);
                    }
                }),
                _ => {}
            }
        }
        let fixed_zero_events = calls.into_iter()
            .filter_map(|(event, function)| candidates.contains(&function).then_some(event))
            .collect();
        Self { value_only_functions: candidates, fixed_zero_events }
    }

    pub(crate) fn has_fixed_zero_status(&self, event: u32) -> bool {
        self.fixed_zero_events.contains(&event)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ids::NodeId, value::Value};

    fn call(function: usize, event: u32) -> Node {
        Node::IteratorHash {
            action: (Action::NativeCall {
                function,
                event,
                receiver: None,
                writes_receiver: false,
                args: Vec::new(),
                trace: Value::Nil,
                allocations: Vec::new(),
            }).into(),
            next: NodeId(0),
        }
    }

    #[test]
    fn ambiguous_events_keep_both_callees_on_the_original_abi() {
        let nodes = [call(1, 10), call(2, 10), call(1, 11), call(2, 12), call(3, 13), call(3, 13)];
        let abi = NativeReturnAbi::for_calls(BTreeSet::from([1, 2, 3]), nodes.iter());
        assert_eq!(abi.value_only_functions, BTreeSet::from([3]));
        assert!((10..=12).all(|event| !abi.has_fixed_zero_status(event)));
        assert!(abi.has_fixed_zero_status(13));
        assert!(!abi.has_fixed_zero_status(14));
    }
}
