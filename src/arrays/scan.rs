//! Summarize a private fixed-length each_index as one state transition.
//! Only the current slot can be written. The loop sees a prefix of
//! updates, the current cell and a suffix of the original input.
use super::*;
use super::objects::{Layout, positions};
use std::rc::Rc;

pub(crate) const KIND: &str = "scan_positions";
const CELL: &str = "value";

pub(super) struct Output {
    cell: Value,
    cache: Value,
    field: String,
    capture: Option<CaptureSlot>,
}

impl Output {
    // Remove exactly the writes represented by the scan. The ordinary
    // callback check still rejects every other observable change.
    pub(super) fn extract(&self, entry: &State, exit: &mut State) -> R<(Value, Option<Value>)> {
        let read = |state: &State| -> R<Value> {
            Ok(state.object(&self.cell)?.ivars.get(&self.field).ok_or("missing scan field")?.clone())
        };
        // Only discard the temporary identities after checking that every
        // non-current row still contains its original field.
        if self.cache != Value::Nil {
            let cache = exit.object(&self.cache)?;
            for ((_, row), item) in cache.pairs.iter().zip(&cache.data) {
                let mut expected = entry.object(&self.cell)?.clone();
                expected.ivars.insert(self.field.clone(), item.clone());
                let id = row.local()?;
                if id < entry.next_id || exit.object(row)? != &expected || exit.frozen.contains(&id) {
                    return Err("runtime iterator writes caller state (non-current row)".into());
                }
            }
            exit.heap.insert(self.cache.local()?, entry.object_ref(&self.cache)?.clone());
        }
        let value = read(exit)?;
        *exit = exit.write(&self.cell, &self.field, read(entry)?)?;
        let mut captured = None;
        if let Some(slot) = self.capture {
            captured = Some(slot.read(exit)?);
            slot.write(exit, slot.read(entry)?)?;
        }
        Ok((value, captured))
    }
}

// The map projection was checked by projection(). Rebind its one input
// to another slot of the same immutable source, preserving integer bounds.
fn project(arena: &mut expr::Expressions, template: &Value, parameter: ExprId, item: &Value) -> R<Value> {
    let Value::Dynamic { id, types } = template else { return Ok(template.clone()) };
    if *id == parameter { return Ok(item.clone()); }
    let Expr::Apply { op, args } = arena.nodes[id.0 as usize].clone() else {
        return Err("unknown scan projection".into());
    };
    let inputs = args.iter().map(|v| project(arena, v, parameter, item)).collect::<R<_>>()?;
    Ok(arena.apply(op, inputs, *types))
}

fn compare(m: &Machine, op: PureOp, a: &Value, b: &Value) -> Value {
    operation(m, op, vec![a.clone(), b.clone()], Types::BOOL)
}

// Only one side can be missing for an offset from the cursor. Reuse
// guards on either the actual subscript or the iteration counter.
fn present(m: &Machine, array: &Value, cursor: &Value, index: &Value, delta: Option<i128>) -> Value {
    if let Some(missing) = positions::out_of_bounds(m, array, index) {
        return Value::Bool(!missing);
    }
    let n = operation(m, PureOp::ByteSize, vec![array.clone()], Types::INT);
    if let Some(d) = delta {
        if !(-2 * crate::integer_limits::MEMORY_LIMIT..crate::integer_limits::MEMORY_LIMIT).contains(&d) {
            return Value::Bool(false);
        }
        if d >= 0 {
            return compare(m, PureOp::Less, index, &n);
        }
        let k = -d as i64;
        for (op, bound, positive) in [(PureOp::GreaterEqual, k, true), (PureOp::Greater, k - 1, true),
            (PureOp::Less, k, false), (PureOp::LessEqual, k - 1, false)]
        {
            let check = compare(m, op, cursor, &Value::int(bound));
            if crate::branch_facts::known(m, &check) == Some(positive) {
                return Value::Bool(true);
            }
        }
        let limit = operation(m, PureOp::Subtract, vec![Value::int(0), n], Types::INT);
        return compare(m, PureOp::GreaterEqual, index, &limit);
    }
    // The source has no nil elements, and has exactly the scan's length.
    let ty = m.expressions.borrow().element(array).expect("known scan input").0;
    let value = operation(m, PureOp::ArrayAt, vec![array.clone(), index.clone()], ty.union(Types::NIL));
    let missing = operation(m, PureOp::IsNil, vec![value], Types::BOOL);
    operation(m, PureOp::Not, vec![missing], Types::BOOL)
}

