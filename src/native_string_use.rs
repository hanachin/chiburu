//! Prove that an argument's String header is neither changed nor retained.
use crate::{
    expr::{self, Expr, Expressions, PureOp, Types},
    ids::ExprId,
    machine::Completion,
    plan::{Node, Plan},
    recursive_methods::Function,
    runtime_hashes::{Action, Allocation, MergeInput},
    state::State,
    value::Value,
};
use std::collections::{BTreeSet, HashMap};

#[derive(Clone, Copy, Debug)]
pub(crate) enum Use {
    Mutation,
    Retention,
    Opaque,
}

pub(crate) fn private_parameters(
    plan: &Plan, parameters: impl Iterator<Item = (usize, ExprId)>, functions: &[Function],
) -> BTreeSet<usize> {
    let arena = plan.expressions.borrow();
    parameters.filter_map(|(slot, id)| {
        let Expr::Parameter { .. } = arena.nodes.get(id.0 as usize)? else { return None };
        let mut proof = Proof::new(&arena, id);
        plan.nodes.iter().all(|node| proof.node(node, functions, true).is_ok()).then_some(slot)
    }).collect()
}

pub(crate) struct Proof<'a> {
    arena: &'a Expressions,
    root: ExprId,
    memo: HashMap<(ExprId, Types), bool>,
}

impl<'a> Proof<'a> {
    pub(crate) fn new(arena: &'a Expressions, root: ExprId) -> Self {
        Self { arena, root, memo: HashMap::new() }
    }

    pub(crate) fn contains(&mut self, value: &Value) -> bool {
        self.contains_at(value, 0)
    }

    fn contains_at(&mut self, value: &Value, depth: usize) -> bool {
        if depth >= 128 {
            return true;
        }
        match value {
            Value::Dynamic { id, .. } if *id == self.root => true,
            Value::Dynamic { id, types } => {
                if id.0 < self.root.0 {
                    return false;
                }
                if let Some(found) = self.memo.get(&(*id, *types)) {
                    return *found;
                }
                // Scalar computations may use the bytes. They cannot carry
                // a String header. object_id keeps its operand in a Record.
                let found = if expr::types(value).is_some_and(|t| t != Types(0)
                    && t.subset(Types::NIL.union(Types::BOOL).union(Types::INT)))
                {
                    false
                } else {
                    let arena = self.arena;
                    match &arena.nodes[id.0 as usize] {
                        Expr::Copy { .. } | Expr::Apply { op: PureOp::Concat, .. } => false,
                        Expr::Snapshot { value, .. } => self.contains_at(value, depth + 1),
                        Expr::Select { yes, no, .. } =>
                            self.contains_at(yes, depth + 1) || self.contains_at(no, depth + 1),
                        node => {
                            let mut found = false;
                            node.visit_inputs(|value| found |= self.contains_at(value, depth + 1));
                            found
                        }
                    }
                };
                self.memo.insert((*id, *types), found);
                found
            }
            Value::Record(_, values) | Value::Sequence(values) =>
                values.iter().any(|value| self.contains_at(value, depth + 1)),
            Value::Pointer { id, .. } => self.contains_at(id, depth + 1),
            Value::Block { receiver, incoming, .. } =>
                [receiver, incoming].into_iter().any(|value| self.contains_at(value, depth + 1)),
            Value::Error { message, identity, backtrace, cause, .. } =>
                [message, identity, backtrace, cause].into_iter().any(|value| self.contains_at(value, depth + 1)),
            Value::Transfer { value, target, .. } =>
                [value, target].into_iter().any(|value| self.contains_at(value, depth + 1)),
            _ => false,
        }
    }

    fn allocations(&mut self, allocations: &[Allocation]) -> bool {
        allocations.iter().any(|allocation| {
            let values = match allocation {
                Allocation::Array { items, .. } | Allocation::Hash { pairs: items, .. } => items,
                Allocation::Binding { fields, .. } | Allocation::Exception { fields, .. } => fields.as_slice(),
                Allocation::SplitArray { source, .. } | Allocation::ArrayCopy { source, .. }
                | Allocation::HashCopy { source, .. } => std::slice::from_ref(source),
            };
            values.iter().any(|value| self.contains(value))
        })
    }

