//! Exact, typed keys for control partitioning. Event-bearing instructions
//! retain their identity even when their continuations coincide.
use crate::{application::Application, ids::NodeId, plan::Node, structural_keys::{Builder, Id, ResponseKey}};

#[derive(PartialEq, Eq, Hash)]
pub(crate) enum Header<'a> {
    Exit(Option<ResponseKey>),
    TextResult(Option<Id>),
    RegionReturn(Id),
    RackResult(NodeId),
    RegionExit(usize),
    Branch(Id),
    Collection(&'a crate::runtime_hashes::Action),
    Jump,
    Effect(usize),
}

impl<'a> Header<'a> {
    pub(crate) fn for_node(app: &'a Application, id: usize, keys: &mut Builder<'a>) -> Result<Self, String> {
        Ok(match &app.plan.nodes[id] {
            Node::Response => Self::Exit(app.responses.get(&id).ok_or("response missing")?
                .as_ref().map(|response| keys.response(response))),
            Node::TextResult(value) => Self::TextResult(value.as_ref().map(|v| keys.value(v))),
            Node::RegionReturn(value) => Self::RegionReturn(keys.value(value)),
            Node::RackResult(event) => Self::RackResult(*event),
            Node::RegionExit(index) => Self::RegionExit(*index),
            Node::IteratorHash { action, .. } => Self::Collection(action),
            _ => Self::Effect(id),
        })
    }
}
