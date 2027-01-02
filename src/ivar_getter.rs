//! Recognize small source readers after ordinary Ruby method dispatch.
use crate::{builtins::Failure, flow::Record, machine::Machine, opcode::Opcode::*, value::Value};

#[derive(Clone, Copy, Debug)]
pub(crate) enum Reader {
    Instance(usize),
    Captured { depth: usize, slot: usize },
    QualifiedConstant(usize),
    ClassForward(usize),
    Forward { first: usize, second: usize, checks_block_given: bool },
    EnvironmentIndex(usize),
    ForwardConstant { constant: usize, selector: usize },
    SelfValue,
    Nil,
    Bool(bool),
}

pub(crate) fn candidate(record: &Record, raw: &serde_json::Value) -> Option<Reader> {
    let (enter, ops) = record.instructions.split_first()?;
    if enter.op != Enter || !record.catch_handlers.is_empty() {
        return None;
    }
    let reader = environment_reader(record, enter, ops).or_else(|| forwarding_reader(record, ops)).or_else(|| {
        if enter.args.as_ref() != [0] || !record.children.is_empty() { return None; }
        leaf_reader(record, ops)
    })?;
    if raw["instructions"].as_array().is_none_or(|rows| {
        rows.iter().any(|row| {
            ["core_operation", "core_fixed", "aot_jump_target"]
                .iter()
                .any(|key| row.get(key).is_some())
        })
    }) {
        return None;
    }
    Some(reader)
}

/// Recognize a direct indexed field read, or a constant followed by one
/// implicit send. The send's target and the field still need a call-site proof.
fn environment_reader(
    record: &Record, enter: &crate::flow::Instruction, rows: &[crate::flow::Instruction],
) -> Option<Reader> {
    if !record.children.is_empty() { return None; }
    let index = |symbol: i64| usize::try_from(symbol).ok().filter(|&i| i < record.symbols.len());
    let argument = |base: i64| base.checked_add(1).filter(|&arg| arg > 1 && (arg as usize) < record.nregs);
    match rows {
        [field, copy, send, ret] if enter.args.as_ref() == [1 << 18]
            && field.op == GetIvar && copy.op == Move && send.op == Send && ret.op == Return => {
            let ([base, field], [dst, 1], [receiver, selector, 1]) =
                (field.args.as_ref(), copy.args.as_ref(), send.args.as_ref()) else { return None };
            let field = index(*field)?;
            (*base > 2 && receiver == base && argument(*base) == Some(*dst)
                && ret.args.as_ref() == [*base] && record.symbols[index(*selector)?] == "[]"
                && record.symbols[field].starts_with('@')).then_some(Reader::EnvironmentIndex(field))
        }
        [constant, send, ret] if enter.args.as_ref() == [0]
            && constant.op == GetConstant && send.op == SendSelf && ret.op == Return => {
            let ([slot, constant], [base, selector, 1]) = (constant.args.as_ref(), send.args.as_ref()) else { return None };
            (*base > 1 && argument(*base) == Some(*slot) && ret.args.as_ref() == [*base])
                .then_some(Reader::ForwardConstant { constant: index(*constant)?, selector: index(*selector)? })
        }
        _ => None,
    }
}

