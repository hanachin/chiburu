//! Connect the captured Range library to source-known Range storage.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    expr::{self, Types},
    machine::{Call, Machine, Step},
    value::Value,
};

pub(crate) fn literal(
    m: &mut Machine,
    start: Value,
    end: Value,
    exclusive: bool,
) -> Result<Value, Failure> {
    let numeric = |value: &Value| matches!(value, Value::Float(_)) || expr::types(value) == Some(Types::INT);
    if start != Value::Nil && end != Value::Nil && !(numeric(&start) && numeric(&end)) {
        if expr::types(&start) != Some(Types::BYTES) || expr::types(&end) != Some(Types::BYTES) {
            return Err("Range literal requires a proven endpoint comparison".into());
        }
        verify(m, "String", "<=>", false)?;
    }
    let (value, state) = m.state.allocate(
        "Range", "Range", Default::default(), vec![start, end, Value::Bool(exclusive)],
    );
    m.state = state.freeze(&value)?;
    Ok(value)
}

pub(crate) fn initialize(
    m: &mut Machine,
    receiver: &Value,
    args: &[Value],
    destination: usize,
) -> Result<Step, Failure> {
    let [start, end, exclusive] = args else {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    };
    let exclusive = exclusive.truth_known().ok_or("Range exclusion flag must have known truthiness")?;
    let mut fields = vec![start.clone(), end.clone(), Value::Bool(exclusive)];
    if let std::ops::ControlFlow::Break(step) = crate::decimal_integer::exact_values(m, &mut fields[..2])? {
        return Ok(step);
    }
    write(m, receiver, fields)?;
    returning(m, receiver.clone(), destination)?.ok_or_else(|| "Range initialization continuation".into())
}

/// A nonnegative half-open range ending at this exact array snapshot's
/// length enumerates valid positions. Keep the predicate in the loop so
/// that only the prefix through the first truthy result is evaluated.
pub(crate) fn find_position(
    m: &mut Machine, receiver: &Value, block: &Value, destination: usize,
) -> Result<Option<Step>, Failure> {
    use expr::{Expr, Iteration, PureOp};
    if !matches!(block, Value::Block { .. }) { return Ok(None); }
    let [start, Value::Dynamic { id, .. }, Value::Bool(true)] = fields(m, receiver)? else {
        return Ok(None);
    };
    let Some(first) = start.small().ok().and_then(|n| u32::try_from(n).ok()) else { return Ok(None) };
    let (rows, array, element, encoding, valid) = {
        let arena = m.expressions.borrow();
        let Expr::Apply { op: PureOp::ByteSize, args } = &arena.nodes[id.0 as usize] else { return Ok(None) };
        let [rows @ Value::Dynamic { id, types: Types::ARRAY }] = args.as_slice() else { return Ok(None) };
        let Some((element, encoding)) = arena.element(rows) else { return Ok(None) };
        (rows.clone(), *id, element, encoding, arena.element_valid(rows))
    };
    verify(m, "Range", "each", false)?;
    for selector in ["succ", "<", "==", "+", "respond_to?"] {
        verify(m, "Integer", selector, false)?;
    }
    let (parameter, _) = crate::arrays::iteration_formal(m, &rows, element, encoding, valid);
    let cursor = m.expressions.borrow_mut().intern(Expr::IterationIndex { parameter, array }, Types::INT);
    let mut visits = 0;
    let entry = m.state.clone();
    let Some(body) = crate::arrays::total_callback(m, &entry, block, &[cursor], Some(parameter), &mut visits)
        else { return Ok(None) };
    m.nested_analysis_visits += visits;
    let value = m.expressions.borrow_mut().intern(Expr::Iterate {
        array: rows, parameter, body, guard: None, mode: Iteration::FindPosition { first },
    }, Types::INT.union(Types::NIL));
    returning(m, value, destination)
}

