//! Shared exception headers and the cause visible at an individual read.
use crate::{
    builtins::Failure,
    exception_union::Alternatives,
    expr::{Expr, Types},
    machine::{Completion, Machine, Step},
    runtime_hashes::Action,
    value::Value,
};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct CauseWrite {
    argument: usize,
    depth: usize,
    shape: Box<crate::native_arguments::Shape>,
}

impl CauseWrite {
    pub(crate) fn observe(
        arena: &crate::expr::Expressions, state: &crate::state::State, arguments: &[Value],
    ) -> Result<Vec<Self>, Failure> {
        let mut seen = std::collections::HashSet::new();
        let mut writes = Vec::new();
        if state.exception_causes.is_empty() {
            return Ok(writes);
        }
        for (argument, root) in arguments.iter().enumerate() {
            let mut value = root;
            let mut depth = 0;
            while let Some(pointer) = argument_pointer(value) {
                if let Some(cause) = state.exception_causes.get(pointer).filter(|_| seen.insert(pointer)) {
                    let shape = crate::native_arguments::describe_cause(arena, state, cause, 0)?
                        .ok_or("native exception cause write lost its value")?;
                    if shape.depends_on_caller() {
                        return Err("native cause write depends on caller's exception".into());
                    }
                    writes.push(Self { argument, depth, shape });
                }
                let Value::Error { cause, .. } = value else { break };
                value = cause;
                depth += 1;
            }
        }
        Ok(writes)
    }

    pub(crate) fn bind(
        &self, m: &Machine, arguments: &[Value], source: &[Value], has_receiver: bool,
    ) -> Result<(Value, Value), Failure> {
        let mut error = source[self.argument].clone();
        let mut target = arguments[self.argument + usize::from(has_receiver)].clone();
        for _ in 0..self.depth {
            let Value::Error { cause: original, .. } = &error else {
                return Err("native cause write needs a concrete exception chain".into());
            };
            error = cause(m, &error, original);
            target = identity(m, &error).and_then(|identity| pointer(m, identity))
                .ok_or("native cause write needs a shared nested exception")?;
        }
        let identity = identity(m, &error).ok_or("native cause write argument identity")?;
        check_write_target(m, &error, identity)?;
        let mut arena = m.expressions.borrow_mut();
        let cause = field(&mut arena, target.clone(), 4, Types(0));
        Ok((target, self.shape.view(&mut arena, cause)))
    }
}

pub(crate) fn argument_pointer(value: &Value) -> Option<&Value> {
    let value = Alternatives::exception(value).and_then(|union| union.first()).unwrap_or(value);
    let Value::Error { identity, .. } = value else { return None };
    crate::exceptions::native_parts(identity).map(|(pointer, _)| pointer)
}

#[chiburu_wasm_templates::lower]
pub(crate) fn reraise_wat() -> crate::wasm_commands::Code { r#"
 (func $exception_set_cause (param $target i32) (param $cause i32)
  (local $at i32)
  (if (i32.load offset=12 (local.get $target)) (then (return)))
  (local.set $at (local.get $cause))
  (block $done (loop $ancestors
   (br_if $done (i32.eqz (local.get $at)))
   (if (i32.eq (local.get $at) (local.get $target)) (then (return)))
   (local.set $at (i32.load offset=12 (local.get $at)))
   (br $ancestors)))
  (i32.store offset=12 (local.get $target) (local.get $cause)))
"# }

pub(crate) fn identity<'a>(m: &Machine, value: &'a Value) -> Option<&'a Value> {
    let value = if let Some(alternatives) = Alternatives::exception(value) {
        alternatives.possible(m).first()?.1
    } else {
        value
    };
    match value {
        Value::Error { identity, .. } if **identity != Value::Nil => Some(identity),
        _ => None,
    }
}

pub(crate) fn pointer(m: &Machine, identity: &Value) -> Option<Value> {
    crate::exceptions::native_parts(identity).map(|(value, _)| value.clone())
        .or_else(|| m.state.exception_pointers.get(identity).cloned())
}

