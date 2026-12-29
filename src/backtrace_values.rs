//! Capture source frames at the first raise and expose the Array on demand.
use crate::{
    builtins::Failure,
    expr::{self, Expr, Types},
    machine::{Machine, Step},
    value::Value,
};

pub(crate) fn caller(m: &mut Machine, args: &[Value], destination: usize) -> Result<Step, Failure> {
    if m.native_frame.is_some() {
        return Err("caller needs the source invocation stack".into());
    }
    let mut frames = Vec::with_capacity(m.stack.len());
    for frame in m.stack.iter().rev() {
        let pc = frame.record.instructions.get(frame.pc).ok_or("caller instruction missing")?.pc;
        crate::machine::edits::read_position(frame.record.id);
        let Some((path, line)) = location(m, frame.record.id, pc)? else {
            frames.push("(unknown)".into());
            continue;
        };
        let method = crate::continuation_boundary::method_entry(&m.state, frame);
        let text = match method.as_deref().and_then(|entry| entry.rsplit_once('#')) {
            Some((_, method)) => format!("{path}:{line}:in {method}"),
            None => format!("{path}:{line}"),
        };
        frames.push(text);
    }
    // mruby's ranges and offsets include the native caller frame in the
    // length calculation. The returned array starts beyond that frame.
    let length = frames.len() as i64 + 1;
    let integer = |value: &Value| -> Result<i64, Failure> {
        if !matches!(value, Value::Integer(_)) {
            return Err(Failure::Ruby(Value::error("TypeError")));
        }
        value.small().map_err(Into::into)
    };
    let (start, count) = match args {
        [] => (1, length - 1),
        [range] if m.state.object(range).is_ok_and(|value| value.kind == "Range") => {
            let [first, last, Value::Bool(exclusive)] = m.state.object(range)?.data.as_slice() else {
                return Err("caller needs a known Range".into());
            };
            let offset = |value: &Value, fallback| -> Result<i64, Failure> {
                if *value == Value::Nil { return Ok(fallback); }
                let value = integer(value)?;
                Ok(if value < 0 { value + length } else { value })
            };
            let start = offset(first, 0)?;
            if start < 0 || start > length {
                return crate::arrays::returning(m, Value::Nil, destination)?.ok_or("caller continuation".into());
            }
            let stop = offset(last, length - 1)?
                .saturating_add(i64::from(*last == Value::Nil || !exclusive));
            (start, stop.saturating_sub(start).max(0))
        }
        [start] => {
            let start = integer(start)?;
            (start, length.saturating_sub(start))
        }
        [start, count] => (integer(start)?, integer(count)?),
        _ => return Err(crate::exceptions::wrong_arguments(args.len(), "0..2")),
    };
    let value = if start >= length {
        Value::Nil
    } else {
        if start < 0 || count < 0 {
            let message = if start < 0 { format!("negative level ({start})") } else { format!("negative size ({count})") };
            return Err(Failure::Ruby(Value::error_with_message("ArgumentError", Value::text(&message))));
        }
        let count = count.min(length - start - 1);
        allocate(m, frames.into_iter().skip(start as usize).take(count as usize).collect())?
    };
    crate::arrays::returning(m, value, destination)?.ok_or("caller continuation".into())
}

pub(crate) fn capture(m: &mut Machine, error: &mut Value) -> Result<(), Failure> {
    capture_with_prefix(m, error, |_| Ok(Vec::new()))
}

