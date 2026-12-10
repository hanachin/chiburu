//! Reuse the verified read sequence of Sinatra's Content-Length predicate.
//! Header values and the body are read from the current operation's state.
use crate::{
    expr::{self, Types},
    flow::{Flow, Record},
    hash_read_facts::Key,
    ivar_getter::Reader,
    machine::{Call, Machine},
    native_postconditions,
    opcode::Opcode::{self, *},
    value::Value,
};

#[derive(Clone, Debug)]
pub(crate) struct Predicate {
    headers: u64,
    body: u64,
    array_owner: String,
}

fn verified_body(record: &Record) -> bool {
    let sequence: &[(Opcode, &[i64])] = &[
        (Enter, &[0]), (SendSelfZero, &[2, 0]), (StringLiteral, &[3, 0]),
        (Send, &[2, 1, 1]), (JumpNot, &[2, 13]), (SendSelfZero, &[2, 0]),
        (StringLiteral, &[3, 1]), (Send, &[2, 1, 1]), (SendZero, &[2, 2]),
        (JumpNot, &[2, 10]), (GetConstant, &[2, 3]), (SendSelfZero, &[3, 4]),
        (Send, &[2, 5, 1]), (Return, &[2]),
    ];
    if record.nregs < 4 || !record.catch_handlers.is_empty() || !record.children.is_empty()
        || record.symbols != ["headers", "[]", "!", "Array", "body", "==="]
        || record.instructions.len() != sequence.len()
        || !record.instructions.iter().zip(sequence).all(|(ins, (op, args))| {
            ins.op == *op && ins.args.as_ref() == *args && ins.aot_jump_target.is_none()
                && ins.core_fixed.is_none() && ins.core_operation.is_none()
        })
    {
        return false;
    }
    let flow = Flow::decode(record);
    // A falsey Content-Type jumps to the second guard with its original
    // value still in register 2. That guard then returns the value.
    flow.valid && flow.targets[4] == Some(9) && flow.targets[9] == Some(13)
        && record.pool.len() == 2
        && ["content-type", "content-length"].iter().zip(&record.pool).all(|(name, row)| {
            row["type"] == 0 && row["bytes"].as_str().and_then(|hex| crate::value::unhex(hex).ok())
                .is_some_and(|bytes| bytes == name.as_bytes())
        })
}

impl Predicate {
    pub(crate) fn prove(m: &mut Machine, call: &Call) -> Option<Self> {
        if !verified_body(m.records.get(&call.rid)?) {
            return None;
        }
        if m.world.resolve_constant(call.rid, "Array", None).ok()? != Value::Class("Array".into()) {
            return None;
        }
        let mut reader = |name, field| {
            let (id, closure, entry) = m.world.lookup("Sinatra::Response", name, true, true, false, None).ok()??;
            let Reader::Instance(index) = *m.ivar_readers.get(&id)? else { return None };
            (closure.is_null() && m.world.snapshot["core_methods"][entry].as_u64() != Some(id)
                && m.records.get(&id)?.symbols.get(index)? == field).then_some(id)
        };
        Some(Self {
            headers: reader("headers", "@headers")?,
            body: reader("body", "@body")?,
            array_owner: m.world.class_dispatch_owner("Array").ok()?,
        })
    }

    pub(crate) fn evaluate(&self, m: &mut Machine, receiver: &Value) -> Option<Value> {
        let headers = crate::ivar_getter::read(m, self.headers, receiver).ok()??;
        let content_type = known_header(m, &headers, "content-type")?;
        // Ruby && returns the original falsey value.
        if !content_type.truth_known()? {
            return Some(content_type);
        }
        let content_length = known_header(m, &headers, "content-length")?;
        if let Value::Dynamic { types, .. } = content_length {
            for (domain, _, class) in expr::CLASS_DOMAINS {
                if types.contains(domain) {
                    crate::dynamic::verify(m, class, "!", false).ok()?;
                }
            }
        } else {
            let owner = m.world.owner(&content_length, &m.state).ok()?;
            crate::dynamic::verify(m, &owner, "!", false).ok()?;
        }
        if content_length.truth_known()? {
            return Some(Value::Bool(false));
        }
        let body = crate::ivar_getter::read(m, self.body, receiver).ok()??;
        crate::dynamic::builtin_case_equal(m, &self.array_owner, &Value::Class("Array".into()), &body)
    }
}

