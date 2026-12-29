//! Core operations on lexical Proc values.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    machine::{Machine, Step},
    opcode::Opcode,
    value::Value,
};

type R<T> = Result<T, Failure>;

pub(crate) fn construct(
    m: &mut Machine, target: &str, args: &[Value], block: &Value, keywords: &[(Value, Value)],
    destination: usize,
) -> R<Step> {
    if !args.is_empty() || !keywords.is_empty() || *block == Value::Nil {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    }
    let proc = copy(m, block, None, target)?;
    if let Some((rid, closure, entry)) = m.world.lookup(target, "initialize", true, true, true, None)? {
        let closure = m.saved_closure(&closure, rid, &proc, true)?;
        return Ok(Step::Construct(crate::machine::Call {
            rid, receiver: proc.clone(), args: vec![], closure, block: proc,
            entry: Some(entry), keywords: vec![], destination,
        }));
    }
    verify(m, target, "initialize", true)?;
    returning(m, proc, destination)?.ok_or_else(|| "Proc construction continuation missing".into())
}

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value],
    block: &Value, implicit: bool, destination: usize,
) -> R<Option<Step>> {
    if name == "to_proc" && matches!(receiver, Value::Symbol(_)) {
        verify(m, owner, name, implicit)?;
        if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
        let rid = symbol_to_proc_body(m)?;
        return Ok(Some(Step::Call(crate::machine::Call { rid, receiver: receiver.clone(),
            args: vec![], closure: Value::Nil, block: block.clone(), keywords: vec![],
            entry: Some("Symbol#to_proc".into()), destination })));
    }
    if matches!(name, "lambda" | "proc") && implicit {
        verify(m, owner, name, true)?;
        if !args.is_empty() || *block == Value::Nil {
            return Err(Failure::Ruby(Value::error("ArgumentError")));
        }
        if name == "proc" {
            return returning(m, block.clone(), destination);
        }
        let proc = match block {
            Value::Block { strict: true, .. } => block.clone(),
            _ => {
                let class = m.world.owner(block, &m.state)?;
                copy(m, block, Some(true), &class)?
            }
        };
        return returning(m, proc, destination);
    }
    let Value::Block { rid, frame, strict, copy, .. } = receiver else { return Ok(None) };
    if matches!(name, "<<" | ">>" | "curry") {
        verify(m, owner, name, implicit)?;
        let entry = format!("Proc#{name}");
        let rid = crate::iteration::selected_body(m, owner, &entry, 0)?;
        return Ok(Some(Step::Call(crate::machine::Call { rid, receiver: receiver.clone(), args: args.to_vec(),
            closure: Value::Nil, block: block.clone(), entry: Some(entry), keywords: vec![], destination })));
    }
    let value = match (name, args) {
        ("hash", []) => crate::opaque_identity::proc_hash(receiver),
        ("arity", []) => Value::int(arity(m, *rid, *strict)?),
        ("parameters", []) => parameters(m, *rid, *strict)?,
        ("source_location", []) => source_location(m, *rid),
        ("inspect" | "to_s", []) => {
            let address = copy.map_or_else(|| format!("{frame:x}{rid:016x}"), |id| format!("{id:x}"));
            crate::machine::edits::read_position(*rid);
            let source = &m.world.records[rid]["source_location"];
            let file = source[0].as_str().unwrap_or("-");
            let line = source[1].as_u64().map_or_else(|| "-".into(), |line| line.to_string());
            let kind = if *strict { " (lambda)" } else { "" };
            let text = format!("#<Proc:0x{address} {file}:{line}{kind}>");
            m.expressions.borrow_mut().fresh_copy(Value::text(&text))
        }
        ("lambda?", []) => Value::Bool(*strict),
        ("to_proc", []) => receiver.clone(),
        ("==" | "eql?", [other]) => Value::Bool(same_body_environment(receiver, other)),
        ("hash" | "arity" | "parameters" | "source_location" | "inspect" | "to_s" | "lambda?" | "to_proc" | "==" | "eql?", _) =>
            return Err(Failure::Ruby(Value::error("ArgumentError"))),
        _ => return Ok(None),
    };
    verify(m, owner, name, implicit)?;
    returning(m, value, destination)
}

