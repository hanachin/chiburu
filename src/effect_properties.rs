//! Ordered effects and the collection read facts they invalidate.
use crate::{plan::{EachNode, Node}, runtime_hashes::Action};

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Writes<'a> {
    Hash,
    Array(&'a crate::value::Value),
}

pub(crate) fn writes(action: &Action) -> Option<Writes<'_>> {
    match action {
        Action::Scanner { .. } => None, // the opaque cursor cannot alias a Ruby collection
        Action::NativeCall { .. } => Some(Writes::Hash),
        Action::Materialize { .. } | Action::FreshCollection { .. } | Action::HandlerValues { .. } | Action::ExceptionCause { .. } | Action::FreezeString { .. } | Action::ReplaceString { .. } | Action::RetagString { .. } => None,
        Action::Write { .. } | Action::Delete { .. } | Action::ShiftHash { .. } | Action::Clear { .. } | Action::FreezeCollection { .. }
        | Action::Merge { .. } | Action::WriteBinding { .. } | Action::DeleteBinding { .. } => Some(Writes::Hash),
        Action::StoreField { row: array, .. } | Action::PushArray { array, .. } | Action::ConcatArray { array, .. } | Action::PopArray { array, .. }
        | Action::ShiftArray { array, .. } | Action::CompactArray { array, .. } => Some(Writes::Array(array)),
        Action::Snapshot { .. } | Action::Count { .. } | Action::Read { .. }
        | Action::Copy { .. } | Action::LastArray { .. } | Action::ArrayAt { .. }
        | Action::InspectCollection { .. } | Action::JoinArray { .. }
        | Action::ReadBinding { .. } | Action::ReadExceptionBinding { .. } => None,
    }
}

