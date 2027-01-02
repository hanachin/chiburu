//! Ordered effects and the collection read facts they invalidate.
use crate::{plan::{EachNode, Node}, runtime_hashes::Action, value::Value};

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
        Action::StoreField { row: array, .. } | Action::PushArray { array, .. } | Action::ConcatArray { array, .. } | Action::ClearArray { array } | Action::PopArray { array, .. }
        | Action::ShiftArray { array, .. } | Action::EditArray { array, .. } => Some(Writes::Array(array)),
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
        let mut writes = iteration.in_place.is_some();
        iteration.walk_nodes(&mut |node| {
            if let EachNode::Loop { iteration, .. } = node {
                writes |= iteration.in_place.is_some();
            }
        });
        writes
    };
    (hash, array || nodes.iter().any(|node| matches!(node,
        Node::ArrayEach { iteration, .. } if maps(iteration))))
}

fn separate_header(
    arena: &crate::expr::Expressions, array: &Value, first: usize, target: &Value, operation: &str,
) -> Result<(), String> {
    use crate::{array_facts, expr::{self, Types}};
    if expr::types(target).is_some_and(|ty| !ty.contains(Types::ARRAY))
        || array_facts::allocation(arena, target).is_some_and(|site| site as usize >= first)
        || array_facts::disjoint(arena, array, target)
    {
        return Ok(());
    }
    Err(format!("{operation} on {} header", if array == target { "the same" } else { "a possibly aliased" }))
}

/// A candidate body may call itself or a sibling that has no plan yet.
/// Revisit those edges together, before publishing any body in the group.
/// A call inside nested walks must satisfy every enclosing cursor.
pub(crate) fn check_recursive_walks(
    plan: &crate::plan::Plan, functions: &[crate::recursive_methods::Function],
    group: &std::collections::BTreeMap<usize, Option<crate::argument_writes::Writes>>,
) -> Result<(), String> {
    use crate::{argument_writes::Writes as Arguments, plan::ArrayEach};
    let arena = plan.expressions.borrow();
    let check = |iteration: &ArrayEach| {
        if iteration.in_place.is_none() && !iteration.reverse { return Ok(()); }
        let mut result = Ok(());
        iteration.walk_nodes(&mut |node| {
            if result.is_err() { return; }
            let EachNode::Hash { action, .. } = node else { return };
            let Action::NativeCall { function, args, .. } = action.as_ref() else { return };
            let Some(callee) = functions.get(*function) else {
                result = Err(format!("unknown callee {function}"));
                return;
            };
            let writes = Arguments::collect_with(*function, args.len(), |id| {
                if let Some(summary) = group.get(&id) { return summary.as_ref(); }
                let f = functions.get(id)?;
                f.body.as_ref()?;
                f.array_writes.as_ref()
            });
            let Some(slots) = writes else {
                result = Err(format!("unresolved recursive writes in {}, irep {}",
                    callee.entry.as_deref().unwrap_or("native method"), callee.rid));
                return;
            };
            for slot in slots {
                result = separate_header(&arena, &iteration.array, iteration.parameter.0 as usize,
                    &args[slot], "recursive write");
                if result.is_err() { break; }
            }
        });
        result
    };
    for node in &plan.nodes {
        if let Node::ArrayEach { iteration, .. } = node {
            check(iteration)?;
            let mut result = Ok(());
            iteration.walk_nodes(&mut |node| {
                if let EachNode::Loop { iteration, .. } = node {
                    if result.is_ok() { result = check(iteration); }
                }
            });
            result?;
        }
    }
    Ok(())
}

