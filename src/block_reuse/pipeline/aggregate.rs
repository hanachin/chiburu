//! Scalar replacement for a stable object layout. The first callback
//! receives the actual seed, which may also be reachable through a closure.
use super::*;
use crate::state::State;

fn plain(m: &Machine, value: &Value) -> Option<()> {
    let obj = m.state.object(value).ok()?;
    (obj.kind == "Instance" && obj.site.is_empty() && obj.default == Value::Nil
        && obj.data.is_empty() && obj.pairs.is_empty() && !m.state.frozen.contains(&value.local().ok()?))
        .then_some(())
}

fn guarded(m: &Machine, predicates: &[(Value, bool)], previous: Value, mut next: Value) -> Option<Value> {
    for (test, reject) in predicates.iter().rev() {
        let (yes, no) = if *reject { (previous.clone(), next) } else { (next, previous.clone()) };
        next = m.expressions.borrow_mut().select(test.clone(), yes, no).ok()?;
    }
    Some(next)
}

impl Pipeline {
    pub(super) fn aggregate(&self, m: &mut Machine, array: &Value, seed: &Value, block: &Value,
        visits: &mut u64) -> Option<(Value, Option<Action>, Option<Value>)>
    {
        let outer = m.state.clone();
        plain(m, seed)?;
        let obj = outer.object(seed).ok()?;
        let (array, parameter, item, observed) = if matches!(array, Value::Record(..)) {
            arrays::objects::fold_input(m, array)?
        } else {
            let (ty, encoding, valid) = Self::runtime_input(m, array)?;
            let (parameter, item) = arrays::formal(m, ty, encoding, valid);
            (array.clone(), parameter, item, vec![])
        };
        let entry = m.state.clone();
        let Some((item, predicates)) = self.map_item(m, item, Some(parameter), visits)? else {
            m.state = outer;
            return Some((seed.clone(), None, None));
        };
        let mapped = m.state.clone();
        let mut formals = obj.ivars.clone();
        let mut slots = vec![];
        for value in formals.values_mut() {
            let ty = expr::types(value)?;
            if !matches!(ty, Types::INT | Types::BOOL | Types::BYTES) { return None; }
            // A later iteration can replace a String with one of another encoding.
            let (slot, input) = arrays::formal(m, ty, None, false);
            *value = input;
            slots.push(slot);
        }
        // Analyze the ordinary row and each previously exposed row under
        // the same accumulator binding. All cases must agree on identity
        // and shape. Only the scalar field values may differ.
        let mut transition = |m: &mut Machine, input: &Value, caller: &State, state: &State, update: bool| {
            let mut invoke = |m: &mut Machine, value: &Value| {
                m.state = state.clone();
                let args = [input.clone(), value.clone()];
                let result = if update {
                    arrays::accumulator_callback(m, caller, block, &args, parameter, visits)?
                } else {
                    arrays::total_callback(m, caller, block, &args, Some(parameter), visits)?
                };
                let same = result == *seed;
                if !(same && update) && result.local().ok()? < entry.next_id { return None; }
                plain(m, &result)?;
                let out = m.state.object(&result).ok()?;
                if out.class != obj.class || !out.ivars.keys().eq(obj.ivars.keys()) { return None; }
                Some((same, out.ivars.clone()))
            };
            let (same, mut fields) = invoke(m, &item)?;
            for (test, value) in &observed {
                let (alias, other) = invoke(m, value)?;
                if alias != same { return None; }
                let mut arena = m.expressions.borrow_mut();
                for (field, next) in fields.values_mut().zip(other.into_values()) {
                    *field = arena.select(test.clone(), next, field.clone()).ok()?;
                }
            }
            Some((same, fields))
        };
        let bind = |o: &mut crate::state::Instance| o.ivars = formals.clone();
        let caller = entry.update(seed, bind).ok()?;
        let state = mapped.update(seed, bind).ok()?;
        let (same, first_fields) = transition(m, seed, &caller, &state, true)?;
        let mut seen = None;
        let mut first_step = None;
        let later = if same {
            None
        } else {
            // Captured references still point to the seed after a fresh
            // accumulator has been returned.
            let (wrapper, state) = mapped.allocate(&obj.class, "Instance", formals.clone(), vec![]);
            let (_, step) = transition(m, &wrapper, &entry, &state, false)?;
            seen = Some(arrays::formal(m, Types::BOOL, None, false));
            if step != first_fields {
                // If aliases distinguish the first call, bound subsequent
                // iterations from the seed and that call's actual result.
                first_step = Some(transition(m, seed, &entry, &mapped, false)?.1);
            }
            Some(step)
        };
        m.state = outer.clone();
        let mut fields = vec![];
        let mut bounds = vec![];
        for ((name, initial), slot) in obj.ivars.iter().zip(slots) {
            let previous = formals.get(name)?.clone();
            let mut body = later.as_ref().unwrap_or(&first_fields).get(name)?.clone();
            let ty = expr::types(initial)?;
            let compatible = |value: &Value| expr::types(value) == Some(ty);
            if !compatible(&body) { return None; }
            let mut start = initial.clone();
            let mut first_value = None;
            if let (Some((_, flag)), Some(first)) = (&seen, &first_step) {
                let value = first.get(name)?.clone();
                if !compatible(&value) { return None; }
                start = m.expressions.borrow_mut().select(flag.clone(), value.clone(), start).ok()?;
                first_value = Some((flag.clone(), value));
            }
            let bound = if ty == Types::INT {
                let mut arena = m.expressions.borrow_mut();
                if let Some((update, bound)) = arena.bounded_fold(&start, slot, &body) {
                    body = update;
                    Some(bound)
                } else {
                    // A replacement such as last_width = item.bytesize does
                    // not accumulate. Its range and the seed suffice.
                    let (a, b) = arena.integer_interval(&start, 64)?;
                    let (c, d) = arena.integer_interval(&body, 64)?;
                    let (low, high) = (a.min(c), b.max(d));
                    if low < MINIMUM || high > MAXIMUM { return None; }
                    Some(PureOp::BoundedInteger { low: low as i64, high: high as i64 })
                }
            } else { None };
            if let Some((flag, first)) = first_value {
                body = m.expressions.borrow_mut().select(flag, body, first).ok()?;
            }
            body = guarded(m, &predicates, previous, body)?;
            bounds.push(bound);
            fields.push((slot, initial.clone(), body));
        }
        if let Some((slot, flag)) = &seen {
            let next = guarded(m, &predicates, flag.clone(), Value::Bool(true))?;
            fields.push((*slot, Value::Bool(false), next));
        }
        let fold = m.expressions.borrow_mut().fresh(Expr::FoldFields {
            array, parameter, fields,
        }, Types::ARRAY);
        let (saved, action) = crate::predicate_values::snapshot(m, fold).ok()?;
        let at = |i: usize, ty| m.expressions.borrow_mut().apply(PureOp::ArrayAt,
            vec![saved.clone(), Value::int(i as i64)], ty);
        let mut result = obj.ivars.clone();
        for (i, (value, bound)) in result.values_mut().zip(bounds).enumerate() {
            let ty = expr::types(value)?;
            *value = at(i, ty);
            if let Some(bound) = bound {
                *value = m.expressions.borrow_mut().apply(bound, vec![value.clone()], ty);
            }
        }
        if seen.is_some() {
            let test = at(result.len(), Types::BOOL);
            let (value, state) = outer.allocate(&obj.class, "Instance", result, vec![]);
            m.state = state;
            Some((value, Some(action), Some(test)))
        } else {
            m.state = outer.update(seed, |o| o.ivars = result).ok()?;
            Some((seed.clone(), Some(action), None))
        }
    }
}
