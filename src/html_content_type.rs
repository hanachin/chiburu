//! Reuse the checked Regexp slice in Rack's HTML response classification.
use crate::{
    builtins::Failure,
    expr::{self, Expr, Types},
    machine::{Machine, Step},
    opcode::Opcode,
    value::Value,
};

/// The pinned Enumerable#detect returns the first yielded pair. Resolve the
/// checked predicate from literal ASCII keys while retaining the original value.
pub(crate) fn detect(
    machine: &mut Machine, receiver: &Value, block: &Value, destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some(frame) = machine.stack.last() else { return Ok(None) };
    let Value::Block { rid, frame: home, strict: false, .. } = block else { return Ok(None) };
    if frame.entry.as_deref() != Some("Rack::Protection::Base#html?")
        || frame.frame != Value::Local(*home)
        || !frame.record.children.contains(rid)
    {
        return Ok(None);
    }
    let record = &machine.records[rid];
    use Opcode::*;
    let ops = [Enter, Move, SendZero, StringLiteral, Send, Return];
    let args = [&[524288][..], &[4, 1], &[4, 0], &[5, 0], &[4, 1, 1], &[4]];
    if !record.children.is_empty() || !record.catch_handlers.is_empty()
        || record.instructions.len() != ops.len()
        || record.symbols != ["downcase", "=="]
        || record.pool.first().and_then(|item| item["bytes"].as_str()) != Some("636f6e74656e742d74797065")
        || !record.instructions.iter().zip(ops).zip(args).all(|((ins, op), args)| {
            ins.op == op && ins.args.as_ref() == args
        })
    {
        return Ok(None);
    }
    let Ok(id) = receiver.local() else { return Ok(None) };
    let Some(object) = machine.state.heap.get(&id) else { return Ok(None) };
    if object.kind != "Hash" || !matches!(object.class.as_str(), "Hash" | "Rack::Headers") {
        return Ok(None);
    }
    let class = object.class.clone();
    let hash = machine.state.runtime_hashes.get(&id).cloned();
    if hash.is_some() && (!only_reads_content_type(frame.record.as_ref(), frame.pc)
        || frame.flow.targets[5] != Some(8))
    {
        return Ok(None);
    }
    for (owner, selector, implicit) in [
        (class.as_str(), "detect", false),
        (class.as_str(), "each", true),
        ("String", "downcase", false),
        ("String", "==", false),
        ("Array", "__svalue", false),
        ("Array", "last", false),
    ] {
        if crate::dynamic::verify(machine, owner, selector, implicit).is_err() {
            return Ok(None);
        }
    }
    let found = if let Some(hash) = hash {
        use crate::hash_read_facts::Key;
        match machine.iterator_hash_reads.get(&hash, &Key::RackContentType, false).cloned() {
            Some(Value::Sequence(pair)) => Some(pair.as_ref().clone()),
            Some(result) => return crate::arrays::returning(machine, result, destination),
            None if machine.iterator_hash_reads.get(&hash, &Key::AsciiHeaderKeys, false) == Some(&Value::Bool(true)) =>
                return find_runtime_pair(machine, hash, destination),
            None => return Ok(None),
        }
    } else {
        let mut found = None;
        let arena = machine.expressions.borrow();
        for (key, value) in &machine.state.heap[&id].pairs {
            let key = machine.resolve(key);
            if expr::types(&key) != Some(Types::BYTES) {
                return Ok(None);
            }
            let Some(text) = arena.literal_bytes(&key).filter(|text| text.is_ascii()) else {
                return Ok(None);
            };
            if text.eq_ignore_ascii_case(b"content-type") {
                found = Some(vec![key, value.clone()]);
                break;
            }
        }
        found
    };
    let value = if let Some(pair) = found {
        let (value, state) = machine.state.allocate("Array", "Array", Default::default(), pair);
        machine.state = state;
        value
    } else {
        Value::Nil
    };
    crate::arrays::returning(machine, value, destination)
}