fn literal_key(m: &Machine, value: &Value) -> Option<Vec<u8>> {
    let value = m.resolve(value);
    if let Value::Saved(id) = value {
        let object = m.world.objects.get(&id)?;
        if object["kind"] != "String" || object["frozen"] != true || !object["singleton_class"].is_null()
            || object.get("class").is_some_and(|class| class != "String")
            || m.state.world_ivars.contains_key(&Value::Saved(id))
            || m.state.forbidden_saved_reads.contains(&Value::Saved(id))
        {
            return None;
        }
        return crate::value::unhex(object["bytes"].as_str()?).ok();
    }
    m.expressions.borrow().literal_bytes(&value)
}

fn known_header(m: &mut Machine, headers: &Value, name: &str) -> Option<Value> {
    let id = headers.local().ok()?;
    let object = m.state.heap.get(&id)?;
    if object.kind != "Hash" || object.site.contains_key(crate::class_objects::SINGLETON_SLOT)
        || crate::hash_keys::custom(object) || object.default != Value::Nil
    {
        return None;
    }
    let class = object.class.clone();
    let key = Value::text(name);
    let normalized = match class.as_str() {
        "Rack::Headers" => {
            let (rid, closure, entry) = m.world.lookup(&class, "[]", false, true, false, None).ok()??;
            if !closure.is_null() || entry != "Rack::Headers#[]" {
                return None;
            }
            let (_, args) = crate::rack_native::header_access(m, rid, &entry, &[key])?;
            args.into_iter().next()?
        }
        "Hash" => {
            crate::dynamic::verify(m, "Hash", "[]", false).ok()?;
            key
        }
        _ => return None,
    };
    let bytes = literal_key(m, &normalized)?;
    if !bytes.is_ascii() {
        return None;
    }
    crate::dynamic::verify(m, "String", "hash", false).ok()?;
    crate::dynamic::verify(m, "String", "eql?", false).ok()?;
    crate::dynamic::verify(m, &class, "default", false).ok()?;
    if let Some(storage) = m.state.runtime_hashes.get(&id) {
        let key = Key::Literal(native_postconditions::Key::Bytes(bytes));
        let value = m.resolve(m.iterator_hash_reads.get(storage, &key, false)?);
        return (expr::types(&value)?.subset(Types::OPTIONAL_BYTES.union(Types::BOOL)))
            .then_some(value);
    }

    // The normalized query is an ASCII String and the Hash has no custom
    // keys or default. Compare the stored literal bytes in Ruby's lookup order.
    for (key, value) in &m.state.object(headers).ok()?.pairs {
        if literal_key(m, key)? == bytes {
            return Some(m.resolve(value));
        }
    }
    Some(Value::Nil)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn recognizes_the_stock_short_circuit_and_rejects_a_changed_branch() {
        let mut record: Record = serde_json::from_value(json!({
            "id": 3380, "nregs": 5, "ilen": 47,
            "symbols": ["headers", "[]", "!", "Array", "body", "==="],
            "pool": [{"type":0,"bytes":"636f6e74656e742d74797065"},
                     {"type":0,"bytes":"636f6e74656e742d6c656e677468"}],
            "instructions": [
                {"pc":0,"op":"ENTER","args":[0]}, {"pc":4,"op":"SSEND0","args":[2,0]},
                {"pc":7,"op":"STRING","args":[3,0]}, {"pc":10,"op":"SEND","args":[2,1,1]},
                {"pc":14,"op":"JMPNOT","args":[2,13]}, {"pc":18,"op":"SSEND0","args":[2,0]},
                {"pc":21,"op":"STRING","args":[3,1]}, {"pc":24,"op":"SEND","args":[2,1,1]},
                {"pc":28,"op":"SEND0","args":[2,2]}, {"pc":31,"op":"JMPNOT","args":[2,10]},
                {"pc":35,"op":"GETCONST","args":[2,3]}, {"pc":38,"op":"SSEND0","args":[3,4]},
                {"pc":41,"op":"SEND","args":[2,5,1]}, {"pc":45,"op":"RETURN","args":[2]}
            ]
        })).unwrap();
        assert!(verified_body(&record));
        record.instructions[4].args = [2, 17].into();
        assert!(!verified_body(&record));
    }

    fn header_value(predicate: &Predicate, m: &mut Machine, response: &Value) -> Option<Value> {
        let entry = m.state.clone();
        let value = predicate.evaluate(m, response);
        assert_eq!(m.state, entry);
        assert!(m.effects.is_empty());
        value
    }

    #[test]
    fn reuses_the_shape_but_observes_current_header_values_and_body() {
        let world = crate::world::World::new(json!({
            "classes": {"Array":{"id":1}, "String":{"id":2}},
            "objects":[], "methods":{},
            "ireps":[
                {"id":1,"nregs":2,"ilen":10,"symbols":["@headers"],"instructions":[
                    {"pc":0,"op":"ENTER","args":[0]},{"pc":4,"op":"GETIV","args":[1,0]},{"pc":7,"op":"RETURN","args":[1]}
                ]},
                {"id":2,"nregs":2,"ilen":10,"symbols":["@body"],"instructions":[
                    {"pc":0,"op":"ENTER","args":[0]},{"pc":4,"op":"GETIV","args":[1,0]},{"pc":7,"op":"RETURN","args":[1]}
                ]}
            ]
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        let mode = Value::text("content-type");
        let length = Value::text("content-length");
        let (headers, state) = m.state.allocate("Hash", "Hash", Default::default(), vec![]);
        let (array, state) = state.allocate("Array", "Array", Default::default(), vec![Value::text("hi")]);
        let (response, state) = state.allocate("Sinatra::Response", "Instance",
            [("@headers".into(), headers.clone()), ("@body".into(), array.clone())].into_iter().collect(), vec![]);
        m.state = state;
        m.ivar_readers.insert(1, Reader::Instance(0));
        m.ivar_readers.insert(2, Reader::Instance(0));
        let p = Predicate { headers: 1, body: 2, array_owner: "Class".into() };

        assert_eq!(header_value(&p, &mut m, &response), Some(Value::Nil));
        m.state = m.state.update(&headers, |h| h.pairs.push((mode.clone(), Value::Bool(false)))).unwrap();
        assert_eq!(header_value(&p, &mut m, &response), Some(Value::Bool(false)));
        m.state = m.state.update(&headers, |h| {
            h.pairs[0].1 = Value::text("text/plain");
            h.pairs.push((length.clone(), Value::Bool(false)));
        }).unwrap();
        assert_eq!(header_value(&p, &mut m, &response), Some(Value::Bool(true)));
        m.state = m.state.update(&headers, |h| h.pairs[1].1 = Value::text("2")).unwrap();
        assert_eq!(header_value(&p, &mut m, &response), Some(Value::Bool(false)));
        m.state = m.state.update(&headers, |h| { h.pairs.pop(); }).unwrap();
        m.state = m.state.write(&response, "@body", Value::text("hi")).unwrap();
        assert_eq!(header_value(&p, &mut m, &response), Some(Value::Bool(false)));
        m.state = m.state.update(&headers, |h| h.default = Value::text("unproved")).unwrap();
        assert_eq!(header_value(&p, &mut m, &response), None);

        // A shared read can be reused up to a write through a possibly
        // aliasing receiver. An invalidated read has to take the source path.
        m.state = m.state.update(&headers, |h| h.default = Value::Nil).unwrap();
        m.state = m.state.write(&response, "@body", array).unwrap();
        let (storage, _) = crate::runtime_hashes::response_headers(&mut m, vec![]);
        m.state.runtime_hashes.insert(headers.local().unwrap(), storage.clone());
        let mode_key = Key::Literal(native_postconditions::Key::Bytes(b"content-type".to_vec()));
        let length_key = Key::Literal(native_postconditions::Key::Bytes(b"content-length".to_vec()));
        m.iterator_hash_reads.observe(storage.clone(), mode_key.clone(), false, Value::text("text/plain"));
        m.iterator_hash_reads.observe(storage, length_key, false, Value::Nil);
        assert_eq!(header_value(&p, &mut m, &response), Some(Value::Bool(true)));
        m.iterator_hash_reads.edit(Value::text("possibly aliased Hash"), mode_key, Value::Nil, false);
        assert_eq!(header_value(&p, &mut m, &response), None);
    }
}