pub(crate) fn cause(m: &Machine, receiver: &Value, original: &Value) -> Value {
    identity(m, receiver).and_then(|identity| {
        pointer(m, identity).and_then(|key| m.state.exception_causes.get(&key))
            .or_else(|| m.state.exception_causes.get(identity))
    }).cloned().unwrap_or_else(|| original.clone())
}

// Choose the status before lowering a nested cause chain to typed fields.
pub(crate) fn nested_case(m: &Machine, root: &Value) -> Option<Value> {
    let mut pending = vec![(root.clone(), true)];
    let mut seen = std::collections::HashSet::new();
    while let Some((value, root)) = pending.pop() {
        if !seen.insert((value.clone(), root)) {
            continue;
        }
        if let Some(alternatives) = Alternatives::exception(&value) {
            let possible = alternatives.possible(m);
            if !root && possible.len() > 1 {
                return Some(alternatives.test(m, vec![possible[0].0]));
            }
            pending.extend(possible.into_iter().rev().map(|(_, value)| (value.clone(), root)));
        } else if let Value::Error { cause: original, .. } = &value {
            let next = cause(m, &value, original);
            if next != Value::Nil {
                pending.push((next, false));
            }
        }
    }
    None
}

pub(crate) fn reraise(m: &mut Machine, error: &Value, new_cause: Value) -> Result<Step, Failure> {
    let raise = || Step::Complete(Completion::Raise(error.clone()));
    if new_cause == Value::Nil || &new_cause == error {
        return Ok(raise());
    }
    let Some(key) = identity(m, error).cloned() else {
        return Err("re-raise needs a represented exception identity".into());
    };
    let original = match error {
        Value::Error { cause, .. } => cause.as_ref().clone(),
        _ => {
            let alternatives = Alternatives::exception(error).ok_or("exception cause")?;
            let possible = alternatives.possible(m);
            let mut causes = possible.iter().filter_map(|(_, value)| {
                if let Value::Error { cause, .. } = value { Some(cause.as_ref()) } else { None }
            });
            let first = causes.next().ok_or("exception cause alternatives")?;
            if causes.any(|cause| cause != first) {
                return Ok(alternatives.refine(m, vec![possible[0].0]));
            }
            first.clone()
        }
    };
    if cause(m, error, &original) != Value::Nil {
        return Ok(raise());
    }
    let mut at = new_cause.clone();
    let mut seen = std::collections::HashSet::new();
    while at != Value::Nil {
        if !seen.insert(at.clone()) {
            return Ok(raise());
        }
        if let Some(test) = crate::exceptions::same(m, error, &at) {
            match m.resolve(&test) {
                Value::Bool(true) => return Ok(raise()),
                Value::Bool(false) => {}
                value => return Ok(Step::Refine { value, nil_test: false }),
            }
        }
        let original = match &at {
            Value::Error { cause, .. } => cause.as_ref().clone(),
            _ => {
                let alternatives = Alternatives::exception(&at).ok_or("exception cause identity")?;
                let possible = alternatives.possible(m);
                let (code, first) = *possible.first().ok_or("exception cause alternatives")?;
                let Value::Error { cause, .. } = first else { unreachable!() };
                if possible.iter().any(|(_, value)| !matches!(value, Value::Error { cause: other, .. } if other == cause)) {
                    return Ok(alternatives.refine(m, vec![code]));
                }
                cause.as_ref().clone()
            }
        };
        at = cause(m, &at, &original);
    }
    check_write_target(m, error, &key)?;
    let new_cause = if let Some(alternatives) = Alternatives::exception(&new_cause) {
        let possible = alternatives.possible(m);
        let (code, cause) = *possible.first().ok_or("empty exception cause alternatives")?;
        if possible.len() > 1 {
            return Ok(alternatives.refine(m, vec![code]));
        }
        cause.clone()
    } else {
        new_cause
    };
    let action = if let Some(target) = pointer(m, &key) {
        let mut allocations = Vec::new();
        let value = crate::native_arguments::prepare_cause(m, &new_cause, &mut allocations, 0)?.pointer;
        Some(Action::ExceptionCause { target, value, allocations })
    } else {
        None
    };
    let key = pointer(m, &key).unwrap_or(key);
    m.state.exception_causes.insert(key, new_cause);
    Ok(action.map_or_else(raise, |action| Step::IteratorHashRaise(action, error.clone())))
}

