//! May-write sets for native arguments, including calls, loops, and exceptional exits.
use crate::{expr::Expressions, ids::ExprId, plan::{ArrayEach, EachNode, Node, Plan},
    recursive_methods::Function, runtime_hashes::Action, value::Value};
use std::collections::{BTreeMap, BTreeSet, VecDeque};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Origin {
    Argument(usize),
    Fresh,
    Unknown,
}

#[derive(Clone, Copy, Eq, PartialEq)]
pub(crate) enum Family { Array, Cell, Hash }

struct Bindings<'a> {
    family: Family,
    formals: &'a [ExprId],
    arena: &'a Expressions,
    first_expression: usize,
}

impl Bindings<'_> {
    fn origin(&self, value: &Value) -> Origin {
        if let Value::Dynamic { id, .. } = value {
            if let Some(slot) = self.formals.iter().position(|formal| formal == id) {
                return Origin::Argument(slot);
            }
            let fresh = match self.family {
                Family::Array => crate::array_facts::allocation(self.arena, value).is_some(),
                Family::Cell | Family::Hash => crate::binding_postconditions::allocation(self.arena, value).is_some(),
            };
            if fresh && id.0 as usize >= self.first_expression {
                return Origin::Fresh;
            }
        }
        Origin::Unknown
    }
}

/// May-writes include every exit, including a write immediately before raise
/// or throw. Translate a callee's arguments back to slots of the outer call.
/// Unresolved pointers or incomplete bodies conservatively kill all reads.
#[derive(Clone, Debug, Default)]
pub(crate) struct Writes {
    arguments: BTreeSet<usize>,
    calls: Vec<(usize, Vec<Origin>)>,
}

impl Writes {
    pub(crate) fn rebind(&mut self, target: impl Fn(usize) -> Option<usize>) -> Option<()> {
        for (id, _) in &mut self.calls { *id = target(*id)?; }
        Some(())
    }

    fn write(&mut self, target: &Value, bindings: &Bindings<'_>) -> Option<()> {
        match bindings.origin(target) {
            Origin::Argument(slot) => { self.arguments.insert(slot); }
            Origin::Fresh => {}
            Origin::Unknown => return None,
        }
        Some(())
    }

    fn action(&mut self, action: &Action, bindings: &Bindings<'_>) -> Option<()> {
        if let Action::NativeCall { function, args, .. } = action {
            let origins = args.iter().map(|value| bindings.origin(value)).collect();
            self.calls.push((*function, origins));
        } else {
            match (bindings.family, action) {
                (Family::Cell, Action::WriteBinding { binding, .. } | Action::DeleteBinding { binding, .. }) =>
                    self.write(binding, bindings)?,
                (Family::Hash, Action::Write { hash, .. } | Action::Delete { hash, .. }
                    | Action::ShiftHash { hash, .. } | Action::Clear { hash } | Action::Merge { hash, .. }) =>
                    self.write(hash, bindings)?,
                // Record fields have separate invalidation. Freezing the
                // header can affect a later destructive operation on it.
                (Family::Array, Action::StoreField { .. }) => {}
                (Family::Array, Action::FreezeCollection { value }) if crate::expr::types(value)
                    .is_none_or(|ty| ty.contains(crate::expr::Types::ARRAY)) => self.write(value, bindings)?,
                (Family::Array, action) => {
                    if let Some(crate::effect_properties::Writes::Array(target)) = crate::effect_properties::writes(action) {
                        self.write(target, bindings)?;
                    }
                }
                _ => {}
            }
        }
        Some(())
    }

    fn iteration(&mut self, iteration: &ArrayEach, bindings: &Bindings<'_>) -> Option<()> {
        if bindings.family == Family::Array && iteration.in_place.is_some() { self.write(&iteration.array, bindings)?; }
        for node in &iteration.nodes {
            match node {
                EachNode::Hash { action, .. } => self.action(action, bindings)?,
                EachNode::Loop { iteration, .. } => self.iteration(iteration, bindings)?,
                _ => {}
            }
        }
        Some(())
    }

    fn scan(&mut self, nodes: &[Node], bindings: &Bindings<'_>) -> Option<()> {
        for node in nodes {
            match node {
                Node::IteratorHash { action, .. } => self.action(action, bindings)?,
                Node::ArrayEach { iteration, .. } => self.iteration(iteration, bindings)?,
                Node::Exit(exit) if !exit.effects.is_empty() => return None,
                Node::LoopNext { effects, .. } if !effects.is_empty() => return None,
                _ => {}
            }
        }
        Some(())
    }

    pub(crate) fn from_body(plan: &Plan, formals: &[ExprId], first_expression: usize, family: Family) -> Option<Self> {
        let arena = plan.expressions.borrow();
        let bindings = Bindings { formals, arena: &arena, first_expression, family };
        let mut writes = Self::default();
        writes.scan(&plan.nodes, &bindings)?;
        Some(writes)
    }

    pub(crate) fn collect(functions: &[Function], root: usize, arity: usize, family: Family) -> Option<BTreeSet<usize>> {
        Self::collect_with(root, arity, |id| {
            let f = functions.get(id)?;
            f.body.as_ref()?;
            match family {
                Family::Array => &f.array_writes,
                Family::Cell => &f.cell_writes,
                Family::Hash => &f.hash_writes,
            }.as_ref()
        })
    }