pub(crate) fn splat(m: &mut Machine, value: &Value) -> Result<Option<Vec<Value>>, Failure> {
    if !m.state.object(value).is_ok_and(|o| o.kind == "Range" && o.class == "Range") {
        return Ok(None);
    }
    let [start, end, exclusive] = fields(m, value)?;
    let (Ok(start), Ok(end), Value::Bool(exclusive)) = (start.small(), end.small(), exclusive) else {
        return Ok(None);
    };
    let count = (i128::from(end) - i128::from(start) + i128::from(!exclusive)).max(0);
    if count > 4096 {
        return Err("Range splat exceeds static budget".into());
    }
    for selector in ["to_a", "each", "begin", "end", "exclude_end?"] {
        verify(m, "Range", selector, false)?;
    }
    for selector in ["succ", "<=", "<", "==", "+", "respond_to?"] {
        verify(m, "Integer", selector, false)?;
    }
    verify(m, "Array", "<<", false)?;
    Ok(Some((0..count as i64).map(|offset| Value::int(start + offset)).collect()))
}

// CRuby computes an integer tail from the upper endpoint, even if the
// lower endpoint is absent. Bound work by the returned tail, not by the span.
fn last(m: &mut Machine, receiver: &Value, args: &[Value], destination: usize) -> Result<Option<Step>, Failure> {
    use num_traits::ToPrimitive;
    let [start, end, Value::Bool(exclusive)] = fields(m, receiver)? else { return Ok(None) };
    let error = |class, message| Failure::Ruby(Value::error_with_message(class, Value::text(message)));
    if *end == Value::Nil {
        return Err(error("RangeError", "cannot get the last element of endless range"));
    }
    if args.is_empty() {
        if expr::types(end).is_some_and(|t| t.0 != 0 && !t.contains(Types::NIL))
            || matches!(end, Value::Local(_) | Value::Saved(_) | Value::Float(_) | Value::Symbol(_)) {
            return returning(m, end.clone(), destination);
        }
        return Ok(None);
    }
    let Value::Integer(end) = end else { return Ok(None) };
    let stop = end + i64::from(!exclusive);
    let available = match start {
        Value::Integer(start) => Some(&stop - start),
        Value::Nil => None,
        _ => return Ok(None),
    };
    verify(m, "Range", "each", false)?;
    let n = if available.as_ref().is_some_and(|n| n <= &0.into()) {
        0
    } else {
        let [requested] = args else { return Err(crate::exceptions::wrong_arguments(args.len(), 1)) };
        let Value::Integer(requested) = requested else {
            if available.is_none() {
                return Err("beginless Range tail needs a known Integer count".into());
            }
            return Ok(None);
        };
        let n = requested.to_i64().ok_or_else(|| error("RangeError", "bignum too big to convert into 'long'"))?;
        if n < 0 { return Err(error("ArgumentError", "negative array size")); }
        available.and_then(|length| length.to_i64()).map_or(n, |length| n.min(length))
    };
    if n > 4096 { return Err("Range tail exceeds static collection budget".into()); }
    let items = (0..n).map(|i| Value::Integer(&stop - (n - i))).collect();
    let (array, state) = m.state.allocate("Array", "Array", Default::default(), items);
    m.state = state;
    returning(m, array, destination)
}

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if !m.state.object(receiver).is_ok_and(|o| o.kind == "Range" && (o.class == "Range"
        || crate::class_copy::native_origin(&m.world, &o.class) == Some("Range"))) {
        return Ok(None);
    }
    match name {
        "to_a" | "entries" if args.is_empty() && *block == Value::Nil => {
            verify(m, "Range", name, implicit)?;
            if let Some(items) = splat(m, receiver)? {
                let value = crate::method_value::array(m, items);
                return returning(m, value, destination);
            }
        }
        "last" => {
            verify(m, "Range", name, implicit)?;
            if let Some(step) = last(m, receiver, args, destination)? { return Ok(Some(step)); }
        }
        "==" | "eql?" if args == [receiver.clone()] => {
            verify(m, "Range", name, implicit)?;
            return returning(m, Value::Bool(true), destination);
        }
        "begin" | "end" | "exclude_end?" => {
            verify(m, "Range", name, implicit)?;
            if !args.is_empty() {
                return Err(Failure::Ruby(Value::error("ArgumentError")));
            }
            let index = match name { "begin" => 0, "end" => 1, _ => 2 };
            return returning(m, fields(m, receiver)?[index].clone(), destination);
        }
        "initialize_copy" => {
            verify(m, "Range", name, implicit)?;
            let [source] = args else { return Err(Failure::Ruby(Value::error("ArgumentError"))) };
            if receiver != source {
                let data = fields(m, source)?.to_vec();
                write(m, receiver, data)?;
            }
            return returning(m, receiver.clone(), destination);
        }
        "dup" => {
            for (selector, internal) in [(name, implicit), ("initialize_dup", true), ("initialize_copy", true)] {
                verify(m, "Range", selector, internal)?;
            }
            if !args.is_empty() {
                return Err(Failure::Ruby(Value::error("ArgumentError")));
            }
            let data = fields(m, receiver)?.to_vec();
            let class = m.state.object(receiver)?.class.clone();
            let (copy, state) = m.state.allocate(&class, "Range", Default::default(), data);
            m.state = state.freeze(&copy)?;
            return returning(m, copy, destination);
        }
        _ => {}
    }
    let entry = format!("Range#{name}");
    let Some(rid) = m.world.snapshot["core_methods"][&entry].as_u64() else { return Ok(None) };
    verify(m, "Range", name, implicit)?;
    Ok(Some(Step::Call(Call {
        rid,
        receiver: receiver.clone(),
        args: args.to_vec(),
        closure: Value::Nil,
        block: block.clone(),
        entry: Some(entry),
        keywords: vec![],
        destination,
    })))
}