pub(crate) fn read_environment(
    m: &mut Machine, method: u64, receiver: &Value, args: &[Value], destination: usize,
) -> Result<Option<crate::machine::Step>, Failure> {
    let Some(reader) = m.ivar_readers.get(&method).copied() else { return Ok(None); };
    if !matches!(reader, Reader::EnvironmentIndex(_) | Reader::ForwardConstant { .. })
        || !m.source_transfers_enabled || m.contracts.is_none() || m.native_frame.is_some()
        || m.projection_capture.is_some() || !m.world.dispatch_unchanged()
        || !m.state.object(receiver).is_ok_and(|obj| obj.kind == "Instance")
    {
        return Ok(None);
    }
    let (reader, index, key) = match (reader, args) {
        (Reader::EnvironmentIndex(index), [key]) => (method, index, m.resolve(key)),
        (Reader::ForwardConstant { constant, selector }, [])
            if !m.world.request_constants_changed && m.world.request_lexical.is_empty()
                && m.world.request_classes.is_empty() => {
            let record = m.records[&method].clone();
            let Ok(owner) = m.world.owner(receiver, &m.state) else { return Ok(None); };
            let Ok(Some((target, closure, entry))) =
                m.world.lookup(&owner, &record.symbols[selector], true, false, false, None)
                else { return Ok(None); };
            if !closure.is_null() || m.world.snapshot["core_methods"][entry].as_u64() == Some(target) {
                return Ok(None);
            }
            let Some(Reader::EnvironmentIndex(index)) = m.ivar_readers.get(&target).copied()
                else { return Ok(None); };
            let Ok(key) = m.world.resolve_constant(method, &record.symbols[constant], None)
                else { return Ok(None); };
            (target, index, m.resolve(&key))
        }
        _ => return Ok(None),
    };
    let key = match key {
        Value::Saved(id) if m.saved_unchanged(id) && m.world.objects[&id]["kind"] == "String"
            && m.world.objects[&id]["frozen"] == true && m.world.objects[&id]["singleton_class"].is_null() => {
            let Some(bytes) = m.world.objects[&id]["bytes"].as_str().and_then(|bytes| crate::value::unhex(bytes).ok())
                else { return Ok(None); };
            Value::Bytes(std::rc::Rc::new(bytes))
        }
        key => key,
    };
    let Some(bytes) = m.expressions.borrow().literal_bytes(&key) else { return Ok(None); };
    let record = m.records[&reader].clone();
    if m.ivar_binding(receiver, &record.symbols[index]).ok() != Some(Value::Environment)
        || crate::request_environment::has_overlay(m)
        || crate::request_resources::is_default(&bytes) || crate::dynamic::verify(m, "Hash", "[]", false).is_err()
    {
        return Ok(None);
    }
    if let Some(step) = crate::request_environment::send_cell(m, "[]", &[key], false, destination)? {
        return Ok(Some(step));
    }
    let value = m.resolve(&crate::request_environment::value(m, &bytes));
    crate::arrays::returning(m, value, destination)
}

fn forwarding_reader(record: &Record, ops: &[crate::flow::Instruction]) -> Option<Reader> {
    // The body may contain optional-argument setup or an unused block arm.
    // Admit just the proved no-argument path to two zero-argument sends.
    let [.., first, second, ret] = ops else { return None };
    let ([dst, a], [next, b], [result]) = (first.args.as_ref(), second.args.as_ref(), ret.args.as_ref()) else { return None };
    if first.op != SendSelfZero || second.op != SendZero || ret.op != Return
        || dst != next || dst != result || *dst <= 0 || *dst as usize >= record.nregs { return None; }
    let (first, second) = (usize::try_from(*a).ok()?, usize::try_from(*b).ok()?);
    record.symbols.get(second)?;
    if record.symbols.get(first)? == "class" { return None; } // Existing class-constant summary.
    let checks_block_given = crate::call_prefix::reader_path(record, record.instructions.len() - 3)?;
    Some(Reader::Forward { first, second, checks_block_given })
}

fn leaf_reader(record: &Record, ops: &[crate::flow::Instruction]) -> Option<Reader> {
    let index = |symbol: i64| {
        usize::try_from(symbol)
            .ok()
            .filter(|index| *index < record.symbols.len())
    };
    Some(match ops {
        [ret] if ret.args.is_empty() && record.nregs > 0 => match ret.op {
            ReturnNil => Reader::Nil,
            ReturnTrue => Reader::Bool(true),
            ReturnFalse => Reader::Bool(false),
            ReturnSelf => Reader::SelfValue,
            _ => return None,
        },
        [read, ret] if read.op == GetIvar && ret.op == Return => {
            let [dst, symbol] = read.args.as_ref() else {
                return None;
            };
            if *dst <= 0 || *dst as usize >= record.nregs || ret.args.as_ref() != [*dst] {
                return None;
            }
            let symbol = index(*symbol)?;
            if !record.symbols[symbol].starts_with('@') {
                return None;
            }
            Reader::Instance(symbol)
        }
        [load, ret] if load.op == GetUpvar && ret.op == Return => {
            let [dest, slot, depth] = load.args.as_ref() else { return None };
            if *dest <= 0 || *dest as usize >= record.nregs || ret.args.as_ref() != [*dest] {
                return None;
            }
            Reader::Captured { depth: usize::try_from(*depth).ok()?, slot: usize::try_from(*slot).ok()? }
        }
        [load, ret] if ret.op == Return
            && load.args.as_ref() == ret.args.as_ref()
            && matches!(load.args.as_ref(), [slot] if *slot > 0 && (*slot as usize) < record.nregs) =>
        {
            match load.op {
                LoadNil => Reader::Nil,
                LoadTrue => Reader::Bool(true),
                LoadFalse => Reader::Bool(false),
                LoadSelf => Reader::SelfValue,
                _ => return None,
            }
        }
        [receiver, read, ret] if ret.op == Return && record.nregs >= 3 => {
            let [destination, symbol] = read.args.as_ref() else {
                return None;
            };
            let register = usize::try_from(*destination).ok()?;
            if register >= record.nregs || ret.args.as_ref() != [*destination] {
                return None;
            }
            let symbol = index(*symbol)?;
            if receiver.op == LoadSelf
                && receiver.args.as_ref() == [*destination]
                && read.op == GetQualifiedConstant
            {
                Reader::QualifiedConstant(symbol)
            } else if receiver.op == SendSelfZero && read.op == SendZero {
                let [class_destination, class_symbol] = receiver.args.as_ref() else {
                    return None;
                };
                if class_destination != destination
                    || record.symbols[index(*class_symbol)?] != "class"
                {
                    return None;
                }
                Reader::ClassForward(symbol)
            } else {
                return None;
            }
        }
        _ => return None,
    })
}