fn enter_spec(m: &Machine, rid: u64) -> R<i64> {
    Ok(m.records.get(&rid).ok_or("Proc body missing")?.instructions.first()
        .filter(|ins| ins.op == Opcode::Enter).and_then(|ins| ins.args.first()).copied().unwrap_or(0))
}

pub(crate) fn arity(m: &Machine, rid: u64, strict: bool) -> R<i64> {
    let spec = enter_spec(m, rid)?;
    let minimum = ((spec >> 18) & 31) + ((spec >> 7) & 31);
    let rest = spec & (1 << 12) != 0;
    let optional = spec & (31 << 13) != 0;
    Ok(if rest || strict && optional { -minimum - 1 } else { minimum })
}

pub(crate) fn parameters(m: &mut Machine, rid: u64, strict: bool) -> R<Value> {
    let spec = enter_spec(m, rid)? as usize;
    let Some(names) = m.world.records[&rid]["local_names"].as_array() else {
        return Ok(crate::method_value::array(m, vec![]));
    };
    let required = if strict { "req" } else { "opt" };
    let counts = [(required, (spec >> 18) & 31), ("opt", (spec >> 13) & 31),
        ("rest", (spec >> 12) & 1), (required, (spec >> 7) & 31),
        ("keyrest", (spec >> 1) & 1), ("block", spec & 1), ("key", (spec >> 2) & 31)];
    let maximum: usize = counts.iter().map(|(_, count)| count).sum();
    let symbols = names.iter().map(|name| name.as_str().map(|s| Value::Symbol(s.into()))).collect::<Vec<_>>();
    let mut index = 0;
    let mut positional = Vec::new();
    let mut trailing = Vec::new();
    for (kind, count) in counts {
        for _ in 0..count {
            let mut fields = vec![Value::Symbol(kind.into())];
            if index < maximum {
                fields.extend(symbols.get(index).cloned().flatten());
            }
            if kind == "block" {
                fields.extend(symbols.get(index + 1).cloned().flatten());
            }
            index += 1;
            let row = crate::method_value::array(m, fields);
            if matches!(kind, "block" | "keyrest") { trailing.push(row); }
            else { positional.push(row); }
        }
        if kind == "block" && count == 0 { index += 1; }
    }
    positional.extend(trailing);
    Ok(crate::method_value::array(m, positional))
}

pub(crate) fn source_location(m: &mut Machine, rid: u64) -> Value {
    crate::machine::edits::read_position(rid);
    let row = &m.world.records[&rid]["source_location"];
    if let (Some(file), Some(line)) = (row[0].as_str(), row[1].as_i64()) {
        let file = m.expressions.borrow_mut().fresh_copy(Value::text(file));
        return crate::method_value::array(m, vec![file, Value::int(line)]);
    }
    Value::Nil
}

// Captures without Symbol#to_proc use the mruby 4.0.0 mrblib/symbol.rb
// bytecode. Its lambda follows the normal Proc, keyword, block and send paths.
fn symbol_to_proc_body(m: &mut Machine) -> R<u64> {
    if let Some(id) = m.world.snapshot["core_methods"]["Symbol#to_proc"].as_u64() { return Ok(id); }
    if let Some(id) = m.symbol_to_proc_record { return Ok(id); }
    let method = m.generated_code.borrow_mut().synthetic(m, crate::generated_code::Synthetic::SymbolProc, 2)?;
    let block = method + 1;
    let records: [serde_json::Value; 2] = serde_json::from_str(include_str!("contracts/symbol_to_proc.json"))
        .map_err(|error| error.to_string())?;
    for (mut row, id) in records.into_iter().zip([method, block]) {
        row["id"] = id.into();
        if id == method { row["children"] = serde_json::json!([block]); }
        let record = serde_json::from_value(row.clone()).map_err(|error| error.to_string())?;
        m.world.records.insert(id, std::rc::Rc::new(row));
        m.records.insert(id, std::rc::Rc::new(record));
    }
    m.symbol_to_proc_record = Some(method);
    Ok(method)
}

