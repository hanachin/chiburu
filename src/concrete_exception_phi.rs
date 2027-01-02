//! Join same-class source exceptions at a shared handler entry.
use crate::{
    control_context, expr::{self, Expr, Expressions, Types}, machine::Machine,
    heap_strings::Modes, runtime_hashes::Action, value::Value,
};
use std::{collections::HashSet, rc::Rc};

pub(crate) fn pending(m: &Machine) -> Option<&Value> {
    m.state.object(&m.stack.last()?.frame).ok()?.ivars.get("pending")
}

pub(crate) fn class(m: &Machine) -> Option<Rc<str>> {
    let Value::Error { class, .. } = pending(m)? else { return None };
    Some(class.clone())
}

pub(crate) fn merge(handler: usize, arrivals: &[&Machine]) -> Option<(Machine, Vec<Action>)> {
    let expressions = &arrivals.first()?.expressions;
    let length = expressions.borrow().nodes.len();
    let result = try_merge(handler, arrivals).filter(|_| private_activations(arrivals));
    if result.is_none() && expressions.borrow().nodes.len() > length {
        expressions.borrow_mut().truncate(length);
    }
    result
}

pub(crate) fn detachable(m: &Machine) -> bool {
    m.stack.last().is_some_and(|frame| frame.closure == Value::Nil && frame.block == Value::Nil)
}

pub(crate) fn detach(handler: usize, arrivals: &[&Machine]) -> Option<(Vec<Machine>, (u32, u32))> {
    let mut machines = Vec::with_capacity(arrivals.len());
    let mut interval = None;
    for m in arrivals {
        let mut next = (*m).clone();
        let error = pending(m)?.clone();
        let frame = next.stack.last_mut()?;
        // No captured Ruby frame may still observe the pending value.
        if !detachable(m) {
            return None;
        }
        let context = control_context::take_handler_error(frame, handler, &error)?;
        if interval.replace(context).is_some_and(|old| old != context) {
            return None;
        }
        next.state = next.state.update(&frame.frame, |frame| {
            frame.ivars.shift_remove("pending");
        }).ok()?;
        crate::handler_flow::trim_dead(&mut next)?;
        machines.push(next);
    }
    // Allocation cursors may differ after removing private frames and
    // exception objects. Keep all surviving identities and compare the
    // full states with a cursor above every predecessor's allocations.
    let cursor = machines.iter().map(|m| m.state.next_id).max()?;
    for machine in &mut machines {
        machine.state.next_id = cursor;
    }
    Some((machines, interval?))
}

// Most arrival groups split before a join is possible. Scan the original
// inputs for escaping frames only once a candidate has passed every other
// check, before committing any of its actions to the plan.
pub(crate) fn private_activations(arrivals: &[&Machine]) -> bool {
    arrivals.iter().all(|m| m.stack.last().is_some_and(|frame|
        frame.record.children.is_empty() || private_activation(m) == Some(true)))
}

// A method with a block literal need not have a live escaping block at
// its rescue entry. Check the projected continuation, ignoring only the
// two self-links installed when the method frame was allocated.
pub(crate) fn private_activation(machine: &Machine) -> Option<bool> {
    let frame = &machine.stack.last()?.frame;
    let mut probe = machine.clone();
    crate::handler_flow::trim_dead(&mut probe)?;
    probe.state = probe.state.update(frame, |object| {
        for key in ["return_home", "backref_owner"] {
            if object.ivars.get(key) == Some(frame) {
                object.ivars.shift_remove(key);
            }
        }
    }).ok()?;
    Some(unobserved(&probe, &HashSet::from([frame.clone()])))
}