/// A send supplies the actual closure and can emit an ordered field read.
/// Proof-only callers of `read` have neither of these capabilities.
pub(crate) fn call_result(m: &mut Machine, method: u64, receiver: &Value, closure: &Value)
    -> Result<Option<(Value, Option<crate::runtime_hashes::Action>)>, Failure>
{
    if closure != &Value::Nil {
        // Outlined bodies retain their existing capture dependency checks.
        if m.native_frame.is_none() {
            if let (Value::Block { frame, .. }, Some(Reader::Captured { depth, slot })) =
                (closure, m.ivar_readers.get(&method))
            {
                let value = crate::capture::read(&m.state, *frame, *depth, *slot)?;
                if crate::request_environment::shared(&value).is_some() { return Ok(None); }
                return Ok(Some((m.resolve(&value), None)));
            }
        }
        return Ok(None);
    }
    let (rid, forwarded);
    if let Some(Reader::Forward { first, second, checks_block_given }) = m.ivar_readers.get(&method).copied() {
        if checks_block_given && !crate::call_prefix::intrinsic_block_given(m, receiver) { return Ok(None); }
        let record = m.records[&method].clone();
        let Some(left) = instance_reader(m, receiver, &record.symbols[first], true) else { return Ok(None) };
        // A shared first field would need an ordered read before the second dispatch.
        let Some(value) = read(m, left, receiver)? else { return Ok(None) };
        let Some(right) = instance_reader(m, &value, &record.symbols[second], false) else { return Ok(None) };
        rid = right;
        forwarded = Some(value);
    } else {
        rid = method;
        forwarded = None;
    }
    let receiver = forwarded.as_ref().unwrap_or(receiver);
    if let Some(Reader::Instance(index)) = m.ivar_readers.get(&rid).copied() {
        let field = &m.records[&rid].symbols[index];
        if let Value::Local(id) = receiver {
            if m.state.heap.get(id).is_some_and(|o| o.kind == "Instance"
                && o.ivars.get(field).and_then(crate::request_environment::shared).is_some())
            {
                let binding = m.ivar_binding(receiver, field)?;
                if let Some((cell, domain)) = crate::request_environment::shared(&binding) {
                    return Ok(Some(crate::request_environment::read_field(m, cell.clone(), domain)));
                }
            }
        }
    }
    Ok(read(m, rid, receiver)?.map(|value| (value, None)))
}

pub(crate) fn instance_reader(m: &mut Machine, receiver: &Value, name: &str, implicit: bool) -> Option<u64> {
    if !matches!(receiver, Value::Local(id) if m.state.heap.get(id).is_some_and(|o| o.kind == "Instance")) {
        return None;
    }
    let owner = m.world.owner(receiver, &m.state).ok()?;
    let (rid, closure, entry) = m.world.lookup(&owner, name, implicit, true, false, None).ok()??;
    (closure.is_null() && m.world.snapshot["core_methods"][entry].as_u64() != Some(rid)
        && matches!(m.ivar_readers.get(&rid), Some(Reader::Instance(_)))).then_some(rid)
}

