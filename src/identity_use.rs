//! Mark identities that a continuation or a native body may mutate or retain.
//! Walk backwards from all observable uses at once. An expression arena is
//! shared by sibling paths; their heaps, aliases and lexical cells are not.
use crate::{
    expr::{Expr, Expressions, PureOp, Types},
    ids::ExprId,
    machine::Completion,
    plan::{Node, Plan},
    recursive_methods::Function,
    runtime_hashes::{Action, Allocation, MergeInput},
    state::State,
    value::Value,
};
use std::{collections::{BTreeSet, HashMap, HashSet}, rc::Rc};

pub(crate) fn private_parameters(
    plan: &Plan, parameters: impl Iterator<Item = (usize, ExprId)>, functions: &[Function],
) -> BTreeSet<usize> {
    let arena = plan.expressions.borrow();
    let mut parameters = parameters.filter(|(_, id)| matches!(arena.nodes.get(id.0 as usize), Some(Expr::Parameter { .. }))).peekable();
    if parameters.peek().is_none() { return BTreeSet::new(); }
    let uses = Uses::effects(&arena, &plan.nodes, functions, true);
    parameters.filter_map(|(slot, id)| (!uses.opaque && !uses.expressions.contains(&id)).then_some(slot)).collect()
}

#[derive(Default)]
pub(crate) struct Uses {
    opaque: bool,
    expressions: HashSet<ExprId>,
    locals: HashSet<u64>,
    pub(crate) inspected_nodes: usize,
}

impl Uses {
    pub(crate) fn effects(arena: &Expressions, nodes: &[Node], functions: &[Function], terminal: bool) -> Self {
        let mut scan = Scan::new(arena);
        for node in nodes {
            scan.uses.inspected_nodes += 1;
            scan.node(node, functions, terminal);
            if scan.uses.opaque { break; }
        }
        scan.uses
    }

    pub(crate) fn local_roots(&self) -> impl Iterator<Item = Value> + '_ {
        self.locals.iter().copied().map(Value::Local)
    }

    pub(crate) fn protects(&self, value: &Value) -> bool {
        self.opaque || match value {
            Value::Dynamic { id, .. } => self.expressions.contains(id),
            Value::Local(id) => self.locals.contains(id),
            _ => true,
        }
    }

    // State has already been projected onto the continuation. Visiting each
    // surviving object once covers cycles and shared children without caching
    // the transitive contents of mutable objects across paths.
    pub(crate) fn continuation(
        arena: &Expressions, state: &State, roots: &[Value], candidates: &HashMap<u64, Value>,
    ) -> Self {
        let mut scan = Scan::new(arena);
        scan.values(roots);
        scan.state(state, Some(candidates));
        scan.uses
    }
}

struct Scan<'a> {
    arena: &'a Expressions,
    uses: Uses,
    expanded: HashSet<ExprId>,
    containers: HashMap<*const Vec<Value>, Rc<Vec<Value>>>,
}

impl<'a> Scan<'a> {
    fn new(arena: &'a Expressions) -> Self {
        Self { arena, uses: Uses::default(), expanded: HashSet::new(), containers: HashMap::new() }
    }

