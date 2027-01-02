//! Keep correlated native exception values across owned handler edges.
use crate::{
    concrete_exception_phi as concrete, control_context, exception_union::Alternatives,
    expr::{Encoding, Expr, Types}, heap_strings::{self, Modes}, machine::Machine,
    runtime_hashes::Action, value::Value,
};
use std::{collections::{HashMap, HashSet}, rc::Rc};

pub(crate) fn candidate(machine: &Machine) -> bool {
    concrete::pending(machine).is_some_and(native_error)
}

fn native_error(value: &Value) -> bool {
    Alternatives::exception(value).is_some()
        || matches!(value, Value::Error { identity, .. }
            if crate::exceptions::native_parts(identity).is_some())
}

struct Payload {
    message: Value,
    trace: Value,
    pointer: Value,
}

fn source(machine: &Machine, status: Option<&Value>, payload: &Payload) -> Option<()> {
    let arena = machine.expressions.borrow();
    let start = machine.stack.last()?.entry_expression;
    let definition = |value: &Value| {
        let Value::Dynamic { id, .. } = value else { return None };
        (id.0 >= start).then(|| &arena.nodes[id.0 as usize])
    };
    match (definition(&payload.pointer)?, definition(&payload.message)?, definition(&payload.trace)?) {
        (Expr::NativeValue { event, field: 4, .. }, Expr::NativeValue { event: message, field: 2, .. },
            Expr::NativeValue { event: trace, field: 3, .. }) if event == message && event == trace => {
            if status.is_some_and(|status| !matches!(
                definition(status), Some(Expr::NativeValue { event: owner, field: 1, .. }) if owner == event))
            {
                return None;
            }
        }
        (Expr::HandlerValue { event, field, .. }, Expr::HandlerValue { event: message, field: msg, .. },
            Expr::HandlerValue { event: trace, field: back, .. })
            if event == message && event == trace && *field >= 3 && field % 4 == 3
                && *msg == field - 2 && *back == field - 1 =>
        {
            if status.is_some_and(|status| !matches!(
                definition(status), Some(Expr::HandlerValue { event: owner, field: code, .. })
                    if owner == event && *code == field - 3))
            {
                return None;
            }
        }
        _ => return None,
    }
    Some(())
}

#[derive(Default)]
struct Edge {
    values: Vec<Value>,
    sources: HashSet<Value>,
    private: HashSet<Value>,
}

struct Join<'a> {
    arrivals: &'a [&'a Machine],
    edges: Vec<Edge>,
    frozen: Vec<Value>,
    event: u32,
    memo: HashMap<Vec<Value>, Value>,
}

