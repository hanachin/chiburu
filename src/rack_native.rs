//! A native Rack reaction returns the references in one fresh response tuple.
use crate::{
    builtins::Failure,
    expr::{self, Encoding, Expr, Types},
    flow::{Flow, Record},
    machine::Machine,
    opcode::Opcode,
    value::Value,
};
use std::rc::Rc;

pub(crate) const AFTER_ACCEPTS: usize = 3;
pub(crate) const FRAME_OPTIONS: &str = "@frame_options";

fn matches_code(record: &Record, start: usize, code: &[(Opcode, &[i64])]) -> bool {
    record.instructions.get(start..start + code.len()).is_some_and(|instructions| {
        instructions.iter().zip(code).all(|(ins, (op, args))| {
            ins.op == *op && ins.args.as_ref() == *args && ins.aot_jump_target.is_none()
                && ins.core_fixed.is_none() && ins.core_operation.is_none()
        })
    })
}

pub(crate) struct HeadBody {
    pub(crate) allocations: Vec<crate::runtime_hashes::Allocation>,
    pub(crate) event: u32,
    pub(crate) selected: Value,
}

/// Bind the live components of Rack::Head's local response tuple in one step.
pub(crate) fn project_head_tuple(m: &mut Machine, stop: Option<usize>) -> bool {
    use Opcode::*;
    let (start, end) = (4, 12);
    let ops: &[(Opcode, &[i64])] = &[
        (Move, &[5, 6]), (ArrayRef, &[7, 6, 0]), (Move, &[3, 7]),
        (ArrayRef, &[7, 6, 1]), (Move, &[3, 7]), (ArrayRef, &[7, 6, 2]),
        (Move, &[4, 7]), (Move, &[6, 1]),
    ];
    let Some(frame) = m.stack.last() else { return false };
    if !m.rack_resources || m.native_frame.is_some() || m.array_callback_depth != 0
        || frame.entry.as_deref() != Some("Rack::Head#call") || frame.pc != start
        || stop.is_some_and(|stop| stop < end) || frame.registers.len() < 8 || !frame.flow.valid
        || !frame.record.catch_handlers.is_empty() || !frame.exception_contexts.is_empty()
        || frame.fresh_split.is_some() || !matches_code(&frame.record, start, ops)
        || (start..end).any(|pc| frame.visits.count(pc) >= 512)
    {
        return false;
    }
    let tuple = m.resolve(&frame.registers[6]);
    let Ok(id) = tuple.local() else { return false };
    let Ok(object) = m.state.object(&tuple) else { return false };
    let [_, headers, body] = object.data.as_slice() else { return false };
    if object.class != "Array" || object.kind != "Array" || m.state.runtime_arrays.contains_key(&id)
        || m.state.escaped_arrays.contains(&id) || m.iterator_append_target == Some(id)
    {
        return false;
    }
    let (headers, body) = (m.resolve(headers), m.resolve(body));
    let env = m.resolve(&frame.registers[1]);
    m.resolve_registers().expect("verified Rack::Head activation");
    let frame = m.stack.last_mut().unwrap();
    frame.registers[3] = headers;
    frame.registers[4] = body.clone();
    frame.registers[5] = tuple;
    frame.registers[6] = env;
    frame.registers[7] = body;
    for pc in start..end {
        frame.visits.increment(pc);
    }
    frame.pc = end;
    m.counts.instructions += 1;
    true
}