fn try_merge(handler: usize, arrivals: &[&Machine]) -> Option<(Machine, Vec<Action>)> {
    let (mut machines, interval) = detach(handler, arrivals)?;
    let errors: Vec<_> = arrivals.iter().map(|m| pending(m).cloned()).collect::<Option<_>>()?;
    let class = class(arrivals[0])?;
    let (first_cause, explicit) = match &errors[0] {
        Value::Error { cause, cause_explicit, .. } => (cause, *cause_explicit),
        _ => return None,
    };
    let rows = errors.iter().map(|error| {
        let Value::Error { class: other, message, backtrace, identity, cause, cause_explicit } = error else {
            return None;
        };
        (other == &class && cause == first_cause && *cause_explicit == explicit)
            .then_some((message.as_ref(), backtrace.as_ref(), identity.as_ref()))
    }).collect::<Option<Vec<_>>>()?;
    let common_message = rows.iter().all(|row| row.0 == rows[0].0);
    let common_trace = rows.iter().enumerate().all(|(i, row)| {
        row.1 == rows[0].1 && match row.1 {
            Value::Local(id) => machines[i].state.heap.get(id) == machines[0].state.heap.get(id),
            _ => true,
        }
    });
    // Joining two virtual backtraces can turn every stack frame into
    // runtime array stores on each predecessor. Leave multi-frame traces
    // virtual if the merge would have to expand them.
    if !common_trace && rows.iter().zip(&machines).any(|(row, m)|
        m.state.object(row.1).is_ok_and(|trace| trace.kind == "Array" && trace.data.len() > 1))
    {
        return None;
    }
    let common_identity = rows.iter().all(|row| row.2 == rows[0].2);
    let shared_identity = !common_identity
        && rows.iter().all(|row| crate::exceptions::native_parts(row.2).is_some());
    if common_message && common_trace && common_identity {
        return None;
    }
    // Intersect branch-only Boolean facts. Other aliases stay part of the
    // exact state comparison.
    let mut common = machines[0].state.clone();
    for next in &machines[1..] {
        crate::handler_flow::common_predicates(&mut common, &next.state);
    }
    for next in &mut machines {
        crate::handler_flow::common_predicates(&mut next.state, &common);
    }

    let mut incoming = Vec::new();
    let mut message_modes = Modes::default();
    let mut message_frozen = None;
    let mut trace_encoding = None;
    for (next, (message, trace, identity)) in machines.iter_mut().zip(rows) {
        let start = next.stack.last()?.entry_expression;
        let mut private = HashSet::new();
        let mut values = Vec::new();
        if !common_message {
            if !fresh_message(next, message, start, identity) {
                return None;
            }
            crate::shared_exceptions::prune_message_aliases(next, message, start);
            private.insert(message.clone());
            let arena = next.expressions.borrow();
            message_modes = message_modes.union(crate::heap_strings::expression_modes(&arena, message, 32));
            // Only a directly recorded freeze can move with a private message.
            let frozen = next.state.frozen_bytes.remove(message).is_some();
            if crate::string_encoding::known_frozen(&arena, message, &next.state)
                || message_frozen.replace(frozen).is_some_and(|old| old != frozen)
            {
                return None;
            }
            values.push(message.clone());
        }
        if !common_trace {
            if *trace == Value::Nil {
                return None;
            }
            private.insert(trace.clone());
            if let Ok(array) = next.state.object(trace) {
                private.extend(array.data.iter().cloned());
            }
            let (value, encoding) = runtime_trace(next, trace, start)?;
            trace_encoding = Some(match trace_encoding {
                Some(old) if old != encoding => None,
                _ => encoding,
            });
            values.push(value);
        }
        if shared_identity {
            values.push(crate::exceptions::native_parts(identity)?.0.clone());
        } else if !common_identity && *identity != Value::Nil {
            private.insert(identity.clone());
            if let Value::Local(id) = identity {
                let object = next.state.object(identity).ok()?;
                if object.kind != "ExceptionIdentity"
                    || object.site.contains_key(crate::exceptions::ITERATOR_FIELDS)
                    || next.state.frozen.contains(id) || next.state.escaped_arrays.contains(id)
                {
                    return None;
                }
                next.state.heap.remove(id);
            } else if !matches!(identity, Value::Record(kind, _) if kind.as_ref() == "host-error") {
                return None;
            }
        }
        if !unobserved(next, &private) {
            return None;
        }
        incoming.push(values);
    }
    let mut merged = machines.remove(0);
    for next in &machines {
        if !merged.join_handler_facts(next)
            || merged.state != next.state
            || merged.stack.last()?.registers != next.stack.last()?.registers
        {
            return None;
        }
        crate::handler_flow::merge_visits(&mut merged, next);
    }

    let mut arena = merged.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    // Reserve the event independently of how many observable fields vary.
    arena.nodes.push(Expr::Clock { event });
    let mut field = 0;
    let mut slot = |types, modes: Option<Modes>, element| {
        let encoding = modes.and_then(|modes| {
            let mut choices = modes.iter();
            choices.next().filter(|_| choices.next().is_none())
        });
        let result = arena.fresh(Expr::HandlerValue { event, field, non_ascii: None, joined_string: false, shared_heap_read: false, encoding, modes, element }, types);
        field += 1;
        result
    };
    let Value::Error { message, backtrace, identity, .. } = &errors[0] else { return None };
    let message = if common_message {
        message.clone()
    } else {
        Box::new(slot(Types::BYTES, Some(message_modes), None))
    };
    if message_frozen == Some(true) {
        merged.state.frozen_bytes.insert(message.as_ref().clone());
    }
    let error = Value::Error {
        class,
        message,
        backtrace: if common_trace { backtrace.clone() } else {
            Box::new(slot(Types::ARRAY, None, Some((Types::BYTES, trace_encoding.flatten()))))
        },
        identity: if common_identity {
            identity.clone()
        } else if shared_identity {
            let private_message = errors.iter().all(|error| matches!(error,
                Value::Error { identity, .. } if crate::exceptions::native_parts(identity)
                    .is_some_and(|(_, private)| private)));
            Box::new(crate::exceptions::native_identity(slot(Types(0), None, None), private_message))
        } else {
            Box::new(Value::Record("handler-error".into(), Rc::new(vec![Value::int(event.into())])))
        },
        cause: first_cause.clone(),
        cause_explicit: explicit,
    };
    drop(arena);
    let frame = merged.stack.last_mut()?;
    merged.state = merged.state.write(&frame.frame, "pending", error.clone()).ok()?;
    control_context::push(frame, interval, error);
    let assignments = incoming.into_iter().map(|values| Action::HandlerValues { event, values }).collect();
    Some((merged, assignments))
}