pub(crate) fn capture_with_prefix(
    m: &mut Machine,
    error: &mut Value,
    prefix: impl FnOnce(&Machine) -> Result<Vec<String>, Failure>,
) -> Result<(), Failure> {
    let Value::Error { class, message, backtrace, identity, .. } = error else {
        return Ok(());
    };
    let rescued = m.stack.iter().any(|frame| {
        frame.flow.handler(&frame.record, frame.pc, &frame.handled, false, None).is_some()
    });
    if **identity == Value::Nil && (rescued
        || m.native_frame.as_ref().is_some_and(|frame| frame.environment && frame.projection.is_some()))
    {
        // A rescued built-in failure can cross a native exception argument
        // or a shared field. Assign its identity before any rescued copy.
        let (fresh, state) = m.state.allocate(class, "ExceptionIdentity", Default::default(), Vec::new());
        m.state = state;
        **identity = fresh;
    }
    if **backtrace != Value::Nil {
        return Ok(());
    }
    let observed = m.capture_iterator_backtrace || rescued;
    let log = m.trace_log.as_ref().filter(|_| **message == Value::Nil);
    if !observed {
        if let Some(log) = log {
            if let Ok(trace) = frames(m) {
                log.opaque_origin(m, class, &trace);
            }
        }
        return Ok(());
    }
    let mut trace = prefix(m)?;
    trace.extend(frames(m)?);
    if let Some(log) = log {
        log.opaque_origin(m, class, &trace);
    }
    // Byte constants share storage. Each raised exception owns its message
    // unless it was already represented by a Ruby String identity.
    if matches!(message.as_ref(), Value::Bytes(_)) {
        **message = m.expressions.borrow_mut().fresh_copy(message.as_ref().clone());
    }
    let caller = m.native_frame.as_ref().filter(|frame| {
        !frame.environment || m.array_callback_depth == 1
    }).map(|frame| frame.trace.clone());
    **backtrace = match caller {
        Some(caller) => prepend(m, trace, Some(caller)),
        None => allocate(m, trace)?,
    };
    Ok(())
}

// Native calls accept a residual trace. Its elements are opaque to
// symbolic execution (only array shape and encoding are known), so the
// original record and bytecode offset suffice to relink a moved frame.
// Concrete Arrays and Kernel#caller can be inspected by Ruby during
// analysis and must still record their dependencies.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Site {
    index: usize,
    record: u64,
    pc: u32,
    label: Option<String>,
}

pub(crate) fn call_trace(m: &mut Machine) -> Result<Value, Failure> {
    let mut sites = Vec::new();
    let frames = stack_frames(m, Some(&mut sites))?;
    let items = frames.into_iter().map(|s| Value::text(&s)).collect();
    let tail = m.native_frame.as_ref().map_or(Value::Nil, |frame| frame.trace.clone());
    let sites = (!sites.is_empty()).then(|| sites.into());
    Ok(m.expressions.borrow_mut().fresh(Expr::BacktracePrefix { items, tail, sites }, Types::ARRAY))
}

pub(crate) fn relink(arena: &mut expr::Expressions, moved: &std::collections::BTreeMap<u64, &serde_json::Value>) {
    if moved.is_empty() { return; }
    for node in &mut arena.nodes {
        // Prefix nodes are always fresh. No interned key is rewritten.
        let Expr::BacktracePrefix { items, sites: Some(sites), .. } = node else { continue };
        for site in sites.iter() {
            if let Some(record) = moved.get(&site.record) {
                let source = source_location(record, site.pc);
                items[site.index] = Value::text(&render(source, site.label.as_deref()));
            }
        }
    }
}

pub(crate) fn frames(m: &Machine) -> Result<Vec<String>, Failure> {
    stack_frames(m, None)
}

fn stack_frames(m: &Machine, mut residual: Option<&mut Vec<Site>>) -> Result<Vec<String>, Failure> {
    let mut frames = Vec::with_capacity(m.stack.len());
    for frame in m.stack.iter().rev() {
        let pc = frame.record.instructions.get(frame.pc).ok_or("backtrace instruction")?.pc;
        let record = frame.record.id;
        let main = m.world.is_main(&frame.receiver)
            && crate::continuation_boundary::method_entry(&m.state, frame).is_none();
        let name = (!main).then(|| label(frame.entry.as_deref()));
        if let Some(sites) = residual.as_mut().filter(|_| crate::machine::edits::editable(record)) {
            sites.push(Site { index: frames.len(), record, pc, label: name.map(str::to_owned) });
        } else {
            crate::machine::edits::capture_position(record);
        }
        frames.push(render(location(m, record, pc)?, name));
    }
    Ok(frames)
}

fn label(entry: Option<&str>) -> &str {
    entry.and_then(|entry| entry.rsplit_once('#')).map_or("<block>", |(_, label)| label)
}

fn render(source: Option<(&str, u64)>, label: Option<&str>) -> String {
    match (source, label) {
        (Some((path, line)), Some(name)) => format!("{path}:{line}:in '{name}'"),
        (None, Some(name)) => format!("(compiled):in '{name}'"),
        (Some((path, line)), None) => format!("{path}:{line}"),
        (None, None) => "(unknown)".into(),
    }
}