impl Join<'_> {
    fn errors(&mut self, values: &[&Value]) -> Option<Value> {
        let key: Vec<_> = values.iter().map(|value| (*value).clone()).collect();
        if let Some(value) = self.memo.get(&key) {
            return Some(value.clone());
        }
        let base = u8::try_from(self.edges.first()?.values.len()).ok()?;
        let mut classes = Vec::new();
        let mut incoming = Vec::new();
        for ((before, edge), value) in self.arrivals.iter().zip(&mut self.edges).zip(values) {
            let alternatives = Alternatives::exception(value);
            let cases = match &alternatives {
                Some(alternatives) => alternatives.possible(before),
                None => vec![(1, *value)],
            };
            let mut remap = Vec::new();
            let mut fields: Option<Payload> = None;
            let status = alternatives.as_ref().map(|value| value.status);
            if let Some(status) = status {
                edge.private.insert(status.clone());
            }
            for (code, error) in cases {
                let Value::Error { class, message, backtrace, identity, cause, .. } = error else {
                    return None;
                };
                let (pointer, private) = crate::exceptions::native_parts(identity)?;
                if **cause != Value::Nil || !private || before.resolve(message) != **message
                    || before.state.escaped_bytes.contains(message)
                {
                    return None;
                }
                let payload = Payload {
                    message: *message.clone(), trace: *backtrace.clone(), pointer: pointer.clone(),
                };
                source(before, status, &payload)?;
                if fields.as_ref().is_some_and(|prior| prior.trace != payload.trace || prior.pointer != payload.pointer) {
                    return None;
                }
                let arena = before.expressions.borrow();
                let modes = heap_strings::expression_modes(&arena, message, 32);
                let frozen = before.state.frozen_bytes.contains(message);
                if !frozen && crate::string_encoding::known_frozen(&arena, message, &before.state) {
                    return None;
                }
                classes.push((class.clone(), modes, frozen));
                edge.private.extend([payload.message.clone(), payload.trace.clone(), payload.pointer.clone()]);
                fields.get_or_insert(payload);
                remap.push((code, classes.len() as u32));
            }
            let fields = fields?;
            if !edge.sources.insert(fields.pointer.clone()) {
                // Two distinct vectors cannot give the same incoming object independent identities.
                return None;
            }
            incoming.push((status.cloned(), remap, fields));
        }

        let mut arena = self.arrivals[0].expressions.borrow_mut();
        let mut slot = |field, types, encoding, modes, element| {
            arena.fresh(Expr::HandlerValue { event: self.event, field, non_ascii: None, joined_string: false, shared_heap_read: false, encoding, modes, element }, types)
        };
        let status = slot(base, Types::INT, None, None, None);
        let trace = slot(base + 2, Types::ARRAY, None, None, Some((Types::BYTES, Some(Encoding::Utf8))));
        let pointer = slot(base + 3, Types(0), None, None, None);
        let identity = crate::exceptions::native_identity(pointer, true);
        let mut views: Vec<((Modes, bool), Value)> = Vec::new();
        let cases = classes.into_iter().map(|(class, modes, frozen)| {
            let message = if let Some((_, value)) = views.iter().find(|(key, _)| *key == (modes, frozen)) {
                value.clone()
            } else {
                let mut encodings = modes.iter();
                let encoding = encodings.next().filter(|_| encodings.next().is_none());
                let value = slot(base + 1, Types::BYTES, encoding, Some(modes), None);
                if frozen {
                    self.frozen.push(value.clone());
                }
                views.push(((modes, frozen), value.clone()));
                value
            };
            Value::Error {
                class, message: Box::new(message), identity: Box::new(identity.clone()),
                backtrace: Box::new(trace.clone()), cause: Box::new(Value::Nil), cause_explicit: true,
            }
        }).collect();
        let result = Alternatives::errors(status, cases);
        for (edge, (status, mut remap, fields)) in self.edges.iter_mut().zip(incoming) {
            let (_, last) = remap.pop()?;
            let mut result = Value::int(i64::from(last));
            for (before, after) in remap.into_iter().rev() {
                let test = arena.intern(Expr::NativeErrorIn {
                    status: status.clone()?, accepted: vec![before],
                }, Types::BOOL);
                result = arena.select(test, Value::int(i64::from(after)), result).ok()?;
            }
            edge.values.extend([result, fields.message, fields.trace, fields.pointer]);
        }
        self.memo.insert(key, result.clone());
        Some(result)
    }

    fn value(&mut self, values: &[&Value], depth: usize) -> Option<Value> {
        let &first = values.first()?;
        if values.iter().all(|&value| value == first) {
            return Some(first.clone());
        }
        if depth == 0 {
            return None;
        }
        if values.iter().all(|value| native_error(value)) {
            return self.errors(values);
        }
        match first {
            Value::Sequence(items) => {
                let rows: Vec<_> = values.iter().map(|value| match value {
                    Value::Sequence(other) if other.len() == items.len() => Some(other.as_slice()),
                    _ => None,
                }).collect::<Option<_>>()?;
                let items = self.rows(&rows, depth - 1)?;
                Some(Value::Sequence(Rc::new(items)))
            }
            Value::Error { class, message, identity, backtrace, cause: _, cause_explicit } => {
                let causes = values.iter().map(|value| match value {
                    Value::Error { class: c, message: msg, identity: id, backtrace: bt, cause, cause_explicit: explicit }
                        if (c, msg, id, bt, explicit) == (class, message, identity, backtrace, cause_explicit) =>
                            Some(cause.as_ref()),
                    _ => None,
                }).collect::<Option<Vec<_>>>()?;
                Some(Value::Error {
                    class: class.clone(), message: message.clone(), identity: identity.clone(),
                    backtrace: backtrace.clone(), cause: Box::new(self.value(&causes, depth - 1)?),
                    cause_explicit: *cause_explicit,
                })
            }
            _ => None,
        }
    }

    fn rows(&mut self, rows: &[&[Value]], depth: usize) -> Option<Vec<Value>> {
        let size = rows.first()?.len();
        if rows.iter().any(|row| row.len() != size) {
            return None;
        }
        (0..size).map(|index| {
            let values = rows.iter().map(|row| &row[index]).collect::<Vec<_>>();
            self.value(&values, depth)
        }).collect()
    }

    fn contexts(&mut self, machines: &mut [Machine]) -> Option<()> {
        let depth = machines[0].stack.len();
        if machines.iter().any(|machine| machine.stack.len() != depth) {
            return None;
        }
        for level in 0..depth {
            let mut contexts = machines[0].stack[level].exception_contexts.clone();
            if machines.iter().any(|machine| machine.stack[level].exception_contexts.len() != contexts.len()) {
                return None;
            }
            for (index, context) in contexts.iter_mut().enumerate() {
                let values = machines.iter().map(|machine| {
                    let value = &machine.stack[level].exception_contexts[index];
                    (value.interval == context.interval).then_some(&value.error)
                }).collect::<Option<Vec<_>>>()?;
                context.error = self.value(&values, 64)?;
            }
            for machine in &mut *machines {
                machine.stack[level].exception_contexts.clone_from(&contexts);
            }
        }
        Some(())
    }

    fn heap(&mut self, machines: &mut [Machine]) -> Option<()> {
        if machines.iter().skip(1).any(|m| m.state.heap.len() != machines[0].state.heap.len()) {
            return None;
        }
        let mut ids: Vec<_> = machines[0].state.heap.keys().copied().collect();
        ids.sort_unstable();
        for id in ids {
            let rows = machines.iter().map(|m| m.state.heap.get(&id)).collect::<Option<Vec<_>>>()?;
            let first = rows[0];
            if rows.iter().all(|row| *row == first) {
                continue;
            }
            if rows.iter().any(|row| row.class != first.class || row.kind != first.kind
                || row.site != first.site || row.default != first.default
                || row.hash_indexed != first.hash_indexed || row.hash_index != first.hash_index
                || row.ivars.len() != first.ivars.len() || row.pairs.len() != first.pairs.len()
                || row.pairs.iter().zip(&first.pairs).any(|(x, y)| x.0 != y.0))
            {
                return None;
            }
            let mut joined = (**first).clone();
            joined.data = self.rows(&rows.iter().map(|row| row.data.as_slice()).collect::<Vec<_>>(), 64)?;
            for (key, value) in &mut joined.ivars {
                let values = rows.iter().map(|row| row.ivars.get(key)).collect::<Option<Vec<_>>>()?;
                *value = self.value(&values, 64)?;
            }
            for (index, (_, value)) in joined.pairs.iter_mut().enumerate() {
                let values = rows.iter().map(|row| &row.pairs[index].1).collect::<Vec<_>>();
                *value = self.value(&values, 64)?;
            }
            let joined = Rc::new(joined);
            for machine in &mut *machines {
                machine.state.heap.insert(id, joined.clone());
                if let Some(frame) = machine.stack.iter_mut().find(|frame| frame.frame == Value::Local(id)) {
                    frame.registers.clone_from(&joined.data);
                }
            }
        }
        Some(())
    }
}

