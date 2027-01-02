//! Prove that ordered Hash traversal cannot be invalidated by a callback.
use crate::{
    builtins::Failure,
    expr::{self, Expr, Expressions, Types},
    ids::ExprId,
    plan::{ArrayEach, EachNode, HashInitializer, Node},
    recursive_methods::Function,
    runtime_hashes::{Action, Allocation},
    value::Value,
};
use serde::Serialize;
use std::collections::{BTreeMap, BTreeSet};

const HASHES: Types = Types(Types::HASH.0 | Types::QUERY_PARAMS.0 | Types::INDIFFERENT_HASH.0);

#[derive(Clone, Debug, Serialize)]
pub(crate) struct Proof {
    parameter: u32,
    source_expression: u32,
    native_bodies_checked: BTreeSet<usize>,
    call_contexts_checked: usize,
    fresh_mutation_targets: usize,
    nonalias_argument_targets: usize,
}

#[derive(Clone, Default)]
struct Origins {
    formals: BTreeMap<ExprId, bool>,
    fresh: BTreeSet<u32>,
    collectors: BTreeMap<ExprId, bool>,
    loop_activation: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Alias {
    Possible,
    Fresh,
    Argument,
    Disjoint,
}

struct Check<'a> {
    source: &'a Value,
    parameter: ExprId,
    arena: &'a Expressions,
    functions: &'a [Function],
    provenance: &'a Provenance,
    source_roots: Option<BTreeSet<Root>>,
    calls: BTreeSet<(usize, Vec<bool>)>,
    proof: Proof,
}