/// A callback can build another collection or edit a field of an element
/// without moving the cursor's source. Only disjoint *headers* suffice here:
/// a shallow copy still shares the elements it contains.
pub(crate) fn check_array_writes(
    arena: &crate::expr::Expressions, array: &Value, first: usize,
    nodes: &[Node], functions: &[crate::recursive_methods::Function], in_candidate: bool,
) -> Result<(), String> {
    use crate::argument_writes::{Family, Writes as Arguments};
    let separate = |target: &Value, operation: &str| separate_header(arena, array, first, target, operation);
    let check = |action: &Action| match action {
        Action::NativeCall { function, args, .. } => {
            if in_candidate && functions.get(*function).is_some_and(|f| f.body.is_none()) {
                return Ok(());
            }
            let slots = Arguments::collect(functions, *function, args.len(), Family::Array)
                .ok_or_else(|| {
                    let Some(callee) = functions.get(*function) else {
                        return format!("unknown callee {function}");
                    };
                    let reason = if callee.body.is_none() {
                        "body still being analyzed"
                    } else if callee.array_writes.is_none() {
                        "unknown destination"
                    } else {
                        "unresolved transitive write"
                    };
                    let entry = callee.entry.as_deref().unwrap_or("native method");
                    format!("{reason} in {entry}, irep {}", callee.rid)
                })?;
            for i in slots { separate(&args[i], "callee write")?; }
            Ok(())
        }
        Action::StoreField { .. } => Ok(()),
        Action::FreezeCollection { value } => separate(value, "freeze"),
        _ => match writes(action) {
            Some(Writes::Array(target)) => separate(target, match action {
                Action::PushArray { .. } => "append",
                Action::ConcatArray { .. } => "concat",
                Action::ClearArray { .. } => "clear",
                Action::PopArray { .. } => "pop",
                Action::ShiftArray { .. } => "shift",
                _ => "Array edit",
            }),
            _ => Ok(()),
        },
    };
    for node in nodes {
        match node {
            Node::IteratorHash { action, .. } => check(action)?,
            Node::ArrayEach { iteration, .. } => {
                if iteration.in_place.is_some() { separate(&iteration.array, "nested Array edit")?; }
                let mut result = Ok(());
                iteration.walk_nodes(&mut |node| {
                    if result.is_err() { return; }
                    result = match node {
                        EachNode::Hash { action, .. } => check(action),
                        EachNode::Loop { iteration, .. } if iteration.in_place.is_some() => separate(&iteration.array, "nested Array edit"),
                        _ => Ok(()),
                    };
                });
                result?;
            }
            Node::Exit(exit) if !exit.effects.is_empty() => return Err("unresolved block exit effects".into()),
            Node::LoopNext { effects, .. } if !effects.is_empty() => return Err("unresolved loop exit effects".into()),
            _ => {}
        }
    }
    Ok(())
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct HeapWrites {
    pub(crate) hashes: bool,
    pub(crate) arrays: bool,
    pub(crate) fields: bool,
    pub(crate) strings: bool,
    pub(crate) string_tags: bool,
    freezes_strings: bool,
}

impl HeapWrites {
    const UNKNOWN: Self = Self { hashes: true, arrays: true, fields: true, strings: true, string_tags: true, freezes_strings: true };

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
                    self.arrays |= iteration.in_place.is_some();
                    iteration.walk_nodes(&mut |node| match node {
                        EachNode::Hash { action, .. } => self.action(action, calls),
                        EachNode::Loop { iteration, .. } => self.arrays |= iteration.in_place.is_some(),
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
            Action::ReplaceString { copy_encoding, .. } => {
                self.strings = true;
                self.string_tags |= *copy_encoding;
            }
            Action::RetagString { .. } => {
                self.strings = true;
                self.string_tags = true;
            }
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
                | Action::PushArray { .. } | Action::ClearArray { .. } | Action::ConcatArray { .. } | Action::NativeCall { .. }
                | Action::Materialize { .. } | Action::FreshCollection { .. }
                | Action::Delete { .. } | Action::ShiftHash { .. } | Action::DeleteBinding { .. } | Action::Clear { .. } | Action::PopArray { .. }
                | Action::EditArray { .. } | Action::ShiftArray { .. } | Action::ReplaceString { .. } | Action::RetagString { .. }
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