pub(crate) fn expand_symbol_block(m: &mut Machine, block: Value) -> R<Value> {
    if !matches!(block, Value::Symbol(_)) {
        return Ok(block);
    }
    verify(m, "Symbol", "to_proc", false)?;
    let rid = symbol_to_proc_body(m)?;
    m.known_callback(crate::machine::Call {
        rid, receiver: block, args: vec![], closure: Value::Nil, block: Value::Nil,
        entry: Some("Symbol#to_proc".into()), keywords: vec![], destination: 0,
    })
}

fn copy(m: &mut Machine, block: &Value, strict: Option<bool>, class: &str) -> R<Value> {
    let Value::Block { rid, receiver, frame, incoming, strict: original, .. } = block else {
        return Err("Proc construction needs a lexical block".into());
    };
    let (identity, state) = m.state.allocate(class, "ProcIdentity", Default::default(), vec![]);
    m.state = state;
    Ok(Value::Block {
        rid: *rid, receiver: receiver.clone(), frame: *frame, incoming: incoming.clone(),
        strict: strict.unwrap_or(*original), copy: Some(identity.local()?),
    })
}

pub(crate) fn same_body_environment(left: &Value, right: &Value) -> bool {
    matches!((left, right), (Value::Block { rid, frame, .. }, Value::Block { rid: other, frame: env, .. })
        if rid == other && frame == env)
}

pub(crate) fn break_target(parent: &Value, passed: &Value, target: &Value) -> bool {
    matches!(target, Value::Block { frame, .. } if *parent == Value::Local(*frame))
        && same_body_environment(passed, target)
}

pub(crate) fn block_given(m: &Machine) -> R<bool> {
    let current = m.stack.last().ok_or("block presence frame missing")?;
    if current.entry.is_some() {
        return Ok(current.block != Value::Nil);
    }
    let Value::Block { frame, .. } = &current.closure else {
        return Ok(current.block != Value::Nil);
    };
    let mut parent = Value::Local(*frame);
    let mut seen = std::collections::HashSet::new();
    while let Value::Local(id) = parent {
        if !seen.insert(id) {
            return Err("block presence has a cyclic lexical environment".into());
        }
        let environment = m.state.object(&parent)?;
        if let Some(Value::Bool(given)) = environment.ivars.get("method_block_given") {
            return Ok(*given);
        }
        parent = environment.ivars.get("parent").cloned().unwrap_or(Value::Nil);
    }
    Ok(false)
}

pub(crate) fn coerce_block(m: &mut Machine, block: Value) -> R<Value> {
    if matches!(block, Value::Nil | Value::Block { .. } | Value::Symbol(_))
        || crate::native_blocks::opaque(&block)
    {
        return Ok(block);
    }
    let owner = m.world.owner(&block, &m.state)?;
    if matches!(owner.as_str(), "Method" | "Proc") {
        return Ok(block);
    }
    let Some((rid, closure, entry)) = m.world.lookup(&owner, "to_proc", true, true, true, None)? else {
        if crate::reflection::presence(&m.world, &owner, "to_proc")?.0 {
            return Err("block conversion needs a represented to_proc".into());
        }
        return Err(Failure::Ruby(Value::error("TypeError")));
    };
    let closure = m.saved_closure(&closure, rid, &block, true)?;
    let converted = m.known_callback(crate::machine::Call {
        rid, receiver: block, args: vec![], closure, block: Value::Nil,
        entry: Some(entry), keywords: vec![], destination: 0,
    })?;
    if !matches!(converted, Value::Block { .. }) {
        return Err(Failure::Ruby(Value::error("TypeError")));
    }
    Ok(converted)
}