pub(crate) fn cursor_value(m: &mut Machine, range: &Value, index: i64) -> Result<Option<Value>, Failure> {
    let [start, end, Value::Bool(exclusive)] = fields(m, range)? else {
        return Err("Range cursor needs known endpoints".into());
    };
    let start = start.small().map_err(|_| "Range cursor requires an Integer start")?;
    let end = if *end == Value::Nil { None } else {
        Some(end.small().map_err(|_| "Range cursor requires an Integer end")?)
    };
    let exclusive = *exclusive;
    for method in ["succ", "<", "<=", "+"] {
        verify(m, "Integer", method, false)?;
    }
    let value = i128::from(start) + i128::from(index);
    if end.is_some_and(|limit| value > i128::from(limit) || exclusive && value == i128::from(limit)) {
        return Ok(None);
    }
    let value = i64::try_from(value).map_err(|_| "Range iteration exceeded machine Integer")?;
    Ok(Some(Value::int(value)))
}

pub(crate) fn selection(
    m: &Machine, selector: &Value, length: usize,
) -> Result<Option<impl ExactSizeIterator<Item = i128>>, Failure> {
    if !m.state.object(selector).is_ok_and(|o| o.kind == "Range") { return Ok(None); }
    let [start, end, Value::Bool(exclusive)] = fields(m, selector)? else {
        return Err("Range exclusion flag is not known".into());
    };
    let length = length as i128;
    let offset = |value: &Value, default| {
        if *value == Value::Nil { return Ok(default); }
        let n = i128::from(value.small()?);
        Ok::<i128, Failure>(if n < 0 { n + length } else { n })
    };
    let start = offset(start, 0)?;
    let stop = offset(end, length - 1)? + i128::from(*end == Value::Nil || !exclusive);
    let count = (stop - start).max(0);
    if count > 8192 { return Err("range selection exceeds static budget".into()); }
    // Test the start separately, even if its computed length is zero.
    if start < 0 { return Err("out-of-bounds range needs its Ruby error representation".into()); }
    Ok(Some((0..count as usize).map(move |i| start + i as i128)))
}

fn fields<'a>(m: &'a Machine, receiver: &Value) -> Result<&'a [Value; 3], Failure> {
    let object = m.state.object(receiver).map_err(|_| Failure::Ruby(Value::error("TypeError")))?;
    if object.kind != "Range" || (object.class != "Range"
        && crate::class_copy::native_origin(&m.world, &object.class) != Some("Range")) {
        return Err(Failure::Ruby(Value::error("TypeError")));
    }
    object.data.as_slice().try_into().map_err(|_| Failure::Ruby(Value::error_with_message(
        "ArgumentError", Value::text("uninitialized range"),
    )))
}

fn write(m: &mut Machine, receiver: &Value, data: Vec<Value>) -> Result<(), Failure> {
    let object = m.state.object(receiver)?;
    if object.kind != "Range" || (object.class != "Range"
        && crate::class_copy::native_origin(&m.world, &object.class) != Some("Range")) {
        return Err("Range storage is not proven".into());
    }
    if !object.data.is_empty() {
        return Err(Failure::Ruby(Value::error_with_message(
            "NameError", Value::text("'initialize' called twice"),
        )));
    }
    m.state = m.state.replace_data(receiver, data)?.freeze(receiver)?;
    Ok(())
}