impl Check<'_> {
    fn alias(&self, value: &Value, origins: &Origins, remaining: u8) -> Alias {
        if value == self.source {
            return Alias::Possible;
        }
        if expr::types(value).is_some_and(|types| !types.contains(HASHES)) {
            return Alias::Disjoint;
        }
        let Value::Dynamic { id, types } = value else { return Alias::Possible };
        if matches!(self.source, Value::Dynamic { id: source, .. } if id == source) {
            return Alias::Possible;
        }
        if remaining == 0 {
            return Alias::Possible;
        }
        if let Some(aliases) = origins.formals.get(id) {
            return if *aliases { Alias::Possible } else { Alias::Argument };
        }
        match self.arena.nodes.get(id.0 as usize) {
            Some(Expr::CollectionSlot { event, .. }) if origins.fresh.contains(event) => Alias::Fresh,
            Some(Expr::EachHash { event, .. }) if origins.collectors.get(event) == Some(&false) =>
                Alias::Disjoint,
            _ if origins.loop_activation && self.source_roots.as_ref()
                .is_some_and(|source| self.provenance.roots(self.arena, value, 32)
                    .is_ok_and(|target| source.is_disjoint(&target))) => Alias::Disjoint,
            Some(Expr::Snapshot { value, .. }) | Some(Expr::KnownBytes { value, .. }) =>
                self.alias(value, origins, remaining - 1),
            Some(Expr::Select { yes, no, .. })
                if self.alias(yes, origins, remaining - 1) != Alias::Possible
                    && self.alias(no, origins, remaining - 1) != Alias::Possible => Alias::Disjoint,
            Some(Expr::EachHash { .. }) => Alias::Possible,
            _ if !expr::types(self.source).is_some_and(|source| types.contains(source)) =>
                Alias::Disjoint,
            _ => Alias::Possible,
        }
    }

    fn node_actions<'a>(nodes: &'a [Node]) -> impl Iterator<Item = &'a Action> {
        nodes.iter().filter_map(|node| match node {
            Node::IteratorHash { action, .. } => Some(action.as_ref()),
            _ => None,
        })
    }

    fn loop_actions(iteration: &ArrayEach) -> impl Iterator<Item = &Action> {
        iteration.nodes.iter().filter_map(|node| match node {
            EachNode::Hash { action, .. } => Some(action.as_ref()),
            _ => None,
        })
    }

    fn allocations<'a>(origins: &mut Origins, actions: impl Iterator<Item = &'a Action>) {
        for action in actions {
            let allocations = match action {
                Action::Materialize { allocations } | Action::FreshCollection { allocations }
                | Action::NativeCall { allocations, .. }
                | Action::Write { allocations, .. } | Action::Merge { allocations, .. } | Action::WriteBinding { allocations, .. }
                | Action::PushArray { allocations, .. } => allocations,
                Action::Copy { event, .. } => {
                    origins.fresh.insert(*event);
                    continue;
                }
                _ => continue,
            };
            origins.fresh.extend(allocations.iter().filter_map(|allocation| match allocation {
                Allocation::Hash { event, .. } | Allocation::HashCopy { event, .. } => Some(*event),
                Allocation::Instance { .. } | Allocation::Array { .. } | Allocation::Exception { .. } | Allocation::SplitArray { .. }
                | Allocation::ArrayCopy { .. }
                | Allocation::Binding { .. } => None,
            }));
        }
    }

    fn iteration(&mut self, iteration: &ArrayEach, mut origins: Origins) -> Result<(), Failure> {
        if let Some(initializer) = &iteration.hash {
            let aliases = match initializer {
                HashInitializer::Existing(value) => self.alias(value, &origins, 32) == Alias::Possible,
                _ => false,
            };
            origins.collectors.insert(iteration.parameter, aliases);
        }
        Self::allocations(&mut origins, Self::loop_actions(iteration));
        for action in Self::loop_actions(iteration) {
            self.action(action, &origins)?;
        }
        for node in &iteration.nodes {
            if let EachNode::Loop { iteration, .. } = node {
                self.iteration(iteration, origins.clone())?;
            }
        }
        Ok(())
    }

    fn action(&mut self, action: &Action, origins: &Origins) -> Result<(), Failure> {
        let target = match action {
            Action::NativeCall { function, args, .. } => return self.call(*function, args, origins),
            Action::Write { current_key, .. } if *current_key == Some(self.parameter) => return Ok(()),
            Action::Write { hash, .. } | Action::Delete { hash, .. } | Action::ShiftHash { hash, .. }
            | Action::Clear { hash } | Action::Merge { hash, .. }
            | Action::FreezeCollection { value: hash } => hash,
            _ => return Ok(()),
        };
        match self.alias(target, origins, 32) {
            Alias::Possible => {
                let expr = |value: &Value| match value {
                    Value::Dynamic { id, .. } => self.arena.nodes.get(id.0 as usize),
                    _ => None,
                };
                let source_origin = self.provenance.trace(self.arena, self.source);
                let target_origin = self.provenance.trace(self.arena, target);
                return Err(format!(
                    "runtime Hash iteration has an unproved mutation target: loop {:?}, source {:?} ({:?}; {source_origin}), target {:?} ({:?}; {target_origin}), action {:?}",
                    self.parameter, self.source, expr(self.source), target, expr(target), action,
                ).into());
            }
            Alias::Fresh => self.proof.fresh_mutation_targets += 1,
            Alias::Argument => self.proof.nonalias_argument_targets += 1,
            Alias::Disjoint => {}
        }
        Ok(())
    }

    fn call(&mut self, id: usize, args: &[Value], caller: &Origins) -> Result<(), Failure> {
        let aliases = args.iter().map(|value| self.alias(value, caller, 32) == Alias::Possible)
            .collect::<Vec<_>>();
        if !self.calls.insert((id, aliases.clone())) {
            return Ok(());
        }
        let function = self.functions.get(id).filter(|function| function.id == id)
            .ok_or("Hash iteration calls an unknown native body")?;
        let body = function.body.as_ref().ok_or("Hash iteration calls an unfinished native body")?;
        if function.parameters.len() != aliases.len() + 1 {
            return Err("Hash iteration native arguments do not match their body".into());
        }
        self.proof.native_bodies_checked.insert(id);
        let mut origins = Origins {
            formals: function.parameters.iter().copied().zip(aliases).collect(),
            ..Origins::default()
        };
        Self::allocations(&mut origins, Self::node_actions(&body.nodes));
        for action in Self::node_actions(&body.nodes) {
            self.action(action, &origins)?;
        }
        for node in &body.nodes {
            if let Node::ArrayEach { iteration, .. } = node {
                self.iteration(iteration, origins.clone())?;
            }
        }
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Root {
    Allocation(u32),
    NativeReturn(u32),
    Collector(ExprId),
    // The host transfers a value tree. Its decoder constructs new Ruby
    // containers and cannot return a reference to a local allocation.
    // Deliberately treat all such replies as potentially aliasing.
    Decoded,
}

#[derive(Debug)]
enum UnknownRoot {
    RuntimeValueRequired,
    AnalysisLimit,
    Incomplete(ExprId),
    NoAllocation,
}

#[derive(Default)]
pub(crate) struct Provenance {
    pub(crate) parameters: BTreeSet<ExprId>,
    hosts: BTreeSet<u32>,
    allocations: BTreeSet<u32>,
    calls: BTreeSet<u32>,
    collectors: BTreeMap<ExprId, Option<HashInitializer>>,
    incoming: BTreeMap<(u32, usize), Vec<Value>>,
}

impl Provenance {
    fn trace(&self, arena: &Expressions, value: &Value) -> String {
        match self.roots(arena, value, 32) {
            Ok(roots) => format!("origins {roots:?}"),
            Err(UnknownRoot::RuntimeValueRequired) => "origin is not a runtime value".into(),
            Err(UnknownRoot::AnalysisLimit) => "provenance exceeds 32 expressions".into(),
            Err(UnknownRoot::Incomplete(id)) =>
                format!("origin {id:?} is {:?}", arena.nodes.get(id.0 as usize)),
            Err(UnknownRoot::NoAllocation) => "provenance has no allocation".into(),
        }
    }

    pub(crate) fn collect(nodes: &[Node]) -> Self {
        let mut origins = Origins::default();
        Check::allocations(&mut origins, Check::node_actions(nodes));
        let mut incoming = BTreeMap::<_, Vec<_>>::new();
        let mut calls = BTreeSet::new();
        let mut assignments = |action: &Action| {
            if let Action::NativeCall { event, .. } = action {
                calls.insert(*event);
            }
            if let Action::HandlerValues { event, values } = action {
                for (field, value) in values.iter().enumerate() {
                    if expr::types(value).is_none_or(|types| types.contains(HASHES)) {
                        incoming.entry((*event, field)).or_default().push(value.clone());
                    }
                }
            }
        };
        Check::node_actions(nodes).for_each(&mut assignments);
        let mut collectors = BTreeMap::new();
        let mut collect_loop = |iteration: &ArrayEach| {
            if let Some(initializer) = &iteration.hash {
                collectors.entry(iteration.parameter)
                    .and_modify(|slot| *slot = None)
                    .or_insert_with(|| Some(initializer.clone()));
            }
            Check::allocations(&mut origins, Check::loop_actions(iteration));
            Check::loop_actions(iteration).for_each(&mut assignments);
        };
        let mut hosts = BTreeSet::new();
        for node in nodes {
            if let Node::Host { call, .. } = node { hosts.insert(call.event); }
            if let Node::ArrayEach { iteration, .. } = node {
                collect_loop(iteration);
                iteration.walk_nodes(&mut |node| {
                    if let EachNode::Host { call, .. } = node { hosts.insert(call.event); }
                    if let EachNode::Loop { iteration, .. } = node {
                        collect_loop(iteration);
                    }
                });
            }
        }
        Self { allocations: origins.fresh, calls, collectors, incoming, hosts, parameters: BTreeSet::new() }
    }

    // Only a direct reply decoded in this very activation is guaranteed
    // to postdate its arguments. Two input parameters may still alias, as
    // may two decoded references carried across a loop or a call.
    fn local_reply(&self, arena: &Expressions, source: &Value) -> bool {
        matches!(arena.ordered_result(source),
            Some(Expr::HostSlot { event, kind: crate::host::Scalar::JsonValue(_) | crate::host::Scalar::JsonSymbolized, .. })
                if self.hosts.contains(event))
    }

    fn roots(&self, arena: &Expressions, value: &Value, remaining: u8) -> Result<BTreeSet<Root>, UnknownRoot> {
        let mut roots = BTreeSet::new();
        let mut pending = vec![value];
        let mut visited = BTreeSet::new();
        while let Some(value) = pending.pop() {
            let Value::Dynamic { id, .. } = value else { return Err(UnknownRoot::RuntimeValueRequired) };
            if !visited.insert(*id) {
                continue;
            }
            if visited.len() > usize::from(remaining) {
                return Err(UnknownRoot::AnalysisLimit);
            }
            self.origins(arena, *id, &mut pending, &mut roots).ok_or(UnknownRoot::Incomplete(*id))?;
        }
        (!roots.is_empty()).then_some(roots).ok_or(UnknownRoot::NoAllocation)
    }

    fn origins<'a>(
        &'a self, arena: &'a Expressions, id: ExprId, pending: &mut Vec<&'a Value>,
        roots: &mut BTreeSet<Root>,
    ) -> Option<()> {
        if let Some(origins) = arena.array_child_hash_origins.get(&id) {
            if !origins.iter().all(|root| match root {
                Root::Allocation(event) => self.allocations.contains(event),
                Root::NativeReturn(event) => self.calls.contains(event),
                Root::Collector(_) | Root::Decoded => false,
            }) {
                return None;
            }
            roots.extend(origins.iter().copied());
            return Some(());
        }
        match arena.nodes.get(id.0 as usize)? {
            Expr::HostSlot { kind: crate::host::Scalar::JsonValue(_) | crate::host::Scalar::JsonSymbolized, .. } => {
                roots.insert(Root::Decoded);
            }
            Expr::CollectionSlot { event, .. } if self.allocations.contains(event) => {
                roots.insert(Root::Allocation(*event));
            }
            Expr::EachHash { event, .. } => match self.collectors.get(event)?.as_ref()? {
                HashInitializer::Existing(value) => pending.push(value),
                _ => { roots.insert(Root::Collector(*event)); }
            },
            Expr::Snapshot { value, .. } => pending.push(value),
            Expr::Select { yes, no, .. } => pending.extend([yes, no]),
            Expr::HandlerValue { event, field, .. } => {
                pending.extend(self.incoming.get(&(*event, usize::from(*field)))?);
            }
            _ => return None,
        }
        Some(())
    }
}