// Separate exception allocations cannot alias, even after they are passed
// through recursive calls. Distinct formal parameters alone are insufficient.
pub(crate) fn distinct(m: &Machine, left: &Value, right: &Value) -> bool {
    if left == right {
        return false;
    }
    let arena = m.expressions.borrow();
    let node = |value: &Value| match value {
        Value::Dynamic { id, .. } => arena.nodes.get(id.0 as usize),
        _ => None,
    };
    match (node(left), node(right)) {
        (Some(Expr::CollectionSlot { .. }), Some(Expr::CollectionSlot { .. } | Expr::Parameter { .. }))
        | (Some(Expr::Parameter { .. }), Some(Expr::CollectionSlot { .. })) => true,
        (Some(Expr::Parameter { .. }), Some(Expr::Parameter { .. })) => m.native_frame.as_ref()
            .is_some_and(|frame| frame.distinct_exception_roots
                && [left, right].iter().all(|pointer| frame.arguments.iter()
                    .any(|argument| argument_pointer(argument) == Some(*pointer)))),
        _ => false,
    }
}

fn check_write_target(m: &Machine, error: &Value, identity: &Value) -> Result<(), Failure> {
    let Some(frame) = &m.native_frame else { return Ok(()) };
    let target = pointer(m, identity);
    let target = target.as_ref();
    for argument in &frame.arguments {
        let variants = Alternatives::exception(argument)
            .map(|union| union.possible(m).into_iter().map(|(_, error)| error).collect())
            .unwrap_or_else(|| vec![argument]);
        for mut borrowed in variants {
            let root = argument_pointer(borrowed);
            let mut chain = Vec::new();
            while let Value::Error { cause, .. } = borrowed {
                chain.push(borrowed);
                borrowed = cause;
            }
            // A cause chain cannot contain the same exception twice.
            let covered_chain = target.is_some() && (target == root
                || Alternatives::exception(argument).is_none()
                    && chain.iter().any(|value| argument_pointer(value) == target));
            if covered_chain {
                continue;
            }
            // A hidden ancestor could alias the write target. Retry with
            // the full chain before proving this write independent.
            if crate::native_arguments::caller_cause(borrowed) {
                return Err("exception write needs the caller's cause chain".into());
            }
            for borrowed in chain {
                let known_distinct = target.zip(argument_pointer(borrowed))
                    .is_some_and(|(target, other)| distinct(m, target, other))
                    || (Alternatives::exception(error).is_none() && error.class() != borrowed.class());
                if !known_distinct && crate::exceptions::same(m, borrowed, error)
                    .is_some_and(|test| m.resolve(&test) != Value::Bool(false))
                {
                    return Err("native exception cause write needs proven exception identities".into());
                }
            }
        }
    }
    Ok(())
}

// A branch can leave an older name for a fresh message. The shared
// header is carried on the incoming edge; only the unused name is discarded.
pub(crate) fn prune_message_aliases(m: &mut Machine, message: &Value, entry: u32) {
    let candidates: Vec<_> = {
        let arena = m.expressions.borrow();
        m.state.aliases.keys().filter(|value| {
            matches!(value, Value::Dynamic { id, .. } if id.0 >= entry)
                && crate::return_region::private_string(&arena, value, entry as usize, &[], 0)
                && m.resolve(value) == *message
        }).cloned().collect()
    };
    for alias in candidates {
        let Some(value) = m.state.aliases.remove(&alias) else { continue };
        if !crate::concrete_exception_phi::unobserved(m, &std::collections::HashSet::from([alias.clone()])) {
            m.state.aliases.insert(alias, value);
        }
    }
}

pub(crate) fn field(arena: &mut crate::expr::Expressions, pointer: Value, field: u8, types: Types) -> Value {
    arena.fresh(Expr::NativeErrorField { pointer, field, encoding: None, frozen: false }, types)
}
