//! Preserve class and Boolean facts common to the feasible arms of a selection.
use crate::{
    expr::{self, Expr, Expressions, PureOp, Types, CLASS_DOMAINS},
    machine::Machine,
    value::Value,
};

#[derive(Default)]
struct Facts {
    booleans: Vec<(Value, bool)>,
    classes: Vec<(Value, Types)>,
}

impl Facts {
    fn and(mut self, other: Self) -> Option<Self> {
        for (value, truth) in other.booleans {
            if let Some((_, old)) = self.booleans.iter().find(|(key, _)| *key == value) {
                if *old != truth {
                    return None;
                }
            } else {
                self.booleans.push((value, truth));
            }
        }
        for (value, domain) in other.classes {
            if let Some((_, old)) = self.classes.iter_mut().find(|(key, _)| *key == value) {
                *old = Types(old.0 & domain.0);
                if *old == Types(0) {
                    return None;
                }
            } else {
                self.classes.push((value, domain));
            }
        }
        Some(self)
    }

    fn either(mut self, other: Self) -> Self {
        self.booleans.retain(|pair| other.booleans.contains(pair));
        self.classes.retain_mut(|(value, domain)| {
            let Some((_, other)) = other.classes.iter().find(|(key, _)| key == value) else {
                return false;
            };
            *domain = domain.union(*other);
            true
        });
        self
    }
}

fn selected_types(
    m: &Machine, arena: &Expressions, value: &Value, depth: usize,
) -> Option<Types> {
    let value = m.resolve(value);
    let types = expr::types(&value)?;
    if depth == 0 || types.0.count_ones() < 2 {
        return Some(types);
    }
    let Value::Dynamic { id, .. } = value else { return Some(types) };
    let Expr::Select { test, yes, no } = &arena.nodes[id.0 as usize] else {
        return Some(types);
    };
    let selected = match m.resolve(test).truth_known() {
        Some(true) => selected_types(m, arena, yes, depth - 1)?,
        Some(false) => selected_types(m, arena, no, depth - 1)?,
        None => return Some(types),
    };
    Some(Types(types.0 & selected.0))
}

fn class_facts(
    m: &Machine, arena: &Expressions, value: &Value, mask: u16, fuel: &mut usize,
) -> Option<Facts> {
    let value = m.resolve(value);
    let Some(types) = expr::types(&value) else { return Some(Facts::default()) };
    let possible = CLASS_DOMAINS.iter()
        .filter(|(domain, tag, _)| types.contains(*domain) && mask & tag != 0)
        .fold(Types(0), |all, (domain, _, _)| all.union(*domain));
    if possible == Types(0) {
        return None;
    }
    let current = Facts { classes: vec![(value.clone(), possible)], ..Facts::default() };
    let Value::Dynamic { id, .. } = value else { return Some(current) };
    let Expr::Select { test: guard, yes, no } = &arena.nodes[id.0 as usize] else {
        return Some(current);
    };
    if *fuel == 0 {
        return Some(current);
    }
    *fuel -= 1;
    let mut arm = |value, direction| {
        let guard_facts = collect(m, arena, guard, direction, fuel)?;
        guard_facts.and(class_facts(m, arena, value, mask, fuel)?)
    };
    let paths = match (arm(yes, true), arm(no, false)) {
        (Some(left), Some(right)) => left.either(right),
        (Some(facts), None) | (None, Some(facts)) => facts,
        (None, None) => return None,
    };
    current.and(paths)
}

fn collect(
    m: &Machine, arena: &Expressions, test: &Value, truth: bool, fuel: &mut usize,
) -> Option<Facts> {
    if *fuel == 0 {
        return Some(Facts::default());
    }
    *fuel -= 1;
    if let Value::Bool(value) = m.resolve(test) {
        return (value == truth).then(Facts::default);
    }
    let Value::Dynamic { id, types } = test else {
        return Some(Facts::default());
    };
    let mut result = match &arena.nodes[id.0 as usize] {
        Expr::Select { test: guard, yes, no } => {
            let mut arm = |value, direction| {
                let guard_facts = collect(m, arena, guard, direction, fuel)?;
                guard_facts.and(collect(m, arena, value, truth, fuel)?)
            };
            match (arm(yes, true), arm(no, false)) {
                (Some(left), Some(right)) => left.either(right),
                (Some(facts), None) | (None, Some(facts)) => facts,
                (None, None) => return None,
            }
        }
        Expr::TypeTest { value, accepted } => {
            class_facts(m, arena, value, if truth { *accepted } else { !*accepted }, fuel)?
        }
        Expr::Apply { op: PureOp::IsNil, args } => {
            let nil = CLASS_DOMAINS.iter().find(|(types, _, _)| *types == Types::NIL)?.1;
            class_facts(m, arena, &args[0], if truth { nil } else { !nil }, fuel)?
        }
        Expr::Apply { op: PureOp::Not, args } => collect(m, arena, &args[0], !truth, fuel)?,
        _ => Facts::default(),
    };
    if *types == Types::BOOL {
        result.booleans.push((test.clone(), truth));
    }
    Some(result)
}

pub(crate) fn refine(m: &mut Machine, test: &Value, truth: bool) {
    let facts = {
        let arena = m.expressions.borrow();
        let mut value = test;
        let mut depth = 0;
        loop {
            depth += 1;
            if depth > 8 {
                return;
            }
            let Value::Dynamic { id, .. } = value else { return };
            match &arena.nodes[id.0 as usize] {
                Expr::Select { .. } | Expr::Apply { op: PureOp::IsNil, .. } => break,
                Expr::Apply { op: PureOp::Not, args } => value = &args[0],
                Expr::TypeTest { value: input, .. } if matches!(input, Value::Dynamic { id, .. }
                    if matches!(arena.nodes[id.0 as usize], Expr::Select { .. })) => break,
                _ => return,
            }
        }
        collect(m, &arena, test, truth, &mut 32)
    };
    let Some(facts) = facts else { return };
    for (value, truth) in facts.booleans {
        m.state.assume(value, truth);
    }
    for (value, selected) in facts.classes {
        narrow(m, value, selected);
    }
    let selections: Vec<_> = {
        let arena = m.expressions.borrow();
        m.stack.last().into_iter().flat_map(|frame| &frame.registers)
            .filter_map(|value| {
                let value = m.resolve(value);
                let Value::Dynamic { id, types } = value else { return None };
                if types.0.count_ones() < 2 || !matches!(arena.nodes[id.0 as usize], Expr::Select { .. }) {
                    return None;
                }
                let selected = selected_types(m, &arena, &value, 8)?;
                (selected != Types(0) && selected != types).then_some((value, selected))
            })
            .collect()
    };
    for (value, selected) in selections {
        narrow(m, value, selected);
    }
}

fn narrow(m: &mut Machine, value: Value, selected: Types) {
    if let Value::Dynamic { id, types } = value {
        if selected != types {
            m.state.aliases.insert(value, Value::Dynamic { id, types: selected });
        }
    }
}