fn neighbor(m: &Machine, array: &Value, cursor: &Value, index: &Value, delta: Option<i128>,
    history: &Value, template: &Value, assume_tag: bool) -> R<Value>
{
    let Value::Dynamic { id, .. } = cursor else { unreachable!() };
    let mut arena = m.expressions.borrow_mut();
    let Expr::IterationIndex { parameter, .. } = arena.nodes[id.0 as usize] else { unreachable!() };
    let (ty, enc) = arena.element(array).ok_or("missing source column")?;
    let mut input = arena.apply(PureOp::ArrayAt, vec![array.clone(), index.clone()], ty);
    if let Some(mode) = enc { input = arena.encoded(input, mode, ty); }
    let original = project(&mut arena, template, parameter, &input)?;
    drop(arena);
    // A lower bound on index - cursor also bounds the amount
    // of history needed for a request-dependent subscript.
    let minimum = delta.or_else(|| {
        let arena = m.expressions.borrow();
        let Value::Dynamic { id, .. } = index else { return None };
        let Expr::Apply { op, args } = &arena.nodes[id.0 as usize] else { return None };
        if args.first()? != cursor { return None; }
        let (lo, hi) = arena.integer_interval(args.get(1)?, 64)?;
        match op {
            PureOp::Add => Some(lo),
            PureOp::Subtract => hi.checked_neg(),
            _ => None,
        }
    });
    if minimum.is_some_and(|d| d >= 0) { return Ok(original); }
    // With n < k, even a wrapped i-k can name a previous
    // update. Compare normalized positions before choosing.
    let position = positions::normalized(m, array, index);
    let written = compare(m, PureOp::Less, &position, cursor);
    let distance = minimum.map_or(crate::integer_limits::MEMORY_LIMIT, i128::saturating_neg)
        .min(crate::integer_limits::MEMORY_LIMIT) as u32;
    let ty = expr::types(template).ok_or("invalid history type")?;
    let mut old = m.expressions.borrow_mut().intern(Expr::ScanRead {
        history: history.clone(), position, distance, non_ascii: if assume_tag { enc } else { None },
    }, ty);
    if ty == Types::INT { old = bounded(m, old, (-LIMIT, LIMIT)); }
    Ok(m.expressions.borrow_mut().select(written, old, original)?)
}