    pub(crate) fn node(&mut self, node: &Node, functions: &[Function], terminal: bool) -> Result<(), Use> {
        match node {
            Node::IteratorHash { action, .. } => self.action(action, functions),
            Node::Exit(exit) if !exit.effects.is_empty() => Err(Use::Opaque),
            Node::Exit(exit) if terminal => {
                let (Completion::Return(value) | Completion::Raise(value) | Completion::Control(value)) = &exit.completion;
                if exit.state.frozen_bytes.iter().any(|value| self.contains(value)) {
                    return Err(Use::Mutation);
                }
                if self.contains(value) || self.retained_by_state(&exit.state, false) {
                    return Err(Use::Retention);
                }
                Ok(())
            }
            Node::Host { call, .. } if call.continue_with.is_some() || call.substitution.is_some() => Err(Use::Opaque),
            Node::Host { call, .. } if call.args.iter().any(|arg| self.contains(&arg.value)) => Err(Use::Retention),
            Node::Response if terminal => Err(Use::Opaque),
            Node::Branch { .. } | Node::Jump(_) | Node::Host { .. }
            | Node::Response | Node::Exit(_) => Ok(()),
            _ => Err(Use::Opaque),
        }
    }

    fn action(&mut self, action: &Action, functions: &[Function]) -> Result<(), Use> {
        let retained = match action {
            Action::NativeCall { function, args, trace, allocations, .. } => {
                self.allocations(allocations) || self.contains(trace)
                    || args.iter().enumerate().any(|(slot, value)| self.contains(value)
                        && !functions.get(*function).is_some_and(|f| f.private_string_parameters.contains(&slot)))
            }
            Action::ReplaceString { target, .. } | Action::RetagString { target, .. }
            | Action::FreezeString { value: target, .. } => {
                return if self.contains(target) { Err(Use::Mutation) } else { Ok(()) };
            }
            Action::WriteBinding { binding, value, tag, allocations } =>
                self.contains(binding) || self.contains(value)
                    || tag.as_ref().is_some_and(|tag| self.contains(tag)) || self.allocations(allocations),
            Action::ExceptionCause { target, value, allocations } =>
                self.contains(target) || self.contains(value) || self.allocations(allocations),
            Action::Write { hash, pair, allocations, .. } =>
                self.contains(hash) || self.contains(pair) || self.allocations(allocations),
            Action::Merge { hash, inputs, allocations } =>
                self.contains(hash) || self.allocations(allocations) || inputs.iter().any(|input| match input {
                    MergeInput::Hash(value) | MergeInput::StoredEntries(value) => self.contains(value),
                    MergeInput::Pairs(values) => values.iter().any(|value| self.contains(value)),
                }),
            Action::PushArray { array, items, allocations } =>
                self.contains(array) || items.iter().any(|value| self.contains(value)) || self.allocations(allocations),
            Action::Materialize { allocations } | Action::FreshCollection { allocations } =>
                self.allocations(allocations),
            Action::Scanner { args, .. } | Action::HandlerValues { values: args, .. } =>
                args.iter().any(|value| self.contains(value)),
            Action::Snapshot { value, .. } => self.contains(value),
            Action::FreezeCollection { .. } | Action::JoinArray { .. }
            | Action::ReadBinding { .. } | Action::ReadExceptionBinding { .. } | Action::DeleteBinding { .. }
            | Action::Count { .. } | Action::Read { .. } | Action::FindContentType { .. }
            | Action::Delete { .. } | Action::Clear { .. } | Action::ShiftHash { .. } | Action::Copy { .. }
            | Action::LastArray { .. } | Action::ArrayAt { .. } | Action::PopArray { .. }
            | Action::ShiftArray { .. } | Action::CompactArray { .. } => false,
        };
        if retained { Err(Use::Retention) } else { Ok(()) }
    }