/// Evaluate a zero-argument class read after its operands have been prepared.
pub(crate) fn class_reader(
    m: &mut Machine, receiver: &Value, selector: &str,
) -> Result<Option<Value>, Failure> {
    if m.contracts.is_none() || m.native_frame.is_some()
        || m.projection_capture.is_some() || !m.world.dispatch_unchanged()
    {
        return Ok(None);
    }
    if selector == "superclass" {
        if let Some(alternatives) = crate::class_union::read(receiver) {
            // The ordinary union operation preserves the receiver's shared class
            // tag. A refine or a source override still needs the usual queue.
            return Ok(match crate::class_union::send(m, &alternatives, selector, &[], false) {
                Ok(Some(crate::class_union::Selection::Value(value))) => Some(value),
                _ => None,
            });
        }
    }
    let Value::Class(class) = receiver else { return Ok(None) };
    // These receivers and reserved selectors may be handled by the host
    // facade before the ordinary Ruby getter is reached.
    if class.starts_with("Host::") || selector.starts_with("__") {
        return Ok(None);
    }
    let Ok(owner) = m.world.owner(receiver, &m.state) else { return Ok(None) };
    match m.world.lookup(&owner, selector, false, true, false, None) {
        Ok(Some((rid, closure, entry))) if closure.is_null()
            && m.world.snapshot["core_methods"][&entry].as_u64() != Some(rid)
            && matches!(m.ivar_readers.get(&rid), Some(Reader::Instance(_) | Reader::SelfValue | Reader::Nil | Reader::Bool(_))) =>
                read(m, rid, receiver),
        Ok(None) if selector == "superclass" && m.world.classes[class.as_ref()]["module"] != true =>
            Ok(crate::dynamic::send(m, receiver, selector, &[], false).ok().flatten()),
        _ => Ok(None),
    }
}