pub(crate) fn send(m: &mut Machine, receiver: &Value, name: &str, args: &[Value],
    implicit: bool, destination: usize) -> R<Step>
{
    let Value::Record(_, parts) = receiver else { unreachable!() };
    let [array, cursor, cell, previous, history, cache, template, Value::Bool(assume_tag)] = parts.as_slice() else { unreachable!() };
    let objects = *cache != Value::Nil;
    verify(m, "Array", name, implicit)?;
    let result = match (name, args) {
        ("size" | "length", []) => operation(m, PureOp::ByteSize, vec![array.clone()], Types::INT),
        ("[]=", [key, value]) if !objects && key == cursor => {
            m.state = m.state.write(cell, CELL, value.clone())?;
            value.clone()
        }
        ("[]" | "at" | "slice", [index]) if expr::types(index) == Some(Types::INT) => 'lookup: {
            let delta = {
                let arena = m.expressions.borrow();
                let (origin, delta) = positions::offset(&arena, index);
                (origin == cursor).then_some(delta)
            };
            let valid = present(m, array, cursor, index, delta);
            match crate::branch_facts::known(m, &valid) {
                None => return Ok(Step::Refine { value: valid, nil_test: false }),
                Some(false) => break 'lookup Value::Nil,
                Some(true) => (),
            }
            // Before the first scalar store the input already gives the
            // right answer for a wrapped alias, including the single-item
            // seed. Splitting on n == distance for every such read would
            // duplicate the rest of the block. Objects still need identity.
            let current = if objects { cell.clone() } else { m.state.object(cell)?.ivars[CELL].clone() };
            if delta == Some(0) { break 'lookup current; }
            if objects || &current != template {
                let same = positions::same(m, array, cursor, index);
                match crate::branch_facts::known(m, &same) {
                    Some(true) => break 'lookup current,
                    Some(false) => (),
                    None => return Ok(Step::Refine { value: same, nil_test: false }),
                }
            }
            if objects {
                for (key, object) in &m.state.object(cache)?.pairs {
                    let same = positions::same(m, array, key, index);
                    match crate::branch_facts::known(m, &same) {
                        Some(true) => break 'lookup object.clone(),
                        Some(false) => (),
                        None => return Ok(Step::Refine { value: same, nil_test: false }),
                    }
                }
            }
            let item = if delta == Some(-1) && !assume_tag {
                previous.clone()
            } else {
                neighbor(m, array, cursor, index, delta, history, template, *assume_tag)?
            };
            if !objects { break 'lookup item; }
            let base = m.state.object(cell)?;
            let field = base.ivars.keys().next().unwrap().clone();
            let fields = [(field, item.clone())].into_iter().collect();
            let (object, state) = m.state.allocate(&base.class, "Instance", fields, vec![]);
            m.state = state.update(cache, |o| {
                o.pairs.push((index.clone(), object.clone()));
                o.data.push(item);
            })?;
            object
        }
        _ => return Err(format!("unsupported scan operation {name}").into()),
    };
    returning(m, result, destination)?.ok_or_else(|| "missing scan continuation".into())
}

fn bounded(m: &Machine, value: Value, (low, high): (i64, i64)) -> Value {
    operation(m, PureOp::BoundedInteger { low, high }, vec![value], Types::INT)
}

// Inductive bound for x[i] = +/-x[j] + b (j < i), allowing a reset or a different
// affine step on each path. Never infer a range from a sampled iteration.
const LIMIT: i64 = 1 << 58;
// The first pass uses the widest permitted value for history. Once the
// recurrence has been proved, a sum of past items can use the tighter
// inductive range, including the initial (not yet updated) tail.
fn refine_capture(arena: &mut expr::Expressions, value: &Value, prior: &Value,
    range: (i64, i64), rewritten: &mut std::collections::HashMap<ExprId, Value>) -> R<Value>
{
    let Value::Dynamic { id, types: Types::INT } = value else { return Ok(value.clone()) };
    if let Some(saved) = rewritten.get(id) { return Ok(saved.clone()); }
    let result = match arena.nodes[id.0 as usize].clone() {
        Expr::Apply { op: PureOp::BoundedInteger { .. }, args }
            if value == prior || is_history(arena, &args[0]) =>
            arena.apply(PureOp::BoundedInteger { low: range.0, high: range.1 }, args, Types::INT),
        Expr::Apply { op: op @ (PureOp::Add | PureOp::Subtract), args } => {
            let args = args.iter().map(|x| refine_capture(arena, x, prior, range, rewritten))
                .collect::<R<_>>()?;
            arena.apply(op, args, Types::INT)
        }
        Expr::Select { test, yes, no } => {
            let yes = refine_capture(arena, &yes, prior, range, rewritten)?;
            let no = refine_capture(arena, &no, prior, range, rewritten)?;
            arena.select((*test).clone(), yes, no)?
        }
        _ => value.clone(),
    };
    rewritten.insert(*id, result.clone());
    Ok(result)
}

fn is_history(arena: &expr::Expressions, value: &Value) -> bool {
    matches!(value, Value::Dynamic { id, .. } if matches!(arena.nodes[id.0 as usize], Expr::ScanRead { .. }))
}

fn recurrence(arena: &expr::Expressions, value: &Value, previous: &Value,
    budget: &mut usize) -> Option<(bool, i128)>
{
    *budget = budget.checked_sub(1)?;
    if value == previous { return Some((true, 0)); }
    if let Value::Dynamic { id, .. } = value {
        match &arena.nodes[id.0 as usize] {
            Expr::Apply { op: PureOp::BoundedInteger { .. }, args }
                if is_history(arena, &args[0]) => return Some((true, 0)),
            Expr::Select { yes, no, .. } => {
                let (a, x) = recurrence(arena, yes, previous, budget)?;
                let (b, y) = recurrence(arena, no, previous, budget)?;
                return Some((a || b, x.max(y)));
            }
            Expr::Apply { op: PureOp::Add | PureOp::Subtract, args } => {
                let (a, x) = recurrence(arena, &args[0], previous, budget)?;
                let (b, y) = recurrence(arena, &args[1], previous, budget)?;
                if a && b { return None; }
                return Some((a || b, x.checked_add(y)?));
            }
            _ => {}
        }
    }
    let (lo, hi) = arena.integer_interval(value, 64)?;
    Some((false, lo.checked_abs()?.max(hi.checked_abs()?)))
}

fn item_range(arena: &expr::Expressions, value: &Value, previous: &Value,
    input: (i64, i64)) -> Option<(i64, i64)>
{
    let (carried, delta) = recurrence(arena, value, previous, &mut 128)?;
    let initial = i128::from(input.0).abs().max(i128::from(input.1).abs());
    let limit = if carried {
        initial.checked_add(delta.checked_mul(crate::integer_limits::MEMORY_LIMIT)?)?
    } else { initial.max(delta) };
    if limit > i128::from(LIMIT) { return None; }
    Some((-(limit as i64), limit as i64))
}

// Recognize an immutable pointwise integer projection. It is safe to
// compute it again for the initial predecessor, even when n == 1.
pub(super) fn projection(m: &Machine, rows: &Value) -> Option<(Value, ExprId, Value)> {
    fn pure(a: &expr::Expressions, item: ExprId, value: &Value, fuel: &mut usize) -> bool {
        if *fuel == 0 { return false; }
        *fuel -= 1;
        let Value::Dynamic { id, types: Types::INT } = value else { return value.small().is_ok() };
        if *id == item { return true; }
        match &a.nodes[id.0 as usize] {
            Expr::Apply { op: PureOp::ByteSize, args } =>
                matches!(args[0], Value::Dynamic { id, types: Types::BYTES } if id == item),
            Expr::Apply { op: PureOp::Add | PureOp::Subtract | PureOp::BoundedInteger { .. }, args } =>
                args.iter().all(|v| pure(a, item, v, fuel)),
            _ => false,
        }
    }
    let Value::Dynamic { id, .. } = rows else { return None };
    let arena = m.expressions.borrow();
    let Expr::Iterate { array, parameter, body, mode: Iteration::Map, guard: None } =
        &arena.nodes[id.0 as usize] else { return None };
    // Encoding retags leave the byte length unchanged. A content write
    // can invalidate a projection computed from an earlier input version.
    if arena.shared_string_writes || !pure(&arena, *parameter, body, &mut 32) { return None; }
    Some((array.clone(), *parameter, body.clone()))
}

pub(super) fn each_index(m: &mut Machine, receiver: &Value, rows: &Value, layout: Option<&Layout>,
    block: &Value, destination: usize) -> R<Option<Step>>
{
    for (owner, name) in [("Array", "block_given?"), ("Array", "length"), ("Integer", "<"), ("Integer", "+")] {
        verify(m, owner, name, true)?;
    }
    let (ty, encoding) = m.expressions.borrow().element(rows).ok_or("unknown scan input")?;
    if !matches!(ty, Types::INT | Types::BYTES) { return Err("unsupported scan column".into()); }
    if layout.is_none() {
        crate::array_edits::mutable(m, rows)?;
        if ty != Types::INT { return Err("scalar scan requires an integer array".into()); }
    }
    let spec = layout.and_then(Layout::scan_field);
    let (class, field, bound) = spec.unwrap_or(("Object", CELL, None));
    let mut child = m.clone();
    let (source, parameter, mut item, seed) = if let Some((array, id, value)) = projection(m, rows) {
        (array, id, value.clone(), Some(Box::new(value)))
    } else {
        let (id, item) = formal(m, ty, encoding, false);
        (rows.clone(), id, item, None)
    };
    // The previous value may have been produced by a different branch
    // with another encoding, even when the input encoding is known.
    let (previous, mut prior) = formal(m, ty, None, false);
    let mut input = None;
    if ty == Types::INT {
        let bounds = match bound {
            Some(PureOp::BoundedInteger { low, high }) => (low, high),
            _ => m.expressions.borrow().mapped_integer_item_bounds(rows).ok_or("scan needs bounded items")?,
        };
        input = Some(bounds);
        item = bounded(m, item, bounds);
        prior = bounded(m, prior, (-LIMIT, LIMIT));
    }
    let (history, buffer) = formal(m, Types::ARRAY, None, false);
    let cell = {
        let fields = [(field.to_owned(), item.clone())].into_iter().collect();
        let (object, state) = child.state.allocate(class, "Instance", fields, vec![]);
        child.state = state;
        object
    };
    let cache = if layout.is_some() {
        let (cache, state) = child.state.allocate("Array", "RowCache", Default::default(), vec![]);
        child.state = state;
        cache
    } else { Value::Nil };
    let cursor = positions::cursor(m, parameter, &source);

    let capture = CaptureSlot::single_write(m, block)?;
    let mut initial = None;
    if let Some(slot) = capture {
        let seed = slot.read(&child.state)?;
        if expr::types(&seed) != Some(Types::INT) { return Err("scan needs an integer capture".into()); }
        let (id, carried) = formal(m, Types::INT, None, false);
        slot.write(&mut child.state, carried)?;
        initial = Some((id, seed));
    }
    let mut analyze = |assume_tag| -> R<CallbackBody> {
        let mut probe = child.clone();
        let view = Value::Record(KIND.into(), Rc::new(vec![
            source.clone(), cursor.clone(), cell.clone(), prior.clone(), buffer.clone(),
            cache.clone(), item.clone(), Value::Bool(assume_tag),
        ]));
        probe.state = probe.state.put_alias(receiver.clone(), view)?;
        let output = Output { cell: cell.clone(), cache: cache.clone(), field: field.to_owned(), capture };
        let entry = probe.state.clone();
        let body = summarize(&mut probe, block, vec![cursor.clone()], parameter, None, CallbackMode::Scan(output));
        m.nested_analysis_visits += probe.nested_analysis_visits.saturating_sub(child.nested_analysis_visits);
        if body.is_ok() && entry != probe.state { return Err("scan changed its entry assumptions".into()); }
        body
    };
    // Try the unconstrained String first. If the body needs encoding
    // compatibility, prove by induction that all non-ASCII updates keep
    // the input's non-ASCII tag. ASCII results may have different tags.
    let body = match analyze(false) {
        Err(error @ Failure::Refusal(_)) if ty == Types::BYTES && encoding.is_some()
            && !m.expressions.borrow().shared_string_writes => {
            let body = analyze(true)?;
            let facts = m.expressions.borrow().string_facts(&body.value);
            if !facts.ascii() && facts.non_ascii_tag() != encoding { return Err(error); }
            body
        }
        other => other?,
    };
    if expr::types(&body.value) != Some(ty) { return Err("scan changes column type".into()); }
    let mut arena = m.expressions.borrow_mut();
    let range = input.map(|bounds| item_range(&arena, &body.value, &prior, bounds)
        .ok_or("unproven scan recurrence")).transpose()?;
    let mode = arena.encoding(&body.value);
    let mut capture_bound = None;
    let carried = if let (Some((id, seed)), Some(next)) = (initial, body.captured) {
        let next = if let Some(bounds) = range {
            refine_capture(&mut arena, &next, &prior, bounds, &mut Default::default())?
        } else { next };
        let (next, bound) = arena.bounded_fold(&seed, id, &next).ok_or("unproven scan capture")?;
        capture_bound = Some(bound);
        Some(Box::new((id, seed, next)))
    } else { None };
    let scan = arena.fresh(Expr::Scan {
        array: source, parameter, previous, history, seed, update: body.value, capture: carried, bounds: range,
    }, Types::ARRAY);
    // The operation takes place here, even if the caller only reads a
    // projection after changing an input String. Snapshot the result once,
    // leaving the choice of live outputs to the emitter.
    drop(arena);
    let (scan, action) = crate::predicate_values::snapshot(m, scan)?;
    let mut arena = m.expressions.borrow_mut();
    let column = arena.fresh(Expr::ScanOutput {
        scan: scan.clone(), part: expr::ScanPart::Column { element: ty, encoding: mode },
    }, Types::ARRAY);
    let result = if let Some(layout) = layout {
        let Value::Record(kind, parts) = receiver else { unreachable!() };
        let Value::Dynamic { id, .. } = column else { unreachable!() };
        let op = range.map(|(low, high)| PureOp::BoundedInteger { low, high });
        arena.object_rows.insert(id, Rc::new(layout.after_scan(mode, op)));
        Value::Record(kind.clone(), Rc::new(vec![column, parts[1].clone()]))
    } else { column };
    if let (Some(slot), Some(bound)) = (capture, capture_bound) {
        let value = arena.fresh(Expr::ScanOutput { scan, part: expr::ScanPart::Capture }, Types::INT);
        slot.write(&mut m.state, arena.apply(bound, vec![value], Types::INT))?;
    }
    drop(arena);
    m.state = m.state.put_alias(receiver.clone(), result.clone())?;
    returning_with_action(m, result, destination, Some(action))
}
