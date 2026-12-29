//! Continue the admitted Rack adapter at the return of @app.call.
use crate::{
    application::{Response, ResponseBody, ResponseHeaders},
    builtins::Failure,
    expr::{self, Types},
    ids::NodeId,
    machine::{Call, Completion, Machine, Step},
    opcode::Opcode,
    plan::{Node, Plan},
    value::Value,
    wit_values::HeaderValue,
};

const ADAPTER: &str = "Host::Rack::Application#call";
const CODEC: &str = "Host::Rack::ApplicationCodec";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Mode {
    Direct,
    Adapter { header_each: usize, headers: Option<NodeId> },
    Encoded(NodeId),
}

/// Native functions and iterator bodies inherit request inputs but return Ruby values.
pub(crate) fn mode(m: &Machine) -> Option<Mode> {
    match m.entry_result {
        Some(crate::application::EntryResult::Rack(mode)) if m.at_entry() => Some(mode),
        _ => None,
    }
}

pub(crate) fn finish(
    plan: &mut Plan, slot: NodeId, mut m: Machine, mode: Mode, completion: Completion,
) -> Result<(), Failure> {
    if !m.effects.is_empty() {
        return Err("application effects not lowered".into());
    }
    if let Completion::Return(_) = &completion {
        match mode {
            Mode::Encoded(event) => {
                plan.nodes[slot.0 as usize] = Node::RackResult(event);
                return Ok(());
            }
            Mode::Adapter { .. } => return Err("Rack adapter returned without encoding".into()),
            Mode::Direct => {}
        }
    }
    let responses = match completion {
        Completion::Return(value) => crate::response_values::normalize(&mut m, &value)?,
        Completion::Raise(_) => Vec::new(),
        Completion::Control(_) => return Err("unhandled application control transfer".into()),
    };
    let mut candidate = slot;
    for (checks, response) in responses {
        let mut leaf = candidate;
        let mut chain = Vec::with_capacity(checks.len());
        for test in checks {
            let yes = plan.push(Node::Response);
            chain.push((leaf, test, yes));
            leaf = yes;
        }
        plan.rack_responses.insert(leaf.0 as usize, Some(response));
        plan.nodes[leaf.0 as usize] = Node::Response;
        if chain.is_empty() {
            return Ok(());
        }
        let no = plan.push(Node::Response);
        for (at, test, yes) in chain {
            plan.nodes[at.0 as usize] = Node::Branch { test, yes, no };
        }
        candidate = no;
    }
    plan.rack_responses.insert(candidate.0 as usize, None);
    plan.nodes[candidate.0 as usize] = Node::Response;
    Ok(())
}

pub(crate) fn uncaught_error(m: &Machine) -> bool {
    mode(m) == Some(Mode::Direct) && m.effects.is_empty()
        && m.stack.iter().all(|frame| {
            frame.record.catch_handlers.is_empty() && frame.exception_contexts.is_empty()
                && !matches!(frame.return_to, crate::machine::ReturnTo::DefinedMethod(_))
        })
}

pub(crate) fn start(m: &mut Machine, response: &Value) -> Result<bool, Failure> {
    let response = m.materialize(response)?;
    let Ok(tuple) = m.state.object(&response) else {
        return Ok(false);
    };
    if tuple.kind != "Array" || tuple.data.len() != 3 {
        return Ok(false);
    }
    let body = m.resolve(&tuple.data[2]);
    if expr::types(&body) == Some(Types::ARRAY) {
        return Ok(false);
    }
    let owner = m.world.owner(&body, &m.state)?;
    let close = crate::reflection::presence(&m.world, &owner, "close")?.0
        || m.world.lookup(&owner, "respond_to_missing?", true, true, false, None)?.is_some();
    let custom_each = owner != "Array"
        && m.world.lookup(&owner, "each", false, true, false, None)?.is_some();
    if !close && !custom_each {
        return Ok(false);
    }
    let rid = m.world.snapshot["methods"][ADAPTER].as_u64().ok_or("Rack adapter record missing")?;
    let wrapper = m.world.snapshot["root_app_id"].as_u64().ok_or("Rack adapter receiver missing")?;
    let record = m.records.get(&rid).ok_or("Rack adapter record missing")?;
    // The admitted adapter and its child records are already pinned. Find the
    // register holding @app.call's result and resume at the following instruction.
    let (pc, result) = record.instructions.iter().enumerate().find_map(|(pc, ins)| {
        let [dst, selector, 1] = ins.args.as_ref() else { return None };
        (ins.op == Opcode::Send
            && record.symbols.get(*selector as usize).is_some_and(|name| name == "call"))
            .then_some((pc + 1, *dst as usize))
    }).ok_or("Rack application call continuation missing")?;
    let header_each = record.instructions.iter().enumerate().skip(pc).find_map(|(pc, ins)| {
        let [_, selector, 0] = ins.args.as_ref() else { return None };
        (ins.op == Opcode::SendBlock
            && record.symbols.get(*selector as usize).is_some_and(|name| name == "each"))
            .then_some(pc)
    }).ok_or("Rack adapter header iteration missing")?;
    m.enter(Call {
        rid,
        receiver: Value::Saved(wrapper),
        args: vec![],
        closure: Value::Nil,
        block: Value::Nil,
        entry: Some(ADAPTER.into()),
        keywords: vec![],
        destination: 0,
    })?;
    let frame = m.stack.last_mut().ok_or("Rack response continuation missing")?;
    frame.pc = pc;
    frame.registers[result] = response.clone();
    m.entry_result = Some(crate::application::EntryResult::Rack(Mode::Adapter { header_each, headers: None }));
    Ok(true)
}