pub(crate) fn callback_writes(nodes: &[Node]) -> (bool, bool) {
    let mut hash = false;
    let mut array = false;
    let mut record = |action: &Action| {
        if matches!(action, Action::NativeCall { .. } | Action::FreezeCollection { .. }) { array = true; }
        match writes(action) {
            Some(Writes::Hash) => hash = true,
            Some(Writes::Array(_)) => array = true,
            None => {}
        }
    };
    for node in nodes {
        match node {
            Node::IteratorHash { action, .. } => record(action),
            Node::ArrayEach { iteration, .. } => iteration.walk_nodes(&mut |node| {
                if let EachNode::Hash { action, .. } = node {
                    record(action);
                }
            }),
            _ => {}
        }
    }
    let maps = |iteration: &crate::plan::ArrayEach| {
        let mut writes = iteration.map_in_place;
        iteration.walk_nodes(&mut |node| {
            if let EachNode::Loop { iteration, .. } = node {
                writes |= iteration.map_in_place;
            }
        });
        writes
    };
    (hash, array || nodes.iter().any(|node| matches!(node,
        Node::ArrayEach { iteration, .. } if maps(iteration))))
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct HeapWrites {
    pub(crate) hashes: bool,
    pub(crate) arrays: bool,
    pub(crate) fields: bool,
    pub(crate) strings: bool,
    freezes_strings: bool,
}

impl HeapWrites {
    const UNKNOWN: Self = Self { hashes: true, arrays: true, fields: true, strings: true, freezes_strings: true };

    pub(crate) fn native(functions: &[crate::recursive_methods::Function], root: usize) -> Self {
        Self::default().callees(functions, vec![root])
    }

    pub(crate) fn stores_fields(nodes: &[Node], functions: &[crate::recursive_methods::Function]) -> bool {
        let mut effects = Self::default();
        let mut calls = Vec::new();
        effects.record(nodes, &mut calls);
        effects.callees(functions, calls).fields
    }

    pub(crate) fn region_writes(nodes: &[Node], functions: &[crate::recursive_methods::Function]) -> bool {
        let mut effects = Self::default();
        let mut calls = Vec::new();
        effects.record(nodes, &mut calls);
        // The region builder independently checks the owners of local freezes.
        effects.freezes_strings = false;
        effects.callees(functions, calls) != Self::default()
    }

    fn callees(mut self, functions: &[crate::recursive_methods::Function], mut pending: Vec<usize>) -> Self {
        let mut seen = std::collections::BTreeSet::new();
        while let Some(id) = pending.pop() {
            if !seen.insert(id) { continue; }
            let Some(body) = functions.get(id).and_then(|function| function.body.as_ref()) else {
                return Self::UNKNOWN;
            };
            self.record(&body.nodes, &mut pending);
            if self == Self::UNKNOWN { break; }
        }
        self
    }

    fn record(&mut self, nodes: &[Node], calls: &mut Vec<usize>) {
        for node in nodes {
            match node {
                Node::IteratorHash { action, .. } => self.action(action, calls),
                Node::ArrayEach { iteration, .. } => {
                    self.arrays |= iteration.map_in_place;
                    iteration.walk_nodes(&mut |node| match node {
                        EachNode::Hash { action, .. } => self.action(action, calls),
                        EachNode::Loop { iteration, .. } => self.arrays |= iteration.map_in_place,
                        _ => {}
                    });
                }
                Node::Exit(exit) if !exit.effects.is_empty() => *self = Self::UNKNOWN,
                Node::LoopNext { effects, .. } if !effects.is_empty() => *self = Self::UNKNOWN,
                _ => {}
            }
        }
    }

    fn action(&mut self, action: &Action, calls: &mut Vec<usize>) {
        self.fields |= matches!(action, Action::StoreField { .. });
        match action {
            Action::NativeCall { function, .. } => calls.push(*function),
            Action::ReplaceString { .. } | Action::RetagString { .. } => self.strings = true,
            Action::FreezeString { .. } => self.freezes_strings = true,
            _ => match writes(action) {
                Some(Writes::Hash) => self.hashes = true,
                Some(Writes::Array(_)) => self.arrays = true,
                None => {}
            },
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum JoinEffects {
    Readonly,
    Writes,
}

pub(crate) fn join_effects(nodes: &[Node]) -> Option<JoinEffects> {
    let mut effects = JoinEffects::Readonly;
    for node in nodes {
        match node {
            // An imported call and its outputs remain on their own edge.
            // Recheck the resulting state before sharing Ruby instructions.
            Node::Host { .. } | Node::ArrayEach { .. } | Node::Region { .. } => {
                effects = JoinEffects::Writes;
            }
            Node::IteratorHash { action, .. } => match action.as_ref() {
                // Allocations stay on the incoming edge. The conservative
                // write case rechecks the projected store and surviving values.
                Action::Scanner { .. } | Action::Write { .. } | Action::Merge { .. } | Action::WriteBinding { .. }
                | Action::PushArray { .. } | Action::ConcatArray { .. } | Action::NativeCall { .. }
                | Action::Materialize { .. } | Action::FreshCollection { .. }
                | Action::Delete { .. } | Action::ShiftHash { .. } | Action::DeleteBinding { .. } | Action::Clear { .. } | Action::PopArray { .. }
                | Action::CompactArray { .. } | Action::ShiftArray { .. } | Action::ReplaceString { .. } | Action::RetagString { .. }
                | Action::FreezeString { .. } | Action::FreezeCollection { .. } => {
                    effects = JoinEffects::Writes;
                }
                Action::Snapshot { .. } | Action::Count { .. } | Action::Read { .. }
                | Action::LastArray { .. } | Action::ArrayAt { .. } | Action::HandlerValues { .. }
                | Action::InspectCollection { .. } | Action::JoinArray { .. }
                | Action::ReadBinding { .. } | Action::ReadExceptionBinding { .. } => {}
                _ => return None,
            },
            Node::Exit(exit) if !exit.effects.is_empty() => return None,
            Node::Exit(_) | Node::Branch { .. } | Node::Jump(_) | Node::TextResult(_) | Node::Response
            | Node::RegionExit(_) | Node::RegionReturn(_) => {}
            _ => return None,
        }
    }
    Some(effects)
}