fn find_runtime_pair(machine: &mut Machine, hash: Value, destination: usize) -> Result<Option<Step>, Failure> {
    let (event, result) = {
        let mut arena = machine.expressions.borrow_mut();
        if !crate::runtime_hashes::value_domain(&arena, &hash).subset(Types::OPTIONAL_BYTES) {
            return Ok(None);
        }
        let event = arena.nodes.len() as u32;
        let result = arena.fresh(Expr::HandlerValue {
            event, field: 0, joined_string: false, shared_heap_read: false, encoding: None, modes: None,
            element: Some((Types::OPTIONAL_BYTES, None)),
        }, Types::ARRAY.union(Types::NIL));
        (event, result)
    };
    machine.iterator_hash_reads.observe(hash.clone(), crate::hash_read_facts::Key::RackContentType, false, result.clone());
    machine.reload()?;
    let frame = machine.stack.last_mut().ok_or("missing Rack header continuation")?;
    frame.registers[destination] = result;
    frame.pc += 1;
    Ok(Some(Step::IteratorHash(crate::runtime_hashes::Action::FindContentType { event, hash })))
}

fn only_reads_content_type(record: &crate::flow::Record, pc: usize) -> bool {
    use Opcode::*;
    let ops: &[(Opcode, &[i64])] = &[
        (Move, &[3, 4]), (JumpIf, &[4, 4]), (LoadFalse, &[4]), (Return, &[4]),
        (SendSelfZero, &[4, 1]), (LoadSymbol, &[5, 2]), (Send, &[4, 3, 1]),
        (Move, &[5, 3]), (SendZero, &[5, 4]),
    ];
    pc == 3 && record.children.len() == 1 && record.catch_handlers.is_empty()
        && record.symbols.get(4).is_some_and(|symbol| symbol == "last")
        && record.instructions.get(4..13).is_some_and(|instructions| {
            instructions.iter().zip(ops).all(|(ins, (op, args))| {
                ins.op == *op && ins.args.as_ref() == *args && ins.aot_jump_target.is_none()
            })
        })
        && Span::source(record, 13).is_some()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Span {
    pub start: usize,
    pub end: usize,
    pub subject: usize,
    pub result: usize,
    pub membership: bool,
}

impl Span {
    pub(crate) fn at(machine: &Machine) -> Option<Self> {
        let frame = machine.stack.last()?;
        if frame.entry.as_deref() != Some("Rack::Protection::Base#html?")
            || frame.closure != Value::Nil
            || frame.block != Value::Nil
            || !frame.record.catch_handlers.is_empty()
            || !frame.handled.is_empty()
            || !frame.exception_contexts.is_empty()
        {
            return None;
        }
        Self::source(&frame.record, frame.pc)
    }

    fn source(record: &crate::flow::Record, start: usize) -> Option<Self> {
        let [source, flags, token, regexp, slice, include, ret] =
            record.instructions.get(start..)?
        else {
            return None;
        };
        let selector = |index: i64| record.symbols.get(usize::try_from(index).ok()?);
        if source.op != Opcode::StringLiteral || !matches!(source.args.as_ref(), [7, _])
            || flags.op != Opcode::LoadI0 || flags.args.as_ref() != [8]
            || token.op != Opcode::StringLiteral || !matches!(token.args.as_ref(), [9, _])
            || regexp.op != Opcode::SendSelf
            || !matches!(regexp.args.as_ref(), [6, name, 3] if selector(*name)
                .is_some_and(|name| name.starts_with("__chiburu_regexp_literal_")))
            || slice.op != Opcode::Send
            || !matches!(slice.args.as_ref(), [5, name, 1] if selector(*name).is_some_and(|s| s == "[]"))
            || include.op != Opcode::Send
            || !matches!(include.args.as_ref(), [4, name, 1] if selector(*name).is_some_and(|s| s == "include?"))
            || ret.op != Opcode::Return || ret.args.as_ref() != [4]
        {
            return None;
        }
        Some(Self { start, end: start + 5, subject: 5, result: 5, membership: false })
    }
}