pub(crate) fn prove(
    iteration: &ArrayEach,
    arena: &Expressions,
    functions: &[Function],
    provenance: &Provenance,
) -> Result<Proof, Failure> {
    let Value::Dynamic { id, types } = &iteration.array else {
        return Err("Hash iteration source has no represented Hash provenance".into());
    };
    if *types == Types(0) || !types.subset(HASHES) {
        return Err("Hash iteration source has no represented Hash provenance".into());
    }
    let parameter = iteration.parameter;
    let mut check = Check {
        source: &iteration.array,
        parameter,
        arena,
        functions,
        provenance,
        source_roots: provenance.roots(arena, &iteration.array, 32).ok(),
        calls: BTreeSet::new(),
        proof: Proof {
            parameter: parameter.0,
            source_expression: id.0,
            native_bodies_checked: BTreeSet::new(),
            call_contexts_checked: 0,
            fresh_mutation_targets: 0,
            nonalias_argument_targets: 0,
        },
    };
    let mut origins = Origins { loop_activation: true, ..Origins::default() };
    if provenance.local_reply(arena, &iteration.array) {
        origins.formals.extend(provenance.parameters.iter().map(|&id| (id, false)));
    }
    check.iteration(iteration, origins)?;
    check.proof.call_contexts_checked = check.calls.len();
    Ok(check.proof)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ids::NodeId;

    #[test]
    fn a_snapshot_of_an_array_child_proves_only_disjoint_hash_writes() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "objects": [], "ireps": []
        })).unwrap();
        let mut machine = crate::machine::Machine::new(world).unwrap();
        let mut arena = machine.expressions.borrow_mut();
        let mut allocate = |types| {
            let event = arena.nodes.len() as u32;
            (event, arena.fresh(Expr::CollectionSlot { event, values: None }, types))
        };
        let (hash_event, hash) = allocate(Types::HASH);
        let (other_event, other) = allocate(Types::HASH);
        let (array_event, array) = allocate(Types::ARRAY);
        let (_, copy) = allocate(Types::ARRAY);
        let items = vec![Value::int(201), hash.clone()];
        let allocations = vec![
            Allocation::Hash { event: hash_event, pairs: vec![], types: Types::HASH, frozen: false },
            Allocation::Hash { event: other_event, pairs: vec![], types: Types::HASH, frozen: false },
            Allocation::Array { event: array_event, items: items.clone(), frozen: false },
        ];
        machine.array_facts.note_array_allocation(&arena, &array, &items, &allocations,
            &mut machine.iterator_hash_reads);
        arena.set_heap_regions(&copy, crate::heap_regions::Regions::shared(Types::HASH, Types::NIL));
        drop(arena);
        machine.array_facts.set_shape(&copy, machine.array_facts.shape(&array).unwrap().clone().after_remove(true));
        let (items, read) = crate::runtime_hashes::destructure(&mut machine, copy.clone(), 1);
        let action = |action: Action| Node::IteratorHash { action: action.into(), next: NodeId(0) };
        let nodes = [action(Action::FreshCollection { allocations }), action(read)];
        let provenance = Provenance::collect(&nodes);
        let as_hash = |value: &Value| {
            let Value::Dynamic { id, .. } = value else { unreachable!() };
            Value::Dynamic { id: *id, types: Types::HASH }
        };
        let mut iteration = ArrayEach {
            array: as_hash(&items[0]), hash_input: true, shared_array_input: false, reverse: false,
            in_place: None, indexed: false, input_start: None, hash: None, collect: false, shared_output: false,
            parameter: ExprId(20), root: NodeId(0), nodes: vec![],
        };
        let write = |hash| EachNode::Hash {
            action: Action::Clear { hash }.into(), next: NodeId(0),
        };
        iteration.nodes = vec![write(other.clone())];
        assert!(prove(&iteration, &machine.expressions.borrow(), &[], &provenance).is_ok());
        iteration.nodes = vec![write(hash)];
        assert!(prove(&iteration, &machine.expressions.borrow(), &[], &provenance).is_err());

        machine.array_facts.write(&machine.expressions.borrow(), &copy);
        let (items, read) = crate::runtime_hashes::destructure(&mut machine, copy, 1);
        let mut nodes = nodes.to_vec();
        nodes.push(action(read));
        iteration.array = as_hash(&items[0]);
        iteration.nodes = vec![write(other)];
        assert!(prove(&iteration, &machine.expressions.borrow(), &[], &Provenance::collect(&nodes)).is_err());
    }

    #[test]
    fn decoded_trees_are_disjoint_from_local_allocations_but_not_from_each_other() {
        let mut arena = Expressions::default();
        let source = arena.fresh(Expr::HostSlot {
            event: 0, slot: 0, kind: crate::host::Scalar::JsonValue(0),
        }, Types::HASH);
        let reply = arena.fresh(Expr::HostSlot {
            event: 1, slot: 0, kind: crate::host::Scalar::JsonSymbolized,
        }, Types::HASH);
        let local = arena.fresh(Expr::CollectionSlot { event: 2, values: None }, Types::HASH);
        let mut provenance = Provenance::default();
        provenance.allocations.insert(2);
        assert!(!provenance.local_reply(&arena, &source));
        provenance.hosts.insert(0);
        assert!(provenance.local_reply(&arena, &source));
        assert!(!provenance.local_reply(&arena, &reply));
        let source = provenance.roots(&arena, &source, 32).unwrap();
        assert!(!source.is_disjoint(&provenance.roots(&arena, &reply, 32).unwrap()));
        assert!(source.is_disjoint(&provenance.roots(&arena, &local, 32).unwrap()));
    }

    #[test]
    fn hash_phi_keeps_all_allocation_origins() {
        let mut arena = Expressions::default();
        let mut allocate = |event| arena.fresh(Expr::CollectionSlot { event, values: None }, Types::HASH);
        let (left, right, other) = (allocate(0), allocate(1), allocate(2));
        let phi = arena.fresh(Expr::HandlerValue {
            event: 3, field: 0, encoding: None, modes: None, element: None,
            non_ascii: None, joined_string: false, shared_heap_read: true,
        }, Types::HASH);
        let action = |action: Action| Node::IteratorHash { action: action.into(), next: NodeId(0) };
        let mut nodes = vec![action(Action::FreshCollection {
            allocations: (0..3).map(|event| Allocation::Hash {
                event, pairs: vec![], types: Types::HASH, frozen: false,
            }).collect(),
        })];
        nodes.extend([left.clone(), right.clone()].into_iter()
            .map(|value| action(Action::HandlerValues { event: 3, values: vec![value] })));
        let sites = Provenance::collect(&nodes);
        let origins = sites.roots(&arena, &phi, 32).unwrap();
        assert_eq!(origins.len(), 2);
        assert!(origins.is_disjoint(&sites.roots(&arena, &other, 32).unwrap()));
        assert!(!origins.is_disjoint(&sites.roots(&arena, &left, 32).unwrap()));

        nodes.push(action(Action::HandlerValues { event: 3, values: vec![Value::Local(4)] }));
        assert!(Provenance::collect(&nodes).roots(&arena, &phi, 32).is_err());
    }
}