    pub(crate) fn retained_by_state(&mut self, state: &State, include_frames: bool) -> bool {
        state.world_ivars.iter().flat_map(|(owner, ivars)| std::iter::once(owner).chain(ivars.values()))
            .chain(state.capture_cells.values())
            .chain(state.runtime_arrays.values())
            .chain(state.runtime_hashes.values())
            .chain(state.frozen_arrays.iter())
            .chain(state.env.iter().flat_map(|(key, value)| [key, value]))
            .chain(state.env_presence.iter().flat_map(|(key, value)| [key, value]))
            .chain(state.aliases.iter().flat_map(|(key, value)| [key, value]))
            .chain(state.exception_pointers.iter().flat_map(|(key, value)| [key, value]))
            .chain(state.exception_causes.iter().flat_map(|(key, value)| [key, value]))
            .chain(state.code.iter().map(|instruction| instruction.value()))
            .any(|value| self.contains(value))
            || state.heap.values().filter(|object| include_frames || object.kind != "Frame").any(|object| {
                object.ivars.values().chain(&object.data).chain(object.site.values())
                    .chain(object.pairs.iter().flat_map(|(key, value)| [key, value]))
                    .chain(std::iter::once(&object.default)).any(|value| self.contains(value))
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ids::NodeId, plan::Exit};

    fn formal(plan: &Plan) -> (ExprId, Value) {
        let value = plan.expressions.borrow_mut().fresh(
            Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false },
            Types::BYTES,
        );
        let Value::Dynamic { id, .. } = value else { unreachable!() };
        (id, value)
    }

    #[test]
    fn separates_a_copied_return_from_a_retained_argument() {
        let mut plan = Plan::default();
        let (first, input) = formal(&plan);
        let (second, other) = formal(&plan);
        let copied = plan.expressions.borrow_mut().fresh_copy(input);
        let value = Value::Sequence(vec![copied, other.clone()].into());
        plan.push(Node::Exit(Exit { completion: Completion::Return(value), state: State::default(), effects: vec![] }.into()));
        assert_eq!(private_parameters(&plan, [first, second].into_iter().enumerate(), &[]), BTreeSet::from([0]));

        let error = Value::error_with_message("ArgumentError", other);
        plan.push(Node::Exit(Exit { completion: Completion::Raise(error), state: State::default(), effects: vec![] }.into()));
        assert_eq!(private_parameters(&plan, std::iter::once((0, second)), &[]), BTreeSet::new());
    }

    #[test]
    fn refuses_mutation_through_a_value_with_the_same_header() {
        let mut plan = Plan::default();
        let (param, input) = formal(&plan);
        let encoding = expr::Encoding::Utf8;
        let alias = plan.expressions.borrow_mut().fresh(
            Expr::KnownBytes { bytes: b"text".to_vec().into(), value: input, encoding },
            Types::BYTES,
        );
        plan.push(Node::IteratorHash {
            action: Action::RetagString { target: alias, encoding: expr::Encoding::Binary }.into(),
            next: NodeId(0),
        });
        assert!(private_parameters(&plan, std::iter::once((0, param)), &[]).is_empty());
    }

    #[test]
    fn refuses_retention_in_state_or_by_an_unpublished_callee() {
        let mut plan = Plan::default();
        let (param, input) = formal(&plan);
        let mut state = State::default();
        state.env.insert(Value::text("key"), input.clone());
        plan.push(Node::Exit(Exit {
            completion: Completion::Return(Value::Nil), state, effects: vec![],
        }.into()));
        assert!(private_parameters(&plan, std::iter::once((0, param)), &[]).is_empty());

        plan.nodes.clear();
        plan.push(Node::IteratorHash {
            action: Action::NativeCall {
                function: 0, event: 0, receiver: None, writes_receiver: false,
                args: vec![input], trace: Value::Nil, allocations: vec![],
            }.into(),
            next: NodeId(0),
        });
        assert!(private_parameters(&plan, std::iter::once((0, param)), &[]).is_empty());
    }
}