pub(crate) fn read(m: &mut Machine, rid: u64, receiver: &Value) -> Result<Option<Value>, Failure> {
    let Some(reader) = m.ivar_readers.get(&rid).copied() else {
        return Ok(None);
    };
    match reader {
        Reader::Instance(symbol) => {
            let instance = match receiver {
                Value::Local(id) => m
                    .state
                    .heap
                    .get(id)
                    .is_some_and(|object| object.kind == "Instance"),
                Value::Saved(id) => m.world.objects[id]["kind"] == "Instance",
                Value::Class(name) => m.world.classes.contains_key(name.as_ref()),
                _ => false,
            };
            if !instance {
                return Ok(None);
            }
            let key = &m.records[&rid].symbols[symbol];
            if m.state.object(receiver).ok().and_then(|object| object.ivars.get(key))
                .and_then(crate::request_environment::shared).is_some()
            {
                return Ok(None);
            }
            let value = m.read_ivar(receiver, key)?;
            Ok(Some(m.resolve(&value)))
        }
        Reader::QualifiedConstant(symbol) => {
            let Value::Class(owner) = receiver else {
                return Ok(None);
            };
            let key = &m.records[&rid].symbols[symbol];
            Ok(m.world.resolve_constant(rid, key, Some(owner)).ok())
        }
        Reader::Captured { .. } | Reader::Forward { .. } | Reader::EnvironmentIndex(_)
        | Reader::ForwardConstant { .. } => Ok(None), // Requires the closure of the actual send.
        Reader::SelfValue => Ok(Some(receiver.clone())),
        Reader::Nil => Ok(Some(Value::Nil)),
        Reader::Bool(value) => Ok(Some(Value::Bool(value))),
        Reader::ClassForward(symbol) => {
            let class = match receiver {
                Value::Local(id) => m
                    .state
                    .heap
                    .get(id)
                    .filter(|object| object.kind == "Instance")
                    .map(|object| object.class.as_str()),
                Value::Saved(id) if m.world.objects[id]["kind"] == "Instance" => {
                    m.world.objects[id]["class"].as_str()
                }
                _ => None,
            };
            let Some(namespace) = class.map(std::rc::Rc::<str>::from) else {
                return Ok(None);
            };
            let owner = m.world.owner(receiver, &m.state)?;
            if crate::dynamic::verify(m, &owner, "class", true).is_err() {
                return Ok(None);
            }
            let selector = &m.records[&rid].symbols[symbol];
            let owner = m.world.owner(&Value::Class(namespace.clone()), &m.state)?;
            let Ok(Some((callee, closure, _))) =
                m.world.lookup(&owner, selector, false, true, false, None)
            else {
                return Ok(None);
            };
            if !closure.is_null() {
                return Ok(None);
            }
            match m.ivar_readers.get(&callee) {
                Some(Reader::SelfValue) => Ok(Some(Value::Class(namespace))),
                Some(Reader::QualifiedConstant(symbol)) => {
                    let key = &m.records[&callee].symbols[*symbol];
                    Ok(m.world.resolve_constant(callee, key, Some(&namespace)).ok())
                }
                _ => Ok(None),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{request_environment as env, runtime_hashes::Action, world::World};
    use serde_json::json;

    #[test]
    fn constant_reader_requires_exact_body_and_zero_arity() {
        let base = json!({"id":1,"nregs":3,"ilen":5,"instructions":[
            {"pc":0,"op":"ENTER","args":[0]},{"pc":4,"op":"RETFALSE","args":[]}]});
        let reader = |raw: &serde_json::Value|
            candidate(&serde_json::from_value(raw.clone()).unwrap(), raw);
        assert!(matches!(reader(&base), Some(Reader::Bool(false))));
        let mut with_arg = base.clone();
        with_arg["instructions"][0]["args"] = json!([262144]);
        assert!(reader(&with_arg).is_none());
        let mut changed = base.clone();
        changed["instructions"][1]["op"] = json!("RETURN");
        assert!(reader(&changed).is_none());
        let mut annotated = base;
        annotated["instructions"][1]["aot_jump_target"] = json!(0);
        assert!(reader(&annotated).is_none());
    }

    #[test]
    fn captured_reader_uses_the_returned_register_and_lexical_coordinates() {
        let mut raw = json!({"id":1,"nregs":3,"ilen":3,"instructions":[
            {"pc":0,"op":"ENTER","args":[0]},{"pc":1,"op":"GETUPVAR","args":[2,4,1]},
            {"pc":2,"op":"RETURN","args":[2]}]});
        let reader = |raw: &serde_json::Value|
            candidate(&serde_json::from_value(raw.clone()).unwrap(), raw);
        assert!(matches!(reader(&raw), Some(Reader::Captured { depth: 1, slot: 4 })));
        raw["instructions"][2]["args"] = json!([1]);
        assert!(reader(&raw).is_none());
    }

    #[test]
    fn shared_getter_observes_mutation_and_invalidated_read() {
        let world = World::new(json!({"classes":{},"methods":{},"objects":[],"ireps":[{
            "id":1,"nregs":3,"ilen":3,"symbols":["@item"],"instructions":[
                {"pc":0,"op":"ENTER","args":[0]},{"pc":1,"op":"GETIV","args":[1,0]},
                {"pc":2,"op":"RETURN","args":[1]}]}]})).unwrap();
        let mut m = Machine::new(world).unwrap();
        let domain = env::Domain::cursor();
        let (binding, _) = env::prepare_cell(&m, &Value::int(1), Value::Bool(true), domain);
        let pointer = env::shared(&binding).unwrap().0.clone();
        let (receiver, state) = m.state.allocate("Example", "Instance",
            [("@item".into(), binding)].into(), vec![]);
        m.state = state;
        assert!(read(&mut m, 1, &receiver).unwrap().is_none());
        let (value, action) = call_result(&mut m, 1, &receiver, &Value::Nil).unwrap().unwrap();
        assert!(matches!(action, Some(Action::ReadBinding { binding, .. }) if binding == pointer));
        let (cached, action) = call_result(&mut m, 1, &receiver, &Value::Nil).unwrap().unwrap();
        assert_eq!(value, cached);
        assert!(action.is_none());
        env::write_cell(&mut m, pointer, &Value::int(2), domain, |_| "unexpected widening".into()).unwrap();
        let (updated, action) = call_result(&mut m, 1, &receiver, &Value::Nil).unwrap().unwrap();
        assert_eq!(updated, Value::int(2));
        assert!(action.is_none());
        m.iterator_hash_reads.clear();
        let (_, action) = call_result(&mut m, 1, &receiver, &Value::Nil).unwrap().unwrap();
        assert!(matches!(action, Some(Action::ReadBinding { .. })));
    }
}
