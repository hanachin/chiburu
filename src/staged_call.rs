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

    fn request(&mut self, query: &Json) -> Result<Rc<Json>, Failure> {
        if crate::load_hints::pending() { return Err("capture interrupted".into()); }
        crate::load_hints::inputs::opaque();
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
        if let (Some(load), Some(request)) = (answer.get("load_request"), crate::world::LOAD_REQUEST.get()) {
            request(load);
        }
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

// A factory can run on a request object (including a dup) that never
// existed at capture time. Ask the Box which fields it needs, then satisfy
// just those reads through normal projection and dependency tracking.
// Indices are relative to the query, never request heap IDs.
pub(crate) const PRIVATE_TABLE: &str = "$staged_table";

fn staged_request(m: &mut Machine, receiver: &Value, mut query: Json) -> Result<Rc<Json>, Failure> {
    let mut objects = vec![receiver.clone()];
    match receiver {
        Value::Saved(id) => query["receiver"] = json!({"ref": id}),
        Value::Local(id) => {
            query["objects"] = json!([{
                "class": query["owner"], "fields": {}, "frozen": m.state.frozen.contains(id)
            }]);
        }
        _ => return Err("invalid generator receiver".into()),
    }
    loop {
        let response = m.generated_code.borrow_mut().staging.request(&query)?;
        let Some(read) = response["need_field"].as_array() else {
            for index in response["local_tables"].as_array().into_iter().flatten() {
                let table = objects.get(index.as_u64().ok_or("invalid table index")? as usize)
                    .ok_or("unknown staged table")?;
                // All aliases keep pointing at the same table. Its contents
                // are now private to generation, just like saved memo tables.
                let object = m.state.heap.get(&table.local()?).ok_or("missing staged table")?;
                if object.kind != "Hash" {
                    return Err("invalid staged table".into());
                }
                if !object.site.contains_key(PRIVATE_TABLE) {
                    m.state = m.state.update(table, |object| {
                        object.site.insert(PRIVATE_TABLE.into(), Value::Bool(true));
                    })?;
                }
            }
            return Ok(response);
        };
        let index = read.first().and_then(Json::as_u64).ok_or("invalid field index")? as usize;
        let key = read.get(1).and_then(Json::as_str).ok_or("invalid field name")?;
        if query.get("objects").is_none() || query["objects"][index]["fields"].get(key).is_some() {
            return Err("invalid repeated generator read".into());
        }
        let obj = objects.get(index).ok_or("unknown generator receiver")?;
        let value = m.resolve(&m.read_ivar(obj, key)?);
        let field = if let Value::Local(id) = value {
            let slot = if let Some(slot) = objects.iter().position(|v| v == &value) {
                slot
            } else {
                let object = m.state.heap.get(&id).ok_or("unknown generator object")?;
                let node = match object.kind.as_str() {
                    "Instance" => json!({
                        "class":object.class, "fields":{}, "frozen":m.state.frozen.contains(&id)
                    }),
                    "Hash" if object.class == "Hash" && object.pairs.is_empty()
                        && object.default == Value::Nil && !m.state.frozen.contains(&id)
                        && !m.state.runtime_hashes.contains_key(&id)
                        && object.site.keys().all(|k| k == PRIVATE_TABLE) => json!({"table":true}),
                    _ => return Err(format!("generator needs request-dependent object {key}").into()),
                };
                query["objects"].as_array_mut().ok_or("missing generator objects")?.push(node);
                objects.push(value);
                objects.len() - 1
            };
            json!({"local":slot})
        } else if let Value::Saved(id) = value {
            if m.state.world_ivars.contains_key(&value) {
                return Err(format!("generator needs modified field {key}").into());
            }
            json!({"ref":id})
        } else {
            literal(m, &value).ok_or_else(|| format!("generator needs request-dependent field {key}"))?
        };
        query["objects"][index]["fields"][key] = field;
    }
}

fn enabled() -> bool {
    static ENABLED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ENABLED.get_or_init(|| std::env::var_os("CHIBURU_STAGE_CALLS").is_some())
}

// A file-reading factory may get its directory from a chain of ordinary
// Ruby settings. Only the build host resolves filesystem predicates,
// recording both present and absent paths as build dependencies.
pub(crate) fn path_operation(
    m: &mut Machine, name: &str, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    use crate::expr::Encoding;
    if !enabled() || !matches!((name, args),
        ("dirname" | "exist?" | "file?" | "directory?", [_])
        | ("expand_path", [_] | [_, _]) | ("join", [_, ..]))
    {
        return Ok(None);
    }
    let mut paths = Vec::with_capacity(args.len());
    for arg in args {
        let value = m.resolve(arg);
        let bytes = if let Value::Saved(id) = &value {
            let obj = &m.world.objects[id];
            if obj["kind"] != "String" || !obj["singleton_class"].is_null()
                || obj.get("class").is_some_and(|class| class != "String")
            {
                return Ok(None);
            }
            let (bytes, mode) = crate::saved::string_content(obj)?;
            if mode != Encoding::Utf8 { return Ok(None); }
            bytes
        } else {
            let arena = m.expressions.borrow();
            if arena.encoding(&value) != Some(Encoding::Utf8) { return Ok(None); }
            let Some(bytes) = arena.literal_bytes(&value) else { return Ok(None) };
            bytes
        };
        let Ok(path) = String::from_utf8(bytes) else { return Ok(None) };
        if path.contains('\0') { return Ok(None); }
        paths.push(path);
    }
    let predicate = matches!(name, "exist?" | "file?" | "directory?");
    if predicate && !paths[0].starts_with('/') {
        return Ok(None);
    }
    if name == "expand_path" && (paths[0].starts_with('~') || !paths.last().unwrap().starts_with('/')) {
        return Ok(None);
    }
    // File.join belongs to the pinned Ruby core extension family. Use
    // the same admission check as the ordinary Ruby implementation.
    if name == "join" {
        if crate::reflection::core_extension_body(m, "SingletonClass:File", name, implicit)?.is_none() {
            return Ok(None);
        }
    } else {
        crate::dynamic::verify(m, "SingletonClass:File", name, implicit)?;
    }
    let query = json!({"path_operation":name, "arguments":paths});
    let response = m.generated_code.borrow_mut().staging.request(&query)?;
    if predicate {
        let result = response["value"].as_bool().ok_or("file predicate outside application")?;
        return crate::arrays::returning(m, Value::Bool(result), destination);
    }
    // Reuse the answer, but return a fresh mutable String each time.
    let path = response["path"].as_str().ok_or("missing staged path")?;
    let result = m.expressions.borrow_mut().fresh_copy(Value::text(path));
    crate::arrays::returning(m, result, destination)
}

pub(crate) fn try_stage(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    dest: usize,
) -> Result<Option<Step>, Failure> {
    if !enabled() || !matches!(receiver, Value::Local(_) | Value::Saved(_))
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
    let response = staged_request(m, receiver, query)?;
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