/// Join the HEAD and normal returns when the original body has no close hook.
/// The non-HEAD path keeps the original body reference and its aliases.
pub(crate) fn join_head_body(m: &mut Machine, test: &Value, stop: Option<usize>) -> Option<HeadBody> {
    use Opcode::*;
    let frame = m.stack.last()?;
    if !m.rack_resources || m.native_frame.is_some() || m.array_callback_depth != 0
        || frame.entry.as_deref() != Some("Rack::Head#call") || frame.pc != 16
        || stop.is_some_and(|stop| stop <= 27)
    {
        return None;
    }
    let record = &frame.record;
    let tail: &[(Opcode, &[i64])] = &[
        (JumpNot, &[6, 32]), (Move, &[6, 4]), (LoadSymbol, &[7, 6]),
        (Send, &[6, 7, 1]), (JumpNot, &[6, 6]), (Move, &[6, 4]), (SendZero, &[6, 6]),
        (Move, &[6, 5]), (LoadI2, &[7]), (Array, &[8, 0]), (Send, &[6, 8, 2]),
        (Move, &[6, 5]), (Return, &[6]),
    ];
    if record.symbols != ["@app", "call", "REQUEST_METHOD", "[]", "HEAD", "==", "close", "respond_to?", "[]="]
        || !record.children.is_empty() || !record.catch_handlers.is_empty()
        || record.instructions.len() != 16 + tail.len() || !matches_code(record, 16, tail)
        || !frame.flow.valid || frame.flow.targets[16] != Some(27) || frame.flow.targets[20] != Some(23)
    {
        return None;
    }
    let tuple = m.resolve(frame.registers.get(5)?);
    let body = m.resolve(frame.registers.get(4)?);
    let id = tuple.local().ok()?;
    let response = m.state.object(&tuple).ok()?;
    if response.class != "Array" || response.kind != "Array" || response.data.len() != 3
        || m.resolve(&response.data[2]) != body || m.state.frozen.contains(&id)
        || m.state.escaped_arrays.contains(&id)
    {
        return None;
    }
    let mut probe = m.clone();
    crate::dynamic::verify(&mut probe, "Array", "[]=", false).ok()?;
    let body = probe.materialize(&body).ok()?;
    let ordinary_scalars = Types::OPTIONAL_BYTES;
    let (original, allocations, element) = if expr::types(&body).is_some_and(|types| types.subset(ordinary_scalars)) {
        if !head_close_absent(&mut probe, &body, &[Value::Symbol("close".into())]) {
            return None;
        }
        (body, Vec::new(), (Types(0), None))
    } else {
        if probe.world.owner(&body, &probe.state).ok()?.as_str() != "Array"
            || !class_close_absent(&mut probe, "Array", &[Value::Symbol("close".into())])
        {
            return None;
        }
        let (original, allocations) = if let Some(value) = crate::runtime_hashes::shared_array(&probe, &body) {
            (value, Vec::new())
        } else {
            let items = probe.state.object(&body).ok()?.data.clone();
            for item in items {
                // A middleware response can contain a String from the
                // initialized options Hash. Keep its actual alias when the
                // branch returns the original body.
                let item = probe.materialize(&item).ok()?;
                if !expr::types(&item).is_some_and(|types| types.subset(Types::OPTIONAL_BYTES)) {
                    return None;
                }
            }
            crate::fresh_result::share(&mut probe, &body).ok()??
        };
        let arena = probe.expressions.borrow();
        let element = arena.element(&original).or_else(|| {
            Some((arena.heap_regions(&original)?.whole.values(Types::ARRAY)?, None))
        })?;
        if !element.0.subset(Types::OPTIONAL_BYTES) {
            return None;
        }
        (original, allocations, element)
    };
    let mut arena = probe.expressions.borrow_mut();
    let encoding = arena.encoding(&original);
    let empty = arena.fresh(Expr::ArrayLiteral { items: Vec::new() }, Types::ARRAY);
    let selected = arena.select(test.clone(), empty, original).ok()?;
    let event = arena.nodes.len() as u32;
    let binding = arena.fresh(Expr::HandlerValue {
        event, field: 0, encoding, modes: None, element: Some(element),
        joined_string: false, shared_heap_read: true,
    }, expr::types(&selected)?);
    drop(arena);
    probe.state = probe.state.update(&tuple, |object| object.data[2] = binding).ok()?;
    probe.stack.last_mut()?.pc = 27;
    *m = probe;
    Some(HeadBody { allocations, event, selected })
}

/// Every represented receiver class answers the stock close query the same
/// way. Keep the receiver and its original class union for the continuation.
pub(crate) fn head_does_not_close(m: &mut Machine, body: &Value, args: &[Value]) -> bool {
    let Some(types) = expr::types(body) else { return false };
    if !m.rack_resources || types.0.count_ones() < 2 || m.contracts.is_none()
        || !m.stack.last().is_some_and(|frame|
            frame.pc == 19 && frame.entry.as_deref() == Some("Rack::Head#call"))
        || !matches!(args, [Value::Symbol(name)] if name.as_ref() == "close")
    {
        return false;
    }
    head_close_absent(m, body, args)
}

fn head_close_absent(m: &mut Machine, body: &Value, args: &[Value]) -> bool {
    let Some(types) = expr::types(body) else { return false };
    let mut remaining = types.0;
    for (domain, _, owner) in m.world.runtime_classes.clone().iter() {
        if !types.contains(domain) {
            continue;
        }
        if !class_close_absent(m, owner, args) {
            return false;
        }
        remaining &= !domain.0;
    }
    types != Types(0) && remaining == 0
}