fn fresh_message(m: &Machine, value: &Value, start: u32, identity: &Value) -> bool {
    if expr::types(value) != Some(Types::BYTES)
        || m.resolve(value) != *value || m.state.escaped_bytes.contains(value)
    {
        return false;
    }
    let arena = m.expressions.borrow();
    if let (Value::Dynamic { id, .. }, Some((Value::Dynamic { id: pointer, .. }, true))) =
        (value, crate::exceptions::native_parts(identity))
    {
        if id.0 >= start && matches!(
            (&arena.nodes[id.0 as usize], &arena.nodes[pointer.0 as usize]),
            (Expr::NativeValue { event, field: 2, .. }, Expr::NativeValue { event: owner, field: 4, .. })
                if event == owner
        ) {
            return true;
        }
    }
    crate::return_region::private_string(&arena, value, start as usize, &[], 0)
}

fn runtime_trace(m: &mut Machine, trace: &Value, start: u32) -> Option<(Value, Option<expr::Encoding>)> {
    let mut arena = m.expressions.borrow_mut();
    let value = match trace {
        Value::Local(id) => {
            let array = m.state.object(trace).ok()?;
            if array.kind != "Array" || array.class != "Array" || !array.ivars.is_empty()
                || !array.site.is_empty() || m.state.frozen.contains(id) || m.state.escaped_arrays.contains(id)
                || array.data.iter().any(|item| m.resolve(item) != *item
                    || !crate::return_region::private_string(&arena, item, start as usize, &[], 0))
            {
                return None;
            }
            let value = arena.fresh(Expr::ArrayLiteral { items: array.data.clone() }, Types::ARRAY);
            m.state.heap.remove(id);
            value
        }
        Value::Dynamic { id, types: Types::ARRAY } if id.0 >= start
            && matches!(arena.nodes.get(id.0 as usize)?, Expr::NativeValue { field: 3, .. }) => trace.clone(),
        _ => return None,
    };
    let (Types::BYTES, encoding) = arena.element(&value)? else { return None };
    Some((value, encoding))
}