    pub(crate) fn collect_with<'a>(root: usize, arity: usize,
        summary: impl Fn(usize) -> Option<&'a Self>,
    ) -> Option<BTreeSet<usize>> {
        let mut summaries = BTreeMap::new();
        let mut callers = BTreeMap::<usize, Vec<(usize, Vec<Origin>)>>::new();
        let mut pending = vec![root];
        while let Some(id) = pending.pop() {
            if summaries.contains_key(&id) { continue; }
            let writes = summary(id)?;
            for (callee, actuals) in &writes.calls {
                callers.entry(*callee).or_default().push((id, actuals.clone()));
                pending.push(*callee);
            }
            summaries.insert(id, writes.arguments.clone());
        }

        Self::propagate(summaries, &callers, root, arity)
    }

    fn propagate(mut summaries: BTreeMap<usize, BTreeSet<usize>>,
        callers: &BTreeMap<usize, Vec<(usize, Vec<Origin>)>>, root: usize, arity: usize,
    ) -> Option<BTreeSet<usize>> {
        // Propagate each newly discovered formal once per function, including
        // recursive calls with permuted arguments. No call strings are enumerated.
        let mut changed: VecDeque<_> = summaries.iter().flat_map(|(&id, slots)|
            slots.iter().map(move |&slot| (id, slot))).collect();
        while let Some((callee, slot)) = changed.pop_front() {
            for (caller, actuals) in callers.get(&callee).into_iter().flatten() {
                match actuals.get(slot)? {
                    Origin::Fresh => {}
                    Origin::Unknown => return None,
                    Origin::Argument(formal) => {
                        if summaries.get_mut(caller)?.insert(*formal) {
                            changed.push_back((*caller, *formal));
                        }
                    }
                }
            }
        }
        let written = summaries.remove(&root)?;
        written.iter().all(|slot| *slot < arity).then_some(written)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{expr::{Expr, Types}, ids::NodeId, machine::Completion, plan::Exit, state::State};
    use std::rc::Rc;
    #[test]
    fn recursive_calls_translate_writes_back_to_all_aliased_formals() {
        let seed = BTreeMap::from([(0, BTreeSet::new()), (1, BTreeSet::from([0]))]);
        // The inner call swaps its first two arguments. The outer caller
        // passes a fresh header in slot zero and its own third argument in slot one.
        let mut callers = BTreeMap::from([(1, vec![
            (1, vec![Origin::Argument(1), Origin::Argument(0)]),
            (0, vec![Origin::Fresh, Origin::Argument(2)]),
        ])]);
        assert_eq!(Writes::propagate(seed.clone(), &callers, 0, 3), Some(BTreeSet::from([2])));
        callers.get_mut(&1).unwrap().push((0, vec![Origin::Fresh, Origin::Unknown]));
        assert_eq!(Writes::propagate(seed, &callers, 0, 3), None);
    }

    #[test]
    fn shared_hash_writes_follow_formals_and_ignore_private_allocations() {
        let mut plan = Plan::default();
        let input = plan.expressions.borrow_mut().fresh(Expr::HeapParameter { values: Types::INT }, Types::HASH);
        let Value::Dynamic { id, .. } = input else { unreachable!() };
        let event = plan.expressions.borrow().nodes.len() as u32;
        let private = plan.expressions.borrow_mut().fresh(Expr::CollectionSlot {
            event, values: Some(Types::INT),
        }, Types::HASH);
        let clear = |hash| Node::IteratorHash { action: Rc::new(Action::Clear { hash }), next: NodeId(1) };
        plan.push(clear(private));
        let writes = || Writes::from_body(&plan, &[id], event as usize, Family::Hash);
        assert!(writes().unwrap().arguments.is_empty());
        plan.push(clear(input));
        assert_eq!(Writes::from_body(&plan, &[id], event as usize, Family::Hash).unwrap().arguments,
            BTreeSet::from([0]));
        // A reference loaded indirectly may alias any incoming Hash.
        let unknown = plan.expressions.borrow_mut().fresh(Expr::HeapParameter { values: Types::INT }, Types::HASH);
        plan.push(clear(unknown));
        assert!(Writes::from_body(&plan, &[id], event as usize, Family::Hash).is_none());
    }

    #[test]
    fn mutation_before_an_exception_is_observable() {
        let mut plan = Plan::default();
        let source = plan.expressions.borrow_mut().fresh(Expr::HeapParameter { values: Types::INT }, Types::ARRAY);
        let Value::Dynamic { id, .. } = source else { unreachable!() };
        plan.push(Node::IteratorHash { action: Rc::new(Action::PopArray { event: 2, array: source }), next: NodeId(1) });
        plan.push(Node::Exit(Rc::new(Exit { completion: Completion::Raise(Value::Nil), state: State::default(), effects: vec![] })));
        let arena = plan.expressions.borrow();
        let bindings = Bindings { formals: &[id], arena: &arena, first_expression: 1, family: Family::Array };
        let mut writes = Writes::default();
        writes.scan(&plan.nodes, &bindings).unwrap();
        assert_eq!(writes.arguments, BTreeSet::from([0]));
    }
}