fn class_close_absent(m: &mut Machine, owner: &str, args: &[Value]) -> bool {
    crate::dynamic::verify(m, owner, "respond_to?", false).is_ok()
        && crate::reflection::static_response(m, owner, args) == Ok(Value::Bool(false))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct HeaderTail {
    pub(crate) start: usize,
    pub(crate) end: usize,
    pub(crate) frame_options: bool,
}

pub(crate) fn header_tail(m: &Machine) -> Option<(HeaderTail, String, Value)> {
    match m.stack.last()?.entry.as_deref()? {
        "Rack::Protection::XSSHeader#call" => xss_header_tail(m),
        "Rack::Protection::FrameOptions#call" => frame_options_tail(m),
        _ => None,
    }
}

/// The XSS suffix reads only self and the header Hash. The status and body
/// remain in the caller and are used only by the response constructor.
fn xss_header_tail(m: &Machine) -> Option<(HeaderTail, String, Value)> {
    use Opcode::*;
    let frame = m.stack.last()?;
    let record = &frame.record;
    let (start, end) = (11, 41);
    if frame.entry.as_deref() != Some("Rack::Protection::XSSHeader#call")
        || frame.pc != start || !record.children.is_empty()
        || record.symbols != ["@app", "call", "html?", "[]", "options", "xss_mode", "[]=", "nosniff"]
        || !matches!(frame.receiver, Value::Saved(_)) || m.resolve(&frame.receiver) != frame.receiver
        || m.state.world_ivars.contains_key(&frame.receiver)
    {
        return None;
    }
    let ops: &[(Opcode, &[i64])] = &[
        (SendSelf, &[6, 2, 1]), (JumpNot, &[6, 47]),
        (Move, &[6, 4]), (StringLiteral, &[7, 0]), (Send, &[6, 3, 1]), (JumpIf, &[6, 33]),
        (StringLiteral, &[6, 1]), (SendSelfZero, &[7, 4]), (LoadSymbol, &[8, 5]),
        (Send, &[7, 3, 1]), (StringConcat, &[6]), (StringLiteral, &[7, 2]), (StringConcat, &[6]),
        (Move, &[7, 4]), (StringLiteral, &[8, 0]), (Move, &[9, 6]), (Send, &[7, 6, 2]),
        (SendSelfZero, &[6, 4]), (LoadSymbol, &[7, 7]), (Send, &[6, 3, 1]), (JumpNot, &[6, 30]),
        (Move, &[6, 4]), (StringLiteral, &[7, 3]), (Send, &[6, 3, 1]), (JumpIf, &[6, 16]),
        (StringLiteral, &[6, 4]), (Move, &[7, 4]), (StringLiteral, &[8, 3]),
        (Move, &[9, 6]), (Send, &[7, 6, 2]),
    ];
    // The first move in the tuple construction overwrites register 6.
    if record.instructions.len() != end + 5 || ops.len() != end - start
        || record.nregs < 10
        || !record.instructions.get(start..end)?.iter().zip(ops).all(|(ins, (op, args))| {
            ins.op == *op && ins.args.as_ref() == *args && ins.aot_jump_target.is_none()
                && ins.core_fixed.is_none() && ins.core_operation.is_none()
        })
        || record.instructions.get(end)?.args.as_ref() != [6, 3]
        || record.instructions.get(end + 1)?.args.as_ref() != [7, 4]
        || record.instructions.get(end + 2)?.args.as_ref() != [8, 5]
        || !frame.flow.valid
        || [12, 16, 31, 35].into_iter().map(|pc| frame.flow.targets[pc]).ne(
            [Some(28), Some(28), Some(end), Some(end)]
        )
    {
        return None;
    }
    let headers = continuation_headers(m, end)?;
    if m.resolve(frame.registers.get(7)?) != headers {
        return None;
    }
    let id = headers.local().ok()?;
    Some((HeaderTail { start, end, frame_options: false }, m.state.heap[&id].class.clone(), headers))
}

/// The stock FrameOptions suffix also carries the memoized instance field.
fn frame_options_tail(m: &Machine) -> Option<(HeaderTail, String, Value)> {
    use Opcode::*;
    let frame = m.stack.last()?;
    let record = &frame.record;
    let receiver = frame_options_receiver(m)?;
    let (start, end) = (12, 22);
    let ops: &[(Opcode, &[i64])] = &[
        (JumpNot, &[6, 30]),
        (Move, &[6, 4]), (StringLiteral, &[7, 0]), (Send, &[6, 3, 1]),
        (JumpIf, &[6, 16]), (SendSelfZero, &[6, 4]),
        (Move, &[7, 4]), (StringLiteral, &[8, 0]), (Move, &[9, 6]), (Send, &[7, 5, 2]),
        (Move, &[6, 3]), (Move, &[7, 4]), (Move, &[8, 5]), (Array, &[6, 3]), (Return, &[6]),
    ];
    if frame.pc != start || !record.children.is_empty()
        || record.symbols != ["@app", "call", "html?", "[]", "frame_options", "[]="]
        || record.pool.get(0)?["bytes"] != "782d6672616d652d6f7074696f6e73"
        || m.resolve(&receiver) != receiver
        || !frame_options_isolated(m, &receiver)
        || m.state.forbidden_saved_reads.contains(&receiver)
        || m.resolve(frame.registers.get(6)?).truth_known() == Some(false)
        || record.instructions.len() != end + 5 || record.nregs < 10
        || !matches_code(record, start, ops) || !frame.flow.valid
        || frame.flow.targets[12] != Some(end) || frame.flow.targets[16] != Some(end)
    {
        return None;
    }
    let headers = continuation_headers(m, end)?;
    let id = headers.local().ok()?;
    Some((HeaderTail { start, end, frame_options: true }, m.state.heap[&id].class.clone(), headers))
}

/// A projected receiver can carry just its memoized field.
fn frame_options_isolated(m: &Machine, receiver: &Value) -> bool {
    m.state.world_ivars.get(receiver).is_none_or(|fields| {
        fields.keys().all(|name| name == FRAME_OPTIONS)
    })
}

/// The source-specialized body can update the corresponding header entries.
/// Keep facts about the other entries only after proving that effect contract.
pub(crate) fn header_tail_effects(plan: &crate::plan::Plan, hash: &Value, tail: HeaderTail) -> bool {
    use crate::{effect_properties::{join_effects, JoinEffects}, plan::Node, runtime_hashes::Action};
    let arena = plan.expressions.borrow();
    plan.nodes.iter().all(|node| match node.hash_operation() {
        Some(Action::Write { hash: target, pair, allocations, .. }) => {
            let Value::Dynamic { id, .. } = pair else { return false };
            let Expr::ArrayLiteral { items } = &arena.nodes[id.0 as usize] else { return false };
            target == hash && allocations.is_empty() && items.first().is_some_and(|key| {
                let key = arena.literal_bytes(key);
                if tail.frame_options {
                    key.as_deref() == Some(b"x-frame-options")
                } else {
                    matches!(key.as_deref(), Some(b"x-xss-protection" | b"x-content-type-options"))
                }
            })
        }
        Some(Action::Snapshot { .. } | Action::ExceptionCause { .. }
            | Action::Materialize { .. } | Action::FreshCollection { .. } | Action::FreezeString { .. }) => true,
        _ if matches!(node, Node::Region { .. }) => true,
        _ => join_effects(std::slice::from_ref(node)) == Some(JoinEffects::Readonly),
    })
}

/// Identify the header object retained by the stock middleware's response
/// constructor. The ordinary source analysis still executes both paths.
pub(crate) fn continuation_headers(m: &Machine, target: usize) -> Option<Value> {
    use Opcode::*;
    let frame = m.stack.last()?;
    if !matches!(frame.entry.as_deref(), Some(
        "Rack::Protection::XSSHeader#call" | "Rack::Protection::FrameOptions#call"
    )) || !frame.record.catch_handlers.is_empty() {
        return None;
    }
    let epilogue = frame.record.instructions.len().checked_sub(5)?;
    if target > epilogue {
        return None;
    }
    let [status, headers, body, tuple, returned] = frame.record.instructions.get(epilogue..)? else {
        return None;
    };
    let [result, 3] = tuple.args.as_ref() else { return None };
    let [header_register, input] = headers.args.as_ref() else { return None };
    if [status.op.clone(), headers.op.clone(), body.op.clone(), tuple.op.clone(), returned.op.clone()]
        != [Move, Move, Move, Array, Return]
        || status.args.first() != Some(result)
        || result.checked_add(1) != Some(*header_register)
        || body.args.first().copied() != result.checked_add(2)
        || returned.args.as_ref() != [*result]
    {
        return None;
    }
    let value = frame.registers.get(usize::try_from(*input).ok()?)?.clone();
    let id = value.local().ok()?;
    let object = m.state.heap.get(&id)?;
    (object.kind == "Hash" && matches!(object.class.as_str(), "Hash" | "Rack::Headers")
        && object.default == Value::Nil && object.ivars.is_empty() && object.site.is_empty()
        && object.data.is_empty() && !m.state.frozen.contains(&id))
        .then_some(value)
}

pub(crate) fn represented_headers(m: &mut Machine, headers: &Value) -> Option<Vec<(Value, Value)>> {
    let object = m.state.object(headers).ok()?;
    let class = object.class.clone();
    let pairs = object.pairs.clone();
    for (owner, selector) in [(class.as_str(), "each"), (class.as_str(), "default"),
        ("String", "hash"), ("String", "eql?")]
    {
        crate::dynamic::verify(m, owner, selector, false).ok()?;
    }
    let arena = m.expressions.borrow();
    pairs.into_iter().map(|(key, value)| {
        let key = m.resolve(&key);
        let value = m.resolve(&value);
        let literal = arena.literal_bytes(&key)?;
        (expr::types(&key) == Some(Types::BYTES)
            && literal.is_ascii() && expr::types(&value) == Some(Types::BYTES))
            .then_some((key, value))
    }).collect()
}

/// Only observations common to all of the incoming ordered tables are valid.
pub(crate) fn common_header_reads<'a>(
    m: &mut Machine, hash: &Value, mut arms: impl Iterator<Item = &'a [(Value, Value)]> + Clone,
) {
    use crate::hash_read_facts::Key;
    use crate::native_postconditions;
    let find = |fields: &[(Value, Value)], name: &[u8], exact| {
        let arena = m.expressions.borrow();
        fields.iter().find(|(key, _)| {
            arena.literal_bytes(key).is_some_and(|bytes| {
                if exact { bytes == name } else { bytes.eq_ignore_ascii_case(name) }
            })
        }).cloned()
    };
    let arena = m.expressions.borrow();
    m.iterator_hash_reads.keys(hash, &arena, arms.clone().flatten().map(|(key, _)| key));
    let first = arms.next().expect("incoming Rack response headers");
    // Exact reads use ordinary Hash key equality; folded Content-Type below
    // also observes the key object and the order of entries.
    m.iterator_hash_reads.observe(hash.clone(), Key::AsciiHeaderKeys, false, Value::Bool(true));
    for (key, value) in first.iter().take(crate::hash_read_facts::Facts::KEY_LIMIT) {
        let Some(literal) = native_postconditions::Key::from_value(&arena, key) else { continue };
        let native_postconditions::Key::Bytes(bytes) = &literal else { continue };
        if arms.clone().all(|fields| find(fields, bytes, true).as_ref().map(|(_, v)| v) == Some(value)) {
            m.iterator_hash_reads.observe(hash.clone(), Key::Literal(literal), false, value.clone());
        }
    }
    drop(arena);
    let folded = find(first, b"content-type", false);
    if arms.all(|fields| find(fields, b"content-type", false) == folded) {
        let pair = folded.map_or(Value::Nil, |(key, value)| Value::Sequence(vec![key, value].into()));
        m.iterator_hash_reads.observe(hash.clone(), Key::RackContentType, false, pair);
    }
}