pub(crate) fn unobserved(m: &Machine, private: &HashSet<Value>) -> bool {
    unobserved_from(m, private, &[])
}

pub(crate) fn unobserved_from(m: &Machine, private: &HashSet<Value>, roots: &[Value]) -> bool {
    if private.is_empty() {
        return true;
    }
    let arena = m.expressions.borrow();
    let mut seen = HashSet::new();
    // Most joins retire only expression identities. In that case a
    // scalar or local cannot be private, even inside a composite value.
    let dynamic_only = private.iter().all(|v| matches!(v, Value::Dynamic { .. }));
    let mut visit = |v: &Value| !contains(&arena, v, private, &mut seen, dynamic_only);
    if !roots.iter().all(&mut visit) { return false; }
    if !m.state.env.iter().chain(m.state.env_presence.iter()).chain(m.state.aliases.iter())
        .chain(m.state.exception_pointers.iter()).chain(m.state.exception_causes.iter())
        .chain(m.state.assumptions.iter()).all(|(key, value)| visit(key) && visit(value))
    {
        return false;
    }
    m.state.code.iter().all(|instruction| visit(instruction.value()))
        && m.state.heap.values().all(|obj| {
        obj.ivars.values().chain(&obj.data).chain(obj.site.values()).chain(std::iter::once(&obj.default))
            .all(&mut visit) && obj.pairs.iter().all(|(key, value)| visit(key) && visit(value))
    }) && m.state.world_ivars.iter().all(|(key, values)| visit(key) && values.values().all(&mut visit))
        && m.state.frozen_bytes.iter().chain(&m.state.escaped_bytes).chain(&m.state.frozen_arrays)
            .chain(m.state.runtime_arrays.values()).chain(m.state.runtime_hashes.values())
            .chain(m.state.capture_cells.values()).all(&mut visit)
        && m.state.captures.values().all(|id| !private.contains(&Value::Local(*id)))
        && m.stack.iter().all(|frame| {
            visit(&frame.receiver) && visit(&frame.closure) && visit(&frame.block)
                && frame.registers.iter().chain(&frame.args).chain(frame.inherited_exception.iter()).all(&mut visit)
                && frame.keywords.iter().all(|(key, value)| visit(key) && visit(value))
                && control_context::errors(frame).all(&mut visit)
                && frame.continuation_values(&mut visit)
        })
}

fn contains<'a>(
    arena: &'a Expressions, value: &'a Value, private: &HashSet<Value>, seen: &mut HashSet<crate::ids::ExprId>,
    dynamic_only: bool,
) -> bool {
    // Borrow the expression graph and visit the first value directly.
    // Most roots are leaves and need no work-list allocation.
    let mut pending: Vec<&Value> = Vec::new();
    let mut current = Some(value);
    while let Some(value) = current {
        if !dynamic_only && private.contains(value) {
            return true;
        }
        match value {
            Value::Dynamic { id, .. } if seen.insert(*id) => {
                if private.iter().any(|other| matches!(other, Value::Dynamic { id: other, .. } if id == other)) {
                    return true;
                }
                arena.nodes[id.0 as usize].visit_inputs(|input| pending.push(input));
            }
            Value::Record(_, values) | Value::Sequence(values) => pending.extend(values.iter()),
            Value::Block { receiver, incoming, frame, copy, .. } => {
                if !dynamic_only && (private.contains(&Value::Local(*frame))
                    || copy.is_some_and(|id| private.contains(&Value::Local(id)))) {
                    return true;
                }
                pending.push(receiver);
                pending.push(incoming);
            }
            Value::Error { message, backtrace, identity, cause, .. } => {
                pending.extend([message.as_ref(), backtrace.as_ref(), identity.as_ref(), cause.as_ref()]);
            }
            Value::Transfer { value, target, .. } => pending.extend([value.as_ref(), target.as_ref()]),
            Value::Pointer { id, .. } => pending.push(id),
            _ => {}
        }
        current = pending.pop();
    }
    false
}