    fn values<'b>(&mut self, values: impl IntoIterator<Item = &'b Value>) {
        for value in values { self.value(value); }
    }

    fn value(&mut self, value: &Value) { self.visit(value, 0); }

    fn visit(&mut self, value: &Value, depth: usize) {
        if self.uses.opaque { return; }
        if depth >= 128 {
            self.uses.opaque = true;
            return;
        }
        match value {
            Value::Local(id) => { self.uses.locals.insert(*id); }
            Value::Dynamic { id, types } => {
                self.uses.expressions.insert(*id);
                // A narrowed scalar view does not carry the original object,
                // but must not suppress a later visit through a wider view.
                if *types != Types(0) && types.subset(Types::NIL.union(Types::BOOL).union(Types::INT))
                    || !self.expanded.insert(*id)
                {
                    return;
                }
                match self.arena.nodes.get(id.0 as usize) {
                    Some(Expr::Copy { .. } | Expr::Apply { op: PureOp::Concat, .. }) => {}
                    Some(Expr::Snapshot { value, .. }) => self.visit(value, depth + 1),
                    Some(Expr::Select { yes, no, .. }) => {
                        self.visit(yes, depth + 1);
                        self.visit(no, depth + 1);
                    }
                    Some(node) => node.visit_inputs(|input| self.visit(input, depth + 1)),
                    None => self.uses.opaque = true,
                }
            }
            Value::Record(_, values) | Value::Sequence(values) => {
                if self.containers.insert(Rc::as_ptr(values), values.clone()).is_none() {
                    for item in values.iter() { self.visit(item, depth + 1); }
                }
            }
            Value::Pointer { id, .. } => self.visit(id, depth + 1),
            Value::Block { receiver, incoming, frame, copy, .. } => {
                self.uses.locals.insert(*frame);
                self.uses.locals.extend(copy);
                self.visit(receiver, depth + 1);
                self.visit(incoming, depth + 1);
            }
            Value::Error { message, identity, backtrace, cause, .. } => {
                for item in [message, identity, backtrace, cause] { self.visit(item, depth + 1); }
            }
            Value::Transfer { value, target, .. } => {
                self.visit(value, depth + 1);
                self.visit(target, depth + 1);
            }
            Value::Environment | Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_)
            | Value::Bytes(_) | Value::Symbol(_) | Value::Saved(_) | Value::Class(_) => {}
        }
    }

    fn allocations(&mut self, allocations: &[Allocation]) {
        for allocation in allocations {
            self.values(match allocation {
                Allocation::Instance { items, .. } | Allocation::Array { items, .. } | Allocation::Hash { pairs: items, .. } => items.as_slice(),
                Allocation::Binding { fields, .. } | Allocation::Exception { fields, .. } => fields.as_slice(),
                Allocation::SplitArray { source, .. } | Allocation::ArrayCopy { source, .. }
                | Allocation::HashCopy { source, .. } => std::slice::from_ref(source),
            });
        }
    }

    fn node(&mut self, node: &Node, functions: &[Function], terminal: bool) {
        match node {
            Node::IteratorHash { action, .. } => self.action(action, functions),
            Node::Exit(exit) if !exit.effects.is_empty() => self.uses.opaque = true,
            Node::Exit(exit) if terminal => {
                let (Completion::Return(value) | Completion::Raise(value) | Completion::Control(value)) = &exit.completion;
                self.value(value);
                self.state(&exit.state, None);
            }
            Node::Host { call, .. } => {
                if call.continue_with.is_some() || call.substitution.is_some() { self.uses.opaque = true; }
                self.values(call.args.iter().map(|arg| &arg.value));
            }
            // A region links nodes in the same plan. The linear scan already
            // covers its body, including all stores before an abrupt exit.
            Node::Region { .. } | Node::RegionExit(_) if !terminal => {}
            Node::RegionReturn(value) if !terminal => self.value(value),
            Node::ArrayEach { iteration, .. } if !terminal => self.iteration(iteration, functions),
            Node::Response if terminal => self.uses.opaque = true,
            Node::Branch { .. } | Node::Jump(_) | Node::Response | Node::Exit(_) => {}
            _ => self.uses.opaque = true,
        }
    }

    // Ordered iteration is a closed subgraph. Its source, carried values
    // and actions can retain an identity. Inspect them even for side exits
    // and nested loops before dropping an unrelated lazy materialization.
    fn iteration(&mut self, iteration: &crate::plan::ArrayEach, functions: &[Function]) {
        use crate::plan::{EachNode, HashInitializer};
        self.value(&iteration.array);
        self.values(&iteration.input_start);
        match &iteration.hash {
            Some(HashInitializer::New(values) | HashInitializer::NewParams(values)
                | HashInitializer::NewIndifferent(values)) => self.values(values),
            Some(HashInitializer::Existing(value)) => self.value(value),
            None => {}
        }
        for node in &iteration.nodes {
            self.uses.inspected_nodes += 1;
            match node {
                EachNode::Jump(_) | EachNode::Invalid => {}
                EachNode::Advance { append, cursor } => self.values(append.iter().chain(cursor)),
                EachNode::Stop { value, append, cursor, .. } => self.values(value.iter().chain(append).chain(cursor)),
                EachNode::Hash { action, .. } => self.action(action, functions),
                EachNode::Loop { iteration, .. } => self.iteration(iteration, functions),
                EachNode::Host { call, .. } => {
                    if call.continue_with.is_some() || call.substitution.is_some() { self.uses.opaque = true; }
                    self.values(call.args.iter().map(|arg| &arg.value));
                }
                EachNode::Branch { test, .. } => self.value(test),
            }
        }
    }

    fn action(&mut self, action: &Action, functions: &[Function]) {
        match action {
            Action::NativeCall { function, args, trace, allocations, .. } => {
                self.allocations(allocations);
                self.value(trace);
                for (slot, value) in args.iter().enumerate() {
                    if !functions.get(*function).is_some_and(|f| f.private_string_parameters.contains(&slot)) {
                        self.value(value);
                    }
                }
            }
            Action::ReplaceString { target, .. } | Action::RetagString { target, .. }
            | Action::FreezeString { value: target, .. } | Action::FreezeCollection { value: target }
            | Action::Clear { hash: target } | Action::Delete { hash: target, .. } | Action::ShiftHash { hash: target, .. }
            | Action::PopArray { array: target, .. } | Action::ShiftArray { array: target, .. }
            | Action::EditArray { array: target, .. } | Action::DeleteBinding { binding: target, .. }
            | Action::Snapshot { value: target, .. } => self.value(target),
            Action::WriteBinding { binding, value, tag, allocations } => {
                self.values([binding, value]);
                self.values(tag);
                self.allocations(allocations);
            }
            Action::ExceptionCause { target, value, allocations }
            | Action::Write { hash: target, pair: value, allocations, .. } => {
                self.values([target, value]);
                self.allocations(allocations);
            }
            Action::Merge { hash, inputs, allocations, .. } => {
                self.value(hash);
                self.allocations(allocations);
                for input in inputs {
                    match input {
                        MergeInput::Hash(value) | MergeInput::StoredEntries(value) => self.value(value),
                        MergeInput::Pairs(values) => self.values(values),
                    }
                }
            }
            Action::StoreField { row, value, allocations, .. } => {
                self.allocations(allocations);
                self.value(row);
                self.value(value);
            }
            Action::ClearArray { array } => { self.value(array); }
            Action::ConcatArray { array, source } => { self.value(array); self.value(source); }
            Action::PushArray { array, items, allocations } => {
                self.value(array);
                self.values(items);
                self.allocations(allocations);
            }
            Action::Materialize { allocations } | Action::FreshCollection { allocations } => self.allocations(allocations),
            Action::Scanner { args, .. } | Action::HandlerValues { values: args, .. } => self.values(args),
            Action::InspectCollection { .. } | Action::JoinArray { .. } | Action::ReadBinding { .. } | Action::ReadExceptionBinding { .. }
            | Action::Count { .. } | Action::Read { .. } | Action::Copy { .. }
            | Action::LastArray { .. } | Action::ArrayAt { .. } => {}
        }
    }

    fn state(&mut self, state: &State, candidates: Option<&HashMap<u64, Value>>) {
        self.values(state.world_ivars.iter().flat_map(|(owner, ivars)| std::iter::once(owner).chain(ivars.values()))
            .chain(state.capture_cells.values())
            .chain(state.runtime_arrays.values())
            .chain(state.runtime_hashes.values())
            .chain(state.frozen_arrays.iter())
            .chain(state.env.iter().flat_map(|(key, value)| [key, value]))
            .chain(state.env_presence.iter().flat_map(|(key, value)| [key, value]))
            .chain(state.exception_pointers.iter().flat_map(|(key, value)| [key, value]))
            .chain(state.exception_causes.iter().flat_map(|(key, value)| [key, value]))
            .chain(state.code.iter().map(|instruction| instruction.value())));
        // Only the candidate's own snapshot binding and matching freeze
        // metadata may be ignored. Two bindings to the same identity are aliases.
        let mut owners = HashSet::new();
        for (key, value) in state.aliases.iter() {
            if let (Some(candidates), Value::Saved(id)) = (candidates, key) {
                if candidates.get(id) == Some(value) && owners.insert(value) { continue; }
            }
            self.values([key, value]);
        }
        self.values(state.frozen_bytes.iter().filter(|v| !owners.contains(*v)));
        if candidates.is_some() {
            self.values(state.escaped_bytes.iter());
            self.values(state.assumptions.iter().flat_map(|(k, v)| [k, v]));
            self.uses.locals.extend(state.escaped_arrays.iter().chain(state.captures.values()));
            self.uses.locals.extend(state.runtime_arrays.keys().chain(state.runtime_hashes.keys()));
        }
        for object in state.heap.values() {
            if candidates.is_none() && object.kind == "Frame" { continue; }
            self.values(object.ivars.values().chain(&object.data).chain(object.site.values())
                .chain(object.pairs.iter().flat_map(|(key, value)| [key, value]))
                .chain(std::iter::once(&object.default)));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{expr, ids::NodeId, plan::Exit};

    fn formal(plan: &Plan) -> (ExprId, Value) {
        let value = plan.expressions.borrow_mut().fresh(
            Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false },
            Types::BYTES,
        );
        let Value::Dynamic { id, .. } = value else { unreachable!() };
        (id, value)
    }

    #[test]
    fn only_the_returned_identity_escapes_a_region_without_other_effects() {
        let plan = Plan::default();
        let (_, untouched) = formal(&plan);
        let (_, returned) = formal(&plan);
        let effects = [
            Node::Region { entry: NodeId(1), next: Some(NodeId(2)), failures: vec![] },
            Node::RegionReturn(returned.clone()), Node::RegionExit(0),
        ];
        let uses = Uses::effects(&plan.expressions.borrow(), &effects, &[], false);
        assert!(uses.protects(&returned));
        assert!(!uses.protects(&untouched));
    }

    #[test]
    fn an_iteration_can_retain_an_exit_value_without_retaining_unrelated_inputs() {
        use crate::plan::{ArrayEach, EachNode};
        let plan = Plan::default();
        let (parameter, untouched) = formal(&plan);
        let (_, saved) = formal(&plan);
        let iteration = ArrayEach {
            array: Value::Local(12), hash_input: false, shared_array_input: false,
            reverse: false, in_place: None, indexed: false, input_start: None, hash: None,
            collect: false, shared_output: false, parameter, root: NodeId(0),
            nodes: vec![EachNode::Stop { index: 0, value: Some(saved.clone()), append: None, cursor: None }],
        };
        let effects = [Node::ArrayEach { iteration: Rc::new(iteration), next: NodeId(1), failures: vec![] }];
        let uses = Uses::effects(&plan.expressions.borrow(), &effects, &[], false);
        assert!(uses.protects(&saved));
        assert!(uses.protects(&Value::Local(12)));
        assert!(!uses.protects(&untouched));
    }

    #[test]
    fn a_narrow_scalar_use_does_not_hide_a_wider_alias() {
        let plan = Plan::default();
        let (_, original) = formal(&plan);
        let (_, unrelated) = formal(&plan);
        let selected = plan.expressions.borrow_mut().fresh(Expr::Select {
            test: Value::Bool(true).into(), yes: original.clone(), no: Value::Nil,
        }, Types::OPTIONAL_BYTES);
        let Value::Dynamic { id, .. } = selected else { unreachable!() };
        let narrow = Value::Dynamic { id, types: Types::NIL };
        for values in [[narrow.clone(), selected.clone()], [selected, narrow]] {
            let mut graph = Value::Sequence(values.to_vec().into());
            for _ in 0..24 { graph = Value::Sequence(vec![graph.clone(), graph].into()); }
            let effects = [Node::IteratorHash {
                action: Action::WriteBinding {
                    binding: Value::Local(42), value: graph, tag: None, allocations: vec![],
                }.into(),
                next: NodeId(0),
            }];
            let uses = Uses::effects(&plan.expressions.borrow(), &effects, &[], false);
            assert!(uses.protects(&original));
            assert!(uses.protects(&Value::Local(42)));
            assert!(!uses.protects(&unrelated));
        }
    }

    #[test]
    fn continuation_includes_world_overlays_hash_defaults_and_pending_transfers() {
        let plan = Plan::default();
        let (_, text) = formal(&plan);
        let (map, mut state) = State::default().allocate("Hash", "Hash", Default::default(), vec![]);
        state = state.update(&map, |o| {
            o.default = text.clone();
            o.pairs.push((Value::Local(7), Value::Local(8)));
        }).unwrap();
        state.world_ivars.insert(Value::Saved(29), [("@map".into(), map.clone())].into());
        let mut error = Value::error("Error");
        let Value::Error { cause, .. } = &mut error else { unreachable!() };
        **cause = Value::Local(9);
        let pending = Value::Transfer {
            kind: "return".into(), value: error.into(), target: Value::Local(10).into(),
        };
        let uses = Uses::continuation(&plan.expressions.borrow(), &state, &[pending], &HashMap::new());
        for value in [text, map, Value::Local(7), Value::Local(8), Value::Local(9), Value::Local(10)] {
            assert!(uses.protects(&value));
        }
        assert!(!uses.protects(&Value::Local(11)));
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
