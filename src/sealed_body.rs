//! Native functions share published bodies. Replaying a body writes fresh loop
//! labels into a private copy of the affected parts of the control graph.
use crate::{
    ids::LoopId,
    plan::{Node, Plan},
};
use std::{cell::RefCell, collections::{BTreeMap, BTreeSet}, rc::Rc};

#[derive(Clone, Debug)]
pub(crate) struct Template {
    loop_ids: Box<[LoopId]>,
    expressions: Rc<crate::expr::Expressions>,
}

impl Template {
    pub(crate) fn snapshot(plan: &Plan) -> Option<Self> {
        let loop_ids = plan.loop_ids();
        let mut seen = BTreeSet::new();
        if loop_ids.iter().any(|id| !seen.insert(*id))
            || plan.nodes.iter().any(|node| matches!(node, Node::LoopNext { id, .. } if !seen.contains(id)))
        {
            return None;
        }
        let expressions = plan.expressions.try_borrow().ok()?;
        Some(Self {
            loop_ids: loop_ids.into_boxed_slice(),
            expressions: Rc::new(expressions.clone()),
        })
    }

    pub(crate) fn replay(
        &self, function: &Rc<crate::reuse::Function>, next_loop: &mut u32,
    ) -> Option<Rc<crate::reuse::Function>> {
        let mut next = *next_loop;
        let mut labels = BTreeMap::new();
        for &old in &self.loop_ids {
            labels.insert(old, LoopId(next));
            next = next.checked_add(1)?;
        }
        let mut body = function.plan.renamed(&labels);
        body.expressions = Rc::new(RefCell::new(self.expressions.as_ref().clone()));
        *next_loop = next;
        Some(Rc::new(crate::reuse::Function { id: function.id, plan: body }))
    }
}

pub(crate) fn publish(plan: Plan) -> Rc<Plan> {
    Rc::new(plan)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        ids::FunctionId, machine::Completion, plan::Exit, reuse::{Cache, Context, Dependencies, Facts, Function, Installed},
        state::State, value::Value,
    };

    #[test]
    fn replay_shares_independent_body_data_and_renames_only_loop_values() {
        let mut plan = Plan::default();
        let terminal = plan.push(Node::Exit(Rc::new(Exit {
            completion: Completion::Return(Value::int(4)),
            state: State::default(),
            effects: vec![],
        })));
        let element = |n| Value::Record("hash_key".into(), Rc::new(vec![Value::int(n)]));
        let mut state = State::default();
        state.code.push_back(Value::Record("id".into(), Rc::new(vec![Value::int(4)])).into());
        state.code.push_back(element(4).into());
        state.runtime_hashes.insert(1, element(4));
        let resume = plan.push(Node::LoopNext { id: LoopId(4), state: Rc::new(state), effects: vec![] });
        let root = plan.push(Node::Loop { id: LoopId(4), array: element(4), reverse: false, body: resume, next: terminal });
        plan.root = Some(root);
        let function = Function { id: FunctionId(2), plan };
        let mut cache = Cache::default();
        let context = Context { scope: 1, source: [0; 32], options: [0; 32] };
        let facts = Facts::default();
        let source_expressions = function.plan.expressions.clone();
        assert!(cache.publish(function, context.clone(), Dependencies::default(), &facts));
        source_expressions.borrow_mut().nodes.push(crate::expr::Expr::Body);
        let mut installed = Installed { next_loop: 9, ..Default::default() };
        assert!(cache.restore(FunctionId(2), &context, &facts, &mut installed));
        let original = &cache.entries[&FunctionId(2)].function.plan;
        let replayed = &installed.functions[&FunctionId(2)].plan;
        let (Node::Exit(left), Node::Exit(right)) = (original.get(terminal), replayed.get(terminal)) else {
            panic!("expected matching exits");
        };
        assert!(Rc::ptr_eq(left, right));
        assert_eq!(original.loop_ids(), [LoopId(4)]);
        assert_eq!(replayed.loop_ids(), [LoopId(9)]);
        let Node::LoopNext { state: old, .. } = original.get(resume) else { panic!("expected loop state") };
        let Node::LoopNext { state: new, .. } = replayed.get(resume) else { panic!("expected loop state") };
        assert_eq!(old.code[0], new.code[0]);
        assert_eq!(old.code[1].value(), &element(4));
        assert_eq!(new.code[1].value(), &element(9));
        assert_eq!(new.runtime_hashes[&1], element(9));
        assert_eq!(installed.next_loop, 10);
        let observed_loop = replayed.loop_ids()[0].0;
        assert!(replayed.expressions.borrow().nodes.is_empty());
        replayed.expressions.borrow_mut().nodes.push(crate::expr::Expr::Body);
        assert!(cache.restore(FunctionId(2), &context, &facts, &mut installed));
        assert!(installed.functions[&FunctionId(2)].plan.expressions.borrow().nodes.is_empty());
        println!("sealed-observation {}", serde_json::json!({
            "original_loop": original.loop_ids()[0].0, "replayed_loop": observed_loop
        }));
    }
}
