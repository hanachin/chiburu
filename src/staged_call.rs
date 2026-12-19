//! A factory with static operands followed by a single use of its result.
//! Keep the call's actual receiver, hash values and block in the request.
use crate::{
    builtins::Failure,
    machine::{Call, Machine, Step},
    opcode::Opcode,
    value::Value,
};
use serde_json::{json, Value as Json};
use std::{
    collections::{HashMap, HashSet},
    io::Write,
    rc::Rc,
};

#[derive(Debug, Default)]
pub(crate) struct Staging {
    answers: HashMap<String, Rc<Json>>,
    private_tables: HashSet<u64>,
    observed_tables: HashSet<u64>,
}

impl Staging {
    // A generator may populate a memo table in its isolated copy. Discard
    // those insertions only when request code never inspects that table.
    // Check in both directions because analysis can discover either use first.
    pub(crate) fn observe(&mut self, id: u64) -> Result<(), String> {
        if self.private_tables.contains(&id) {
            return Err("request observes a partially evaluated table".into());
        }
        self.observed_tables.insert(id);
        Ok(())
    }

    fn request(&mut self, query: Json) -> Result<Rc<Json>, Failure> {
        let key = query.to_string();
        if let Some(answer) = self.answers.get(&key) {
            return Ok(answer.clone());
        }
        let mut out = std::io::stdout().lock();
        writeln!(out, "[chiburu.stage] {key}").and_then(|_| out.flush()).map_err(|e| e.to_string())?;
        let mut line = String::new();
        std::io::stdin().read_line(&mut line).map_err(|e| e.to_string())?;
        let answer: Rc<Json> = Rc::new(
            serde_json::from_str(&line).map_err(|e| format!("invalid partial evaluation response: {e}"))?,
        );
        for table in answer["tables"].as_array().into_iter().flatten() {
            let id = table.as_u64().ok_or("invalid staged table")?;
            if self.observed_tables.contains(&id) {
                return Err("partially evaluated table already observed by request".into());
            }
            self.private_tables.insert(id);
        }
        self.answers.insert(key, answer.clone());
        Ok(answer)
    }
}

struct Use {
    pc: usize,
    name: String,
    scope: Value,
    input: Value,
    block: Value,
}

// Only cross plain copies. No skipped computation, live aliases of the
// intermediate result, different rescue regions or user-visible registers.
fn consumer(m: &Machine, dest: usize) -> Option<Use> {
    let frame = m.stack.last()?;
    let body = &frame.record;
    let start = frame.pc;
    let instructions = &body.instructions;
    if !matches!(instructions.get(start)?.op, Opcode::SendSelf | Opcode::SendSelfZero) {
        return None;
    }
    if !matches!(instructions.get(start + 1)?.op, Opcode::Move | Opcode::LoadSelf) {
        return None;
    }
    let mut slots = (0..frame.registers.len()).collect::<Vec<_>>();
    let mut writes = Vec::new();
    let mut pc = start + 1;
    while matches!(instructions.get(pc)?.op, Opcode::Move | Opcode::LoadSelf) {
        let args = &instructions[pc].args;
        let target = *args.first()? as usize;
        *slots.get_mut(target)? =
            if instructions[pc].op == Opcode::LoadSelf { 0 } else { *slots.get(*args.get(1)? as usize)? };
        writes.push(target);
        pc += 1;
    }
    let call = instructions.get(pc)?;
    if !matches!(call.op, Opcode::Send | Opcode::SendBlock)
        || call.args.get(2) != Some(&2)
        || call.args[0] as usize != dest
        || *slots.get(dest)? != dest
        || frame.flow.protection.get(start) != frame.flow.protection.get(pc)
    {
        return None;
    }
    let live = m.register_liveness(frame)?;
    let used = |index: usize| {
        frame.flow.unwind[pc]
            .iter()
            .chain(&frame.flow.exceptional[pc])
            .any(|&edge| live.at_join[edge].bit(index as u64))
    };
    if writes.iter().any(|&i| i != dest && used(i)) {
        return None;
    }
    let read = |i: usize| {
        let index = *slots.get(dest + i)?;
        if index == dest {
            return None;
        }
        frame.registers.get(index).cloned()
    };
    Some(Use {
        pc,
        name: body.symbols.get(call.args[1] as usize)?.clone(),
        scope: read(1)?,
        input: read(2)?,
        block: if call.op == Opcode::SendBlock { read(3)? } else { Value::Nil },
    })
}

fn literal(m: &Machine, value: &Value) -> Option<Json> {
    let resolved = m.resolve(value);
    Some(match &resolved {
        Value::Saved(id) => {
            let object = m.world.objects.get(id)?;
            if object["kind"] != "String" || object.get("singleton_class").is_some_and(|c| !c.is_null()) {
                return None;
            }
            Json::String(String::from_utf8(crate::value::unhex(object["bytes"].as_str()?).ok()?).ok()?)
        }
        Value::Symbol(name) => json!({"sym":name}),
        Value::Bool(b) => json!(b),
        Value::Nil => Json::Null,
        Value::Integer(_) => json!(value.small().ok()?),
        _ => Json::String(String::from_utf8(m.expressions.borrow().literal_bytes(&resolved)?).ok()?),
    })
}