pub(crate) fn snapshot_headers(
    m: &mut Machine,
    receiver: &Value,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some(Mode::Adapter { header_each, headers: None }) = mode(m) else { return Ok(None) };
    if !m.stack.last().is_some_and(|frame|
        frame.entry.as_deref() == Some(ADAPTER) && frame.pc == header_each)
    {
        return Ok(None);
    }
    let Value::Local(id) = receiver else { return Ok(None) };
    let Some(hash) = m.state.runtime_hashes.get(id).cloned() else { return Ok(None) };
    let owner = m.world.owner(receiver, &m.state)?;
    if expr::types(&hash) != Some(Types::HASH)
        || !m.world.ancestors(&owner)?.iter().any(|class| class == "Hash")
        || !crate::exception_union::intrinsic(m, &owner, "each", false)?
        || !crate::runtime_hashes::value_domain(&m.expressions.borrow(), &hash).subset(Types::OPTIONAL_BYTES)
    {
        return Err("response runtime headers need a plain Hash".into());
    }
    crate::dynamic::verify(m, &owner, "each", false)?;
    for owner in ["String", "NilClass"] {
        crate::dynamic::verify(m, owner, "is_a?", false)?;
    }
    Ok(Some(Step::RackHeaders(hash, destination)))
}

pub(crate) fn raise(class: &str, message: &str) -> Completion {
    Completion::Raise(Value::Error {
        class: class.into(),
        message: Box::new(Value::text(message)),
        identity: Box::new(Value::Nil),
        backtrace: Box::new(Value::Nil),
        cause: Box::new(Value::Nil),
        cause_explicit: false,
    })
}

pub(crate) fn encode(
    m: &Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some(Mode::Adapter { headers, .. }) = mode(m) else { return Ok(None) };
    if *receiver != Value::Class(CODEC.into())
        || name != "encode"
        || m.stack.last().and_then(|frame| frame.entry.as_deref()) != Some(ADAPTER)
    {
        return Ok(None);
    }
    let [record] = args else { return Err("Rack response encoder arity changed".into()) };
    let field = |object: &Value, name: &str| -> Result<Value, Failure> {
        let record = m.state.object(object)?;
        if record.kind != "Hash" {
            return Err("Rack response encoder needs a source record".into());
        }
        record.pairs.iter().find_map(|(key, value)| {
            (m.expressions.borrow().literal_bytes(&m.resolve(key)).as_deref() == Some(name.as_bytes()))
                .then(|| m.resolve(value))
        }).ok_or_else(|| format!("Rack response field missing: {name}").into())
    };
    let status = field(record, "status")?;
    let fields = field(record, "headers")?;
    let body = field(record, "body")?;
    let fields = m.state.object(&fields)?;
    if fields.kind != "Array" || expr::types(&body) != Some(Types::BYTES)
        || expr::types(&status) != Some(Types::INT)
    {
        return Err("Rack response encoder needs represented status, headers and body".into());
    }
    let headers = if let Some(snapshot) = headers {
        if !fields.data.is_empty() {
            return Err("Rack runtime header projection mixed with source fields".into());
        }
        ResponseHeaders::Snapshot(snapshot)
    } else {
        let mut headers = Vec::with_capacity(fields.data.len());
        for entry in &fields.data {
            let name = field(entry, "name")?;
            let value = field(entry, "value")?;
            if expr::types(&name) != Some(Types::BYTES) || expr::types(&value) != Some(Types::BYTES) {
                return Err("Rack body protocol requires represented String fields".into());
            }
            headers.push((name, HeaderValue::String(value)));
        }
        ResponseHeaders::Fields(headers)
    };
    let response = Response {
        status,
        headers,
        body: ResponseBody::Chunks(vec![body]),
    };
    Ok(Some(Step::RackEncode(Box::new(response), destination)))
}