pub(crate) fn frame_options_receiver(m: &Machine) -> Option<Value> {
    let frame = m.stack.last()?;
    if frame.entry.as_deref() != Some("Rack::Protection::FrameOptions#call") {
        return None;
    }
    let Value::Saved(id) = frame.receiver else { return None };
    let object = m.world.objects.get(&id)?;
    if object["class"] != "Rack::Protection::FrameOptions"
        || object["ivars"].get(FRAME_OPTIONS).is_some()
    {
        return None;
    }
    crate::saved_instance::writable(&m.world, &m.state, id).ok()?;
    Some(frame.receiver.clone())
}

pub(crate) fn frame_options_value(m: &Machine, receiver: &Value) -> Option<(Value, Value)> {
    use crate::instance_projection::{slot_presence, slot_value};
    let binding = m.state.world_ivars.get(receiver).and_then(|fields| fields.get(FRAME_OPTIONS));
    let result = binding.map_or((Value::Nil, Value::Bool(false)), |value| {
        (m.resolve(slot_value(value)), m.resolve(&slot_presence(value)))
    });
    (expr::types(&result.0)?.subset(Types::OPTIONAL_BYTES) && expr::types(&result.1)? == Types::BOOL)
        .then_some(result)
}

pub(crate) fn bind_frame_options(m: &mut Machine, receiver: Value, value: Value, present: Value) {
    let fields = m.state.world_ivars.entry(receiver).or_default();
    if let Some(binding) = crate::instance_projection::slot(value, present) {
        fields.insert(FRAME_OPTIONS.into(), binding);
    } else {
        fields.shift_remove(FRAME_OPTIONS);
    }
}