pub(crate) fn merge(handler: usize, arrivals: &[&Machine]) -> Option<(Machine, Vec<Action>, usize)> {
    let expressions = &arrivals.first()?.expressions;
    if arrivals.len() < 2 { return None; }
    let start = expressions.borrow().nodes.len();
    let result = merge_inner(handler, arrivals, start as u32)
        .filter(|_| concrete::private_activations(arrivals));
    if result.is_none() && expressions.borrow().nodes.len() > start {
        expressions.borrow_mut().truncate(start);
    }
    result
}

fn merge_inner(handler: usize, arrivals: &[&Machine], event: u32) -> Option<(Machine, Vec<Action>, usize)> {
    let (mut machines, interval) = concrete::detach(handler, arrivals)?;
    let errors = arrivals.iter().map(|m| concrete::pending(m)).collect::<Option<Vec<_>>>()?;
    arrivals[0].expressions.borrow_mut().nodes.push(Expr::Clock { event });
    let mut join = Join {
        arrivals, edges: (0..arrivals.len()).map(|_| Edge::default()).collect(),
        frozen: Vec::new(), event, memo: HashMap::new(),
    };
    let pending = join.value(&errors, 64)?;
    join.heap(&mut machines)?;
    join.contexts(&mut machines)?;
    if join.memo.is_empty() {
        return None;
    }
    for (machine, edge) in machines.iter_mut().zip(&mut join.edges) {
        let arena = machine.expressions.borrow();
        let consumed: Vec<_> = machine.state.assumptions.keys().filter(|test| {
            matches!(test, Value::Dynamic { id, .. }
                if matches!(&arena.nodes[id.0 as usize], Expr::NativeErrorIn { status, .. } if edge.private.contains(status)))
        }).cloned().collect();
        drop(arena);
        for test in consumed {
            let truth = machine.state.assumptions.remove(&test);
            if machine.state.aliases.get(&test) == truth.as_ref() {
                machine.state.aliases.remove(&test);
            }
            edge.private.insert(test);
        }
        machine.state.frozen_bytes.retain(|value| !edge.private.contains(value));
        if !concrete::unobserved(machine, &edge.private) {
            return None;
        }
    }
    let mut facts = machines.first()?.state.clone();
    for machine in &machines[1..] {
        crate::handler_flow::common_predicates(&mut facts, &machine.state);
    }
    for machine in &mut machines {
        crate::handler_flow::common_predicates(&mut machine.state, &facts);
    }
    let mut shared = machines.remove(0);
    for other in machines {
        if !shared.join_handler_facts(&other) || shared.state != other.state
            || shared.stack.last()?.registers != other.stack.last()?.registers
        {
            return None;
        }
        crate::handler_flow::merge_visits(&mut shared, &other);
    }
    shared.state.frozen_bytes.extend(join.frozen);
    let frame = shared.stack.last_mut()?;
    shared.state = shared.state.write(&frame.frame, "pending", pending.clone()).ok()?;
    control_context::push(frame, interval, pending);
    let actions = join.edges.into_iter().map(|edge| Action::HandlerValues { event, values: edge.values }).collect();
    Some((shared, actions, join.memo.len()))
}
