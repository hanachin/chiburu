//! Preflight saved callbacks at a projected Ruby call boundary.
//! These are candidate inputs. Normal evaluation still verifies every call,
//! reads the actual request values and checks stores against their domains.
use crate::{
    flow::{Instruction, Record}, ivar_getter::Reader, machine::{Call, Machine},
    opcode::Opcode, projection_reads::Path, request_environment::Keys, value::Value,
};
use std::{collections::BTreeSet, rc::Rc};

fn ordinary(instruction: &Instruction) -> bool {
    instruction.aot_jump_target.is_none() && instruction.core_fixed.is_none() && instruction.core_operation.is_none()
}

pub(crate) fn entry_key(m: &Machine, receiver: &Value, record: &Record) -> Option<Rc<str>> {
    use Opcode::*;
    let [enter, load, literal, read, ..] = record.instructions.as_slice() else { return None };
    if enter.op != Enter || literal.op != StringLiteral || !record.catch_handlers.is_empty()
        || ![enter, load, literal, read].into_iter().all(ordinary) { return None; }
    let receiver = m.state.object(receiver).ok()?;
    let [base, operand] = load.args.as_ref() else { return None };
    let name = record.symbols.get(usize::try_from(*operand).ok()?)?;
    let field = match load.op {
        GetIvar => name,
        SendSelfZero => {
            // Lookup for a hint must not add a dispatch assumption to the caller.
            let (rid, closure, _) = m.world.clone().lookup(&receiver.class, name, true, true, false, None).ok()??;
            if !closure.is_null() { return None; }
            let Reader::Instance(index) = m.ivar_readers.get(&rid)? else { return None };
            m.records.get(&rid)?.symbols.get(*index)?
        }
        _ => return None,
    };
    if receiver.ivars.get(field) != Some(&Value::Environment) { return None; }
    let [dst, pool] = literal.args.as_ref() else { return None };
    if *dst != base.checked_add(1)? { return None; }
    match (&read.op, read.args.as_ref()) {
        (GetIndex, [reg]) if reg == base => (),
        (Send, [reg, selector, 1]) if reg == base && record.symbols.get(usize::try_from(*selector).ok()?)? == "[]" => (),
        _ => return None,
    }
    let encoded = record.pool.get(usize::try_from(*pool).ok()?)?["bytes"].as_str()?;
    if encoded.len() > 256 { return None; }
    let key = String::from_utf8(crate::value::unhex(encoded).ok()?).ok()?;
    if key == "rack.version" || crate::request_resources::Resource::for_key(&key).is_some() { return None; }
    Some(key.into())
}

fn saved_key(m: &Machine, call: &Call, id: u64) -> Option<Rc<str>> {
    let object = m.world.objects.get(&id)?;
    let receiver = m.state.object(&call.receiver).ok()?;
    let method = |id| {
        let method = m.world.saved_method(id, false).ok()?;
        m.world.bind_owner(&receiver.kind, &receiver.class, method.owner).ok()?;
        entry_key(m, &call.receiver, m.records.get(&method.rid)?)
    };
    if object["kind"] != "Closure" { return method(id); }
    let record = m.records.get(&object["irep"].as_u64()?)?;
    // A saved adapter can bind a captured UnboundMethod and invoke it. Only
    // follow its actual source operands, never arbitrary objects in its Env.
    let [enter, capture, arg, bind, invoke, ..] = record.instructions.as_slice() else { return None };
    if enter.op != Opcode::Enter || capture.op != Opcode::GetUpvar || arg.op != Opcode::Move
        || bind.op != Opcode::Send || invoke.op != Opcode::SendZero || !record.catch_handlers.is_empty()
        || ![enter, capture, arg, bind, invoke].into_iter().all(ordinary)
    {
        return None;
    }
    let ([base, slot, depth], [dst, 1], [bound, bind_name, 1], [called, call_name]) =
        (capture.args.as_ref(), arg.args.as_ref(), bind.args.as_ref(), invoke.args.as_ref())
    else { return None };
    if base.checked_add(1) != Some(*dst) || bound != base || called != base
        || record.symbols.get(usize::try_from(*bind_name).ok()?)? != "bind"
        || record.symbols.get(usize::try_from(*call_name).ok()?)? != "call"
    {
        return None;
    }
    let value = m.world.saved_capture(object, u64::try_from(*slot).ok()?, u64::try_from(*depth).ok()?).ok()??;
    method(value["ref"].as_u64()?)
}