fn argument(m: &Machine, value: &Value) -> Option<Json> {
    if let Some(scalar) = literal(m, value) {
        return Some(scalar);
    }
    let object = m.state.object(value).ok()?;
    if object.class != "Hash" || object.kind != "Hash" || object.default != Value::Nil {
        return None;
    }
    let pairs: Vec<_> = object
        .pairs
        .iter()
        .map(|(key, value)| Some((literal(m, key)?, literal(m, value)?)))
        .collect::<Option<_>>()?;
    Some(json!({"pairs":pairs}))
}

// A cheap candidate filter. The recorder checks the actual receiver and
// records the files used. An unrelated :File symbol is not a constant read.
fn references_file(m: &Machine, id: u64) -> bool {
    let mut pending = vec![id];
    let mut seen = HashSet::new();
    while let Some(id) = pending.pop() {
        if !seen.insert(id) {
            continue;
        }
        let Some(body) = m.records.get(&id) else { continue };
        if body.instructions.iter().any(|ins| {
            matches!(ins.op, Opcode::GetConstant | Opcode::GetQualifiedConstant)
                && ins
                    .args
                    .get(1)
                    .and_then(|i| body.symbols.get(*i as usize))
                    .is_some_and(|name| name == "File")
        }) {
            return true;
        }
        pending.extend_from_slice(&body.children);
    }
    false
}

pub(crate) fn try_stage(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    dest: usize,
) -> Result<Option<Step>, Failure> {
    static ENABLED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    if !*ENABLED.get_or_init(|| std::env::var_os("CHIBURU_STAGE_CALLS").is_some())
        || !matches!(receiver, Value::Local(_) | Value::Saved(_))
    {
        return Ok(None);
    }
    let Some(site) = consumer(m, dest) else { return Ok(None) };
    if site.scope != *receiver || args.contains(&site.input) {
        return Ok(None);
    }
    let owner = m.world.owner(receiver, &m.state)?;
    let Ok(Some((rid, closure, _))) = m.world.lookup(&owner, name, true, true, false, None) else {
        return Ok(None);
    };
    if !closure.is_null() || !references_file(m, rid) {
        return Ok(None);
    }
    let Some(inputs) = args.iter().map(|x| argument(m, x)).collect::<Option<Vec<_>>>() else {
        return Ok(None);
    };
    let Ok(object) = m.state.object(&site.input) else { return Ok(None) };
    if object.kind != "Hash" || object.class != "Hash" {
        return Ok(None);
    }
    let Some(keys) = object.pairs.iter().map(|(k, _)| literal(m, k)).collect::<Option<Vec<_>>>() else {
        return Ok(None);
    };
    let query = json!({"owner":owner, "rid":rid, "factory":name, "arguments":inputs,
                       "consumer":site.name, "keys":keys, "block": site.block != Value::Nil});
    let response = m.generated_code.borrow_mut().staging.request(query)?;
    if let Some(error) = response["error"].as_str() {
        return Err(format!("partial evaluation: {error}").into());
    }
    if response.is_null() {
        return Ok(None);
    }
    for (field, expected) in response["reads"].as_object().into_iter().flatten() {
        let actual = m.read_ivar(receiver, field)?;
        let matches = if let Some(id) = expected["ref"].as_u64() {
            actual == Value::Saved(id)
                && m.resolve(&actual) == actual
                && !m.state.world_ivars.contains_key(&actual)
        } else {
            literal(m, &actual).as_ref() == Some(expected)
        };
        if !matches {
            return Err(format!("generator needs request-dependent field {field}").into());
        }
    }
    let nesting: Vec<String> =
        serde_json::from_value(response["scope"].clone()).map_err(|e| e.to_string())?;
    let body = crate::generated_code::residual(m, nesting, &response)?;
    for edit in response["deletes"].as_array().into_iter().flatten() {
        let hash = args
            .get(edit[0].as_u64().ok_or("unknown argument")? as usize)
            .ok_or("missing staged argument")?;
        if !matches!(hash, Value::Local(id) if !m.state.frozen.contains(id)) {
            return Err("staged deletion needs a mutable hash".into());
        }
        let pos = m
            .state
            .object(hash)?
            .pairs
            .iter()
            .position(|(key, _)| literal(m, key).as_ref() == Some(&edit[1]))
            .ok_or("unknown deletion")?;
        m.state = m.state.update(hash, |object| crate::hash_keys::delete(object, pos))?;
    }
    for (field, value) in response["writes"].as_object().into_iter().flatten() {
        if !matches!(receiver, Value::Local(id) if !m.state.frozen.contains(id)) {
            return Err("staged field needs a mutable request object".into());
        }
        let v = match value {
            Json::String(text) => m.expressions.borrow_mut().fresh_copy(Value::text(text)),
            Json::Null => Value::Nil,
            Json::Bool(b) => Value::Bool(*b),
            _ => return Err("unsupported staged write".into()),
        };
        m.state = m.state.write(receiver, field, v)?;
    }
    let block = crate::proc_support::coerce_block(m, site.block)?;
    m.stack.last_mut().unwrap().pc = site.pc;
    Ok(Some(Step::Call(Call {
        rid: body,
        receiver: site.scope,
        args: vec![site.input],
        closure: Value::Nil,
        block,
        entry: None,
        keywords: vec![],
        destination: dest,
    })))
}