pub(crate) fn frame_text(
    m: &Machine,
    id: u64,
    pc: u32,
    entry: Option<&str>,
) -> Result<String, Failure> {
    crate::machine::edits::capture_position(id);
    Ok(render(location(m, id, pc)?, Some(label(entry))))
}

pub(crate) fn location(m: &Machine, id: u64, pc: u32) -> Result<Option<(&str, u64)>, Failure> {
    let record = m.world.records.get(&id).ok_or("backtrace record")?;
    Ok(source_location(record, pc))
}

fn source_location(record: &serde_json::Value, pc: u32) -> Option<(&str, u64)> {
    let mut source = None;
    for table in record["debug_source_maps"].as_array().into_iter().flatten() {
        if table["start"].as_u64().unwrap_or(0) > pc as u64 {
            continue;
        }
        for point in table["points"].as_array().into_iter().flatten() {
            if point[0].as_u64().is_some_and(|at| at <= pc as u64) {
                source = table["file"].as_str().zip(point[1].as_u64());
            }
        }
    }
    source.or_else(|| {
        record["source_location"][0]
            .as_str()
            .zip(record["source_location"][1].as_u64())
    })
}

pub(crate) fn allocate(m: &mut Machine, frames: Vec<String>) -> Result<Value, Failure> {
    let frames = {
        let mut arena = m.expressions.borrow_mut();
        frames.into_iter().map(|text| {
            let value = arena.fresh_copy(Value::text(&text));
            mark(&mut arena, &value);
            value
        }).collect()
    };
    let (trace, state) = m
        .state
        .allocate("Array", "Array", Default::default(), frames);
    m.state = state;
    Ok(trace)
}

pub(crate) fn prepend(m: &mut Machine, frames: Vec<String>, caller: Option<Value>) -> Value {
    let items = frames.into_iter().map(|text| Value::text(&text)).collect();
    let tail = caller.unwrap_or(Value::Nil);
    m.expressions.borrow_mut().fresh(Expr::BacktracePrefix { items, tail, sites: None }, Types::ARRAY)
}

pub(crate) fn expose(m: &mut Machine, value: Value) -> Value {
    crate::machine::edits::observe_trace();
    if expr::types(&value) != Some(Types::ARRAY) {
        return value;
    }
    let mut arena = m.expressions.borrow_mut();
    let Value::Dynamic { id, .. } = &value else { return value };
    if arena.backtraces.contains(id) {
        return value;
    }
    // These expressions already represent ordinary Ruby Arrays.
    if matches!(arena.nodes[id.0 as usize], Expr::ArrayLiteral { .. } | Expr::CollectionSlot { .. }) {
        arena.backtraces.insert(*id);
        return value;
    }
    let read = arena.intern(Expr::ReadBacktrace { value }, Types::ARRAY);
    if let Value::Dynamic { id, .. } = &read {
        arena.backtraces.insert(*id);
    }
    read
}

fn mark(arena: &mut crate::expr::Expressions, value: &Value) {
    if let Value::Dynamic { id, .. } = value {
        arena.source_frames.insert(*id);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn moving_one_method_only_updates_its_residual_frames() {
        let mut original = expr::Expressions::default();
        let frame = Value::text("app.rb:4:in 'run'");
        let site = Site { index: 1, record: 2, pc: 8, label: Some("run".into()) };
        original.fresh(Expr::BacktracePrefix {
            items: vec![frame.clone(), frame.clone()],
            tail: Value::Nil,
            sites: Some(vec![site].into()),
        }, Types::ARRAY);
        let mut revision = original.clone();
        let row = json!({"debug_source_maps":[{"file":"app.rb","points":[[0,4],[8,5],[10,6]]}]});
        relink(&mut revision, &[(2, &row)].into());
        let Expr::BacktracePrefix { items, .. } = &revision.nodes[0] else { panic!() };
        assert_eq!(items, &[frame.clone(), Value::text("app.rb:5:in 'run'")]);
        let Expr::BacktracePrefix { items, .. } = &original.nodes[0] else { panic!() };
        assert_eq!(items, &[frame.clone(), frame]);
    }
}