pub(crate) fn receive_frame_options(m: &mut Machine, receiver: Value, result: &Value) {
    let mut arena = m.expressions.borrow_mut();
    let mut field = |index, types| arena.fresh(Expr::ResponseField {
        packed: result.clone(), index, encoding: None, literal: None,
    }, types);
    let value = field(0, Types::OPTIONAL_BYTES);
    let present = field(1, Types::BOOL);
    drop(arena);
    crate::runtime_hashes::mark_escape(m, &value);
    bind_frame_options(m, receiver, value, present);
}

/// Return the current memoized String and its presence while restoring the
/// input field for the comparison of all other effects.
pub(crate) fn restore_frame_options(
    entry: &crate::state::State, m: &mut Machine, receiver: &Value,
) -> Option<(Value, Value)> {
    let result = frame_options_value(m, receiver)?;
    let initial = entry.world_ivars.get(receiver);
    let Some(mut current) = m.state.world_ivars.get(receiver).cloned() else {
        return Some(result);
    };
    if let Some(value) = initial.and_then(|fields| fields.get(FRAME_OPTIONS)) {
        current.insert(FRAME_OPTIONS.into(), value.clone());
    } else {
        current.shift_remove(FRAME_OPTIONS);
    }
    if current.is_empty() && initial.is_none() {
        m.state.world_ivars.remove(receiver);
    } else {
        m.state.world_ivars.insert(receiver.clone(), current);
    }
    Some(result)
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Field {
    encoding: Option<Encoding>,
    literal: Option<Rc<Vec<u8>>>,
    frozen: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Shape {
    headers: Vec<(Field, Field)>,
    body: Vec<Field>,
}

/// The continuation starts just before the actual downstream app is called.
pub(crate) fn continuation(record: &Record) -> Option<usize> {
    use Opcode::*;
    let ops = [
        Enter, Move, SendSelf, JumpIf, Move, SendSelf, Move, SendSelf, Move, Move,
        JumpIf, SendSelfZero, Move, Send, Return,
    ];
    if !record.children.is_empty() || !record.catch_handlers.is_empty()
        || record.instructions.len() != ops.len()
        || !record.instructions.iter().zip(ops).all(|(ins, op)| ins.op == op)
        || record.symbols != ["accepts?", "instrument", "react", "app", "call"]
    {
        return None;
    }
    let args = [
        &[262144][..], &[5, 1], &[4, 0, 1], &[4, 17], &[5, 1], &[4, 1, 1], &[5, 1],
        &[4, 2, 1], &[3, 4], &[4, 3], &[4, 10], &[4, 3], &[5, 1], &[4, 4, 1], &[4],
    ];
    if !record.instructions.iter().zip(args).all(|(ins, args)| ins.args.as_ref() == args) {
        return None;
    }
    let flow = Flow::decode(record);
    (flow.valid && flow.targets[3] == Some(9) && flow.targets[10] == Some(14)).then_some(11)
}

fn plain_body(record: &Record, ops: &[(Opcode, &[i64])], symbols: &[&str]) -> bool {
    record.children.is_empty() && record.catch_handlers.is_empty()
        && record.symbols == symbols && record.instructions.len() == ops.len()
        && record.instructions.iter().zip(ops).all(|(ins, (op, args))| {
            ins.op == *op && ins.args.as_ref() == *args && ins.aot_jump_target.is_none()
                && ins.core_fixed.is_none() && ins.core_operation.is_none()
        })
}

fn downcase_key_body(record: &Record) -> bool {
    use Opcode::*;
    let ops: &[(Opcode, &[i64])] = &[
        (Enter, &[262144]), (Move, &[3, 1]), (GetConstant, &[4, 0]), (Send, &[3, 1, 1]),
        (JumpNot, &[3, 23]), (GetConstant, &[3, 2]), (Move, &[4, 1]), (Send, &[3, 3, 1]),
        (JumpIf, &[3, 6]), (Move, &[3, 1]), (SendZero, &[3, 4]), (Jump, &[3]),
        (Move, &[3, 1]), (Return, &[3]),
    ];
    if record.nregs < 5 || !plain_body(record, ops, &["String", "is_a?", "KNOWN_HEADERS", "[]", "downcase"]) {
        return false;
    }
    let flow = Flow::decode(record);
    flow.valid && flow.targets[4] == Some(12) && flow.targets[8] == Some(11)
        && flow.targets[11] == Some(13)
}

fn header_getter_body(record: &Record) -> bool {
    use Opcode::*;
    let ops: &[(Opcode, &[i64])] = &[
        (Enter, &[262144]), (Move, &[5, 1]), (SendSelf, &[4, 0, 1]),
        (Move, &[5, 2]), (Super, &[3, 1]), (Return, &[3]),
    ];
    record.nregs >= 6 && plain_body(record, ops, &["downcase_key"])
}

fn header_setter_body(record: &Record) -> bool {
    use Opcode::*;
    let ops: &[(Opcode, &[i64])] = &[
        (Enter, &[524288]), (GetConstant, &[5, 0]), (Move, &[6, 1]), (Send, &[5, 1, 1]),
        (JumpIf, &[5, 9]), (Move, &[5, 1]), (SendZero, &[5, 2]), (SendZero, &[5, 3]),
        (Move, &[6, 2]), (Move, &[7, 3]), (Super, &[4, 2]), (Return, &[4]),
    ];
    if record.nregs < 8 || !plain_body(record, ops, &["KNOWN_HEADERS", "[]", "downcase", "freeze"]) {
        return false;
    }
    let flow = Flow::decode(record);
    flow.valid && flow.targets[4] == Some(8)
}

/// Reuse only the table-hit arm. The Ruby miss arm allocates a new String.
pub(crate) fn canonical_header_key(machine: &mut Machine, rid: u64, key: &Value) -> Option<Value> {
    known_header_key(machine, rid, key, false)
}

fn known_header_key(machine: &mut Machine, rid: u64, key: &Value, setter: bool) -> Option<Value> {
    if machine.native_frame.is_some() || crate::expr::types(key) != Some(Types::BYTES) {
        return None;
    }
    let cached = machine.pure_summaries.borrow().rack_header_tables.get(&rid).cloned();
    let table = match cached {
        Some(table) => table,
        None => {
            let table = machine.records.get(&rid).cloned().and_then(|record| {
                if setter {
                    header_setter_body(&record).then_some(())?;
                } else {
                    downcase_key_body(&record).then_some(())?;
                    if machine.world.resolve_constant(rid, "String", None).ok()? != Value::Class("String".into()) {
                        return None;
                    }
                    crate::dynamic::verify(machine, "String", "is_a?", false).ok()?;
                }
                machine.world.resolve_constant(rid, "KNOWN_HEADERS", None).ok()
            });
            machine.pure_summaries.borrow_mut().rack_header_tables.insert(rid, table.clone());
            table
        }
    }?;
    let value = machine.saved_hash_lookup(&table, key, false).ok()??;
    (value.truth_known() == Some(true)).then_some(value)
}

/// Resolve only the hit arm of the original accessors before invoking Hash's implementation.
pub(crate) fn header_access(
    machine: &mut Machine, rid: u64, entry: &str, args: &[Value],
) -> Option<(&'static str, Vec<Value>)> {
    const OWNER: &str = "Rack::Headers";
    let (selector, key, value) = match (entry, args) {
        ("Rack::Headers#[]", [key]) => ("[]", key, None),
        ("Rack::Headers#delete", [key]) => ("delete", key, None),
        ("Rack::Headers#[]=" | "Rack::Headers#store", [key, value]) => ("[]=", key, Some(value)),
        _ => return None,
    };
    let definition = machine.world.snapshot["method_definition_names"][entry].as_str();
    if definition.unwrap_or(entry.strip_prefix("Rack::Headers#")?) != selector {
        return None;
    }
    let chain = machine.world.ancestor_chain(OWNER).ok()?;
    let rest = chain.get(1..)?;
    if rest.first()?.as_str() != "Hash"
        || machine.world.lookup(OWNER, selector, true, true, true, Some(rest)).ok()?.is_some()
        || crate::dynamic::verify(machine, "Hash", selector, true).is_err()
    {
        return None;
    }
    let normalized = if value.is_some() {
        known_header_key(machine, rid, key, true)?
    } else {
        if !header_getter_body(machine.records.get(&rid)?) {
            return None;
        }
        let (callee, closure, entry) = machine.world.lookup(OWNER, "downcase_key", true, true, false, None).ok()??;
        if !closure.is_null() || entry != "Rack::Headers#downcase_key" {
            return None;
        }
        canonical_header_key(machine, callee, key)?
    };
    if selector == "delete"
        && (machine.world.owner(&normalized, &machine.state).as_deref() != Ok("String")
            || crate::dynamic::verify(machine, OWNER, "__delete", true).is_err())
    {
        return None;
    }
    let mut args = vec![normalized];
    args.extend(value.cloned());
    Some((selector, args))
}

/// Check the exact Ruby readers used by the JsonCsrf predicate.
pub(crate) fn content_type_lookup(machine: &mut Machine, class: &str) -> bool {
    if crate::dynamic::verify(machine, "Hash", "[]", false).is_err() {
        return false;
    }
    if class == "Hash" {
        return true;
    }
    let mut record = |selector, implicit| {
        let (rid, closure, key) = machine.world.lookup(class, selector, implicit, true, false, None)
            .ok()??;
        if !closure.is_null() || key != format!("Rack::Headers#{selector}") {
            return None;
        }
        machine.records.get(&rid).cloned()
    };
    let lookup = record("[]", false).is_some_and(|record| header_getter_body(&record));
    let downcase = record("downcase_key", true).is_some_and(|record| downcase_key_body(&record));
    lookup && downcase
        && machine.world.ancestor_chain(class).is_ok_and(|chain| chain.get(1).is_some_and(|name| name == "Hash"))
        && crate::dynamic::verify(machine, "String", "downcase", false).is_ok()
}

fn bytes(machine: &Machine, value: &Value) -> Result<(Field, Value), Failure> {
    let value = machine.resolve(value);
    if expr::types(&value) != Some(Types::BYTES) {
        return Err("native Rack field needs a represented String".into());
    }
    let arena = machine.expressions.borrow();
    let field = Field {
        encoding: arena.encoding(&value),
        literal: arena.literal_bytes(&value).map(Rc::new),
        frozen: crate::return_region::frozen_result(&arena, &value, &machine.state),
    };
    Ok((field, value))
}

pub(crate) fn pack(
    machine: &Machine, result: &Value, saved_strings: &[Value],
) -> Result<(Shape, Value), Failure> {
    let tuple = machine.state.object(result)?;
    let [status, headers, body] = tuple.data.as_slice() else {
        return Err("native Rack response needs a three-element Array".into());
    };
    let headers = machine.state.object(headers)?;
    let body = machine.state.object(body)?;
    if tuple.class != "Array" || headers.class != "Hash" || body.class != "Array"
        || !tuple.ivars.is_empty() || !headers.ivars.is_empty() || !body.ivars.is_empty()
        || headers.default != Value::Nil
        || expr::types(&machine.resolve(status)) != Some(Types::INT)
        || tuple.data.iter().skip(1).chain(std::iter::once(result)).any(|value| {
            value.local().is_ok_and(|id| machine.state.frozen.contains(&id)
                || machine.state.runtime_hashes.contains_key(&id))
        })
    {
        return Err("native Rack response needs fresh plain collections".into());
    }
    let mut fields = Vec::new();
    let mut items = vec![machine.resolve(status)];
    for (key, value) in &headers.pairs {
        let (key_field, key) = bytes(machine, key)?;
        let (value_field, value) = bytes(machine, value)?;
        if key_field.literal.is_none() || saved_strings.contains(&key) || saved_strings.contains(&value) {
            return Err("native Rack header needs a known key and local String references".into());
        }
        fields.push((key_field, value_field));
        items.extend([key, value]);
    }
    let mut chunks = Vec::new();
    for item in &body.data {
        let (field, value) = bytes(machine, item)?;
        if saved_strings.contains(&value) {
            return Err("native Rack body aliases a saved String".into());
        }
        chunks.push(field);
        items.push(value);
    }
    let packed = machine.expressions.borrow_mut().fresh(Expr::ArrayLiteral { items }, Types::ARRAY);
    Ok((Shape { headers: fields, body: chunks }, packed))
}

impl Shape {
    pub(crate) fn unpack(&self, machine: &mut Machine, packed: &Value) -> Result<Value, Failure> {
        let status = machine.expressions.borrow_mut().fresh(
            Expr::ResponseField { packed: packed.clone(), index: 0, encoding: None, literal: None }, Types::INT,
        );
        let mut index = 1;
        let mut next = |field: &Field| {
            let value = machine.expressions.borrow_mut().fresh(
                Expr::ResponseField {
                    packed: packed.clone(), index, encoding: field.encoding, literal: field.literal.clone(),
                }, Types::BYTES,
            );
            index += 1;
            if field.frozen {
                machine.state.frozen_bytes.insert(value.clone());
            }
            machine.expressions.borrow_mut().note_string_escape(&value);
            machine.state.escaped_bytes.insert(value.clone());
            value
        };
        let pairs = self.headers.iter().map(|(key, value)| (next(key), next(value))).collect();
        let chunks = self.body.iter().map(next).collect();
        let (headers, state) = machine.state.allocate("Hash", "Hash", Default::default(), vec![]);
        let state = state.update(&headers, |object| object.pairs = pairs)?;
        let (body, state) = state.allocate("Array", "Array", Default::default(), chunks);
        let (response, state) = state.allocate("Array", "Array", Default::default(), vec![status, headers, body]);
        machine.state = state;
        Ok(response)
    }
}
