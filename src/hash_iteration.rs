//! Discover ordered Hash loops in the entry and every stable native body.
use crate::{
    builtins::Failure,
    hash_iteration_effects::{self, Proof, Provenance},
    plan::{EachNode, Node, Plan},
};

pub(crate) fn validate(plan: &Plan) -> Result<Vec<Proof>, Failure> {
    let arena = plan.expressions.borrow();
    let functions = &plan.native_functions;
    let mut proofs = Vec::new();
    let native = functions.iter().filter_map(|f| Some((f.body.as_deref()?, &f.parameters[..])));
    for (body, parameters) in std::iter::once((plan, &[][..])).chain(native) {
        let mut provenance = Provenance::collect(&body.nodes);
        provenance.parameters.extend(parameters);
        let mut visit = |iteration: &crate::plan::ArrayEach| -> Result<(), Failure> {
            if iteration.hash_input {
                proofs.push(hash_iteration_effects::prove(iteration, &arena, functions, &provenance)?);
            }
            Ok(())
        };
        for node in &body.nodes {
            if let Node::ArrayEach { iteration, .. } = node {
                visit(iteration)?;
                let mut result = Ok(());
                iteration.walk_nodes(&mut |node| {
                    if result.is_ok() {
                        if let EachNode::Loop { iteration, .. } = node {
                            result = visit(iteration);
                        }
                    }
                });
                result?;
            }
        }
    }
    Ok(proofs)
}