fn candidate(m: &Machine, call: &Call, record: &Record) -> Option<(BTreeSet<Path>, Keys)> {
    let pass = m.native_admission.borrow();
    if !m.world.dispatch_unchanged() || !call.args.iter().any(|arg| matches!(arg, Value::Saved(_)))
        || pass.fields.paths(call.rid).next().is_none() { return None; }
    let writes: BTreeSet<_> = record.instructions.iter()
        .filter(|ins| ins.op == Opcode::SetIvar && ordinary(ins))
        .filter_map(|ins| record.symbols.get(*ins.args.get(1)? as usize))
        .map(|name| vec![name.clone()])
        .filter(|path| pass.fields.paths(call.rid).any(|read| read == path)
            && !pass.fields.writable(call.rid).any(|write| write == path))
        .collect();
    if writes.is_empty() { return None; }
    crate::load_hints::inputs::environment(call.rid);
    let known = pass.environment.get(&call.rid);
    let keys: Keys = call.args.iter().filter_map(|arg| match arg {
        Value::Saved(id) => saved_key(m, call, *id),
        _ => None,
    }).filter(|key| known.is_none_or(|inputs| !inputs.contains_key(key)))
        .map(|key| (key, (false, None))).collect();
    (!keys.is_empty()).then_some((writes, keys))
}

pub(super) fn observe(m: &Machine, call: &Call, record: &Record) {
    let Some(count) = m.native_admission.borrow().callback_input_hints.clone() else { return };
    let Some((writes, keys)) = candidate(m, call, record) else { return };
    let mut pass = m.native_admission.borrow_mut();
    pass.observe_writes(call.rid, &writes);
    pass.expand_environment(call.rid, &keys);
    count.update(|n| n.saturating_add(1));
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{projection_reads::Demand, world::World};
    use serde_json::json;

    #[test]
    fn captured_callback_only_adds_a_new_input_for_an_observed_field() {
        let mut world = World::new(json!({
            "classes":{"Object":{"id":1},"Handler":{"id":2,"super":1}},
            "objects":[
                {"id":10,"kind":"Closure","irep":4,"env":{"ref":11}},
                {"id":11,"kind":"Env","closed":true,"scope_irep":1,"cells":[[1,{"ref":12}]]},
                {"id":12,"kind":"Cell","value":{"ref":13}},
                {"id":13,"kind":"Instance","class":"UnboundMethod","method_value":{
                    "owner":"Handler","selector":"select","irep":3,"bound":false}}
            ],
            "ireps":[
                {"id":1,"nregs":4,"nlocals":3,"ilen":2,"symbols":["@items","@unseen"],"instructions":[
                    {"pc":0,"op":"SETIV","args":[1,0]}, {"pc":1,"op":"SETIV","args":[1,1]}]},
                {"id":3,"nregs":4,"ilen":5,"symbols":["@context","[]"],"pool":[{"bytes":"74656e616e74"}],
                 "instructions":[{"pc":0,"op":"ENTER","args":[0]},{"pc":1,"op":"GETIV","args":[1,0]},
                    {"pc":2,"op":"STRING","args":[2,0]},{"pc":3,"op":"SEND","args":[1,1,1]},
                    {"pc":4,"op":"RETURN","args":[1]}]},
                {"id":4,"nregs":5,"ilen":6,"symbols":["bind","call"],"instructions":[
                    {"pc":0,"op":"ENTER","args":[0]},{"pc":1,"op":"GETUPVAR","args":[3,1,0]},
                    {"pc":2,"op":"MOVE","args":[4,1]},{"pc":3,"op":"SEND","args":[3,0,1]},
                    {"pc":4,"op":"SEND0","args":[3,1]},{"pc":5,"op":"RETURN","args":[3]}]}
            ]
        })).unwrap();
        world.cache_analysis();
        let mut machine = Machine::new(world).unwrap();
        let fields = [("@context".into(), Value::Environment)].into_iter().collect();
        let (receiver, state) = machine.state.allocate("Handler", "Instance", fields, vec![]);
        machine.state = state;
        let mut call = Call {
            rid: 1, receiver, args: vec![Value::Saved(10)], closure: Value::Nil,
            block: Value::Nil, entry: None, keywords: vec![], destination: 0,
        };
        let record = &machine.records[&1];
        assert!(candidate(&machine, &call, record).is_none());
        let path = vec![String::from("@items")];
        machine.native_admission.borrow_mut().fields.learn(&Demand {
            record: 1, function: 0, argument: None, path: path.clone(), writable: false, domain: None, dictionary: false, collector: None, token: Rc::new(()), following: Vec::new(), reader: None, siblings: Default::default(),
        }).unwrap();
        let expected = (BTreeSet::from([path]), Keys::from([(Rc::from("tenant"), (false, None))]));
        assert_eq!(candidate(&machine, &call, record), Some(expected.clone()));
        call.args = vec![Value::Saved(13)];
        assert_eq!(candidate(&machine, &call, record), Some(expected.clone()));
        call.args = vec![Value::Nil];
        assert!(candidate(&machine, &call, record).is_none());
        call.args = vec![Value::Saved(10)];
        let count = Rc::new(std::cell::Cell::new(0));
        machine.native_admission.borrow_mut().callback_input_hints = Some(count.clone());
        observe(&machine, &call, record);
        observe(&machine, &call, record);
        assert_eq!(count.get(), 1);
        assert_eq!(machine.native_admission.borrow().environment[&1], expected.1);
    }
}
