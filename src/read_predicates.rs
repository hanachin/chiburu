//! Lower short-circuit Ruby expressions into read-only summaries. Cache the
//! expression by dispatch class, never its result or the contents of a field.
use crate::{
    expr::{self, PureOp, Types},
    flow::{Flow, Record},
    hash_read_facts::Key,
    machine::{Call, Machine},
    native_postconditions,
    opcode::Opcode::*,
    value::Value,
};
use std::rc::Rc;

#[derive(Debug)]
pub(crate) enum Predicate {
    Integer(String, IntegerTest),
    Index(String, String),
    Case(Value, String, String),
    Not(Box<Self>),
    Chain(bool, Vec<Self>),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum IntegerTest {
    Compare(PureOp, i64),
    Member(u64, Vec<i64>),
    Chain(bool, Vec<Self>),
}

pub(crate) fn result(m: &mut Machine, call: &Call) -> Option<Value> {
    if !call.args.is_empty() || m.contracts.is_none() || m.world.request_dispatch_changed
        || m.world.request_constants_changed || !m.world.dispatch_unchanged()
    {
        return None;
    }
    let object = m.state.object(&call.receiver).ok()?;
    if object.kind != "Instance" || !object.site.is_empty() { return None; }
    let key = (call.rid, object.class.clone());
    let cached = m.pure_summaries.borrow().predicates.get(&key).cloned();
    let proof = match cached {
        Some(proof) => proof,
        None => {
            let proof = decode(m, &key.1, call.rid, &mut 64).and_then(Operand::predicate).map(Rc::new);
            m.pure_summaries.borrow_mut().predicates.insert(key, proof.clone());
            proof
        }
    }?;
    let result = proof.evaluate(m, &call.receiver)?;
    let mut cache = m.pure_summaries.borrow_mut();
    cache.hits += 1;
    cache.predicate_hits += 1;
    Some(result)
}

enum Operand {
    Field(String),
    Number(i64),
    Text(String),
    Constant(Value),
    Test(Predicate),
}

impl Operand {
    fn predicate(self) -> Option<Predicate> {
        match self { Self::Test(test) => Some(test), _ => None }
    }
}

// Accept a chain only if every taken edge preserves the result register
// all the way to RETURN. Mixed operators can still occur in nested calls.
fn guards(record: &Record, slot: i64) -> Option<()> {
    let flow = Flow::decode(record);
    if !flow.valid { return None; }
    let mut next = record.instructions.len() - 1;
    let mut kind = None;
    for (pc, row) in record.instructions.iter().enumerate().rev() {
        if !matches!(row.op, JumpIf | JumpNot) { continue; }
        if row.args.first() != Some(&slot) || flow.targets[pc] != Some(next)
            || kind.is_some_and(|op| op != &row.op)
        {
            return None;
        }
        next = pc;
        kind = Some(&row.op);
    }
    Some(())
}

fn decode(m: &mut Machine, owner: &str, rid: u64, budget: &mut usize) -> Option<Operand> {
    let record = m.records.get(&rid)?.clone();
    let rows = &record.instructions;
    *budget = budget.checked_sub(rows.len())?;
    if !record.children.is_empty() || !record.catch_handlers.is_empty()
        || m.world.request_lexical.contains_key(&rid) || rows.len() < 3
        || rows[0].op != Enter || rows[0].args.as_ref() != [0]
        || rows.last()?.op != Return || rows.iter().any(|i| i.aot_jump_target.is_some()
            || i.core_fixed.is_some() || i.core_operation.is_some())
    {
        return None;
    }
    let &[base] = rows.last()?.args.as_ref() else { return None };
    if base < 1 || base as usize >= record.nregs { return None; }
    let symbol = |index: i64| record.symbols.get(index as usize).map(String::as_str);
    let mut operands = Vec::new();
    let mut terms = vec![];
    let mut and = false;
    // Each operand must be consumed exactly once. In particular, an
    // overwritten send or a skipped side effect cannot disappear here.
    for row in &rows[1..rows.len() - 1] {
        let (&dst, args) = row.args.split_first()?;
        if dst < base || dst as usize >= record.nregs { return None; }
        let value = match (&row.op, args) {
            (JumpIf | JumpNot, [_]) if dst == base && operands.len() == 1 => {
                if terms.is_empty() { guards(&record, base)?; }
                and = row.op == JumpNot;
                terms.push(Operand::predicate(operands.pop()?)?);
                continue;
            }
            (GetIvar, [field]) if symbol(*field)?.starts_with('@') => Operand::Field(symbol(*field)?.into()),
            (SendSelfZero, [name]) => {
                let (id, closure, entry) = m.world.lookup(owner, symbol(*name)?, true, true, false, None).ok()??;
                if !closure.is_null() || m.world.snapshot["core_methods"][entry].as_u64() == Some(id) {
                    return None;
                }
                decode(m, owner, id, budget)?
            }
            (LoadI8, [n]) => Operand::Number(*n),
            (LoadI16, [n]) => Operand::Number(*n as i16 as i64),
            (LoadINeg, [n]) => Operand::Number(n.checked_neg()?),
            (LoadIM1, []) => Operand::Number(-1),
            (LoadI0 | LoadI1 | LoadI2 | LoadI3 | LoadI4 | LoadI5 | LoadI6 | LoadI7, []) => {
                let values = [LoadI0, LoadI1, LoadI2, LoadI3, LoadI4, LoadI5, LoadI6, LoadI7];
                Operand::Number(values.iter().position(|op| op == &row.op)? as i64)
            }
            (StringLiteral, [index]) => {
                let item = record.pool.get(*index as usize)?;
                if item["type"] != 0 { return None; }
                let bytes = crate::value::unhex(item["bytes"].as_str()?).ok()?;
                if !bytes.is_ascii() { return None; }
                Operand::Text(String::from_utf8(bytes).ok()?)
            }
            (GetConstant, [name]) => Operand::Constant(m.world.resolve_constant(rid, symbol(*name)?, None).ok()?),
            (Send, [name, 1]) => {
                let arg = operands.pop()?;
                let receiver = operands.pop()?;
                Operand::Test(binary(m, receiver, symbol(*name)?, arg)?)
            }
            (SendZero, [name]) if symbol(*name)? == "!" =>
                Operand::Test(Predicate::Not(Box::new(Operand::predicate(operands.pop()?)?))),
            _ => return None,
        };
        if dst - base != operands.len() as i64 { return None; }
        operands.push(value);
    }
    if operands.len() != 1 { return None; }
    let last = operands.pop()?;
    if terms.is_empty() { return Some(last); }
    terms.push(last.predicate()?);
    Some(Operand::Test(Predicate::chain(and, terms)))
}

fn binary(m: &mut Machine, left: Operand, op: &str, right: Operand) -> Option<Predicate> {
    use Operand::*;
    Some(match (left, op, right) {
        (Field(name), "[]", Text(key)) => Predicate::Index(name, key),
        (Constant(class @ Value::Class(_)), "===", Field(name)) => {
            let Value::Class(target) = &class else { unreachable!() };
            let owner = m.world.class_dispatch_owner(target).ok()?;
            Predicate::Case(class, owner, name)
        }
        (Field(name), selector, Number(n)) => {
            let op = match selector {
                "==" => PureOp::Equal, ">=" => PureOp::GreaterEqual, ">" => PureOp::Greater,
                "<=" => PureOp::LessEqual, "<" => PureOp::Less, _ => return None,
            };
            crate::dynamic::verify(m, "Integer", selector, false).ok()?;
            Predicate::Integer(name, IntegerTest::Compare(op, n))
        }
        (Constant(Value::Saved(id)), "include?", Field(name)) => {
            let array = m.world.objects.get(&id)?;
            if array["kind"] != "Array" || array["frozen"] != true
                || array.get("class").is_some_and(|class| class != "Array")
                || !array["singleton_class"].is_null()
            { return None; }
            let elements = array["elements"].as_array()?;
            if elements.len() > 16 { return None; }
            let values = elements.iter().map(|value| {
                let n = m.world.decode(value).ok()?.small().ok()?;
                (crate::integer_limits::MINIMUM..=crate::integer_limits::MAXIMUM)
                    .contains(&i128::from(n)).then_some(n)
            }).collect::<Option<Vec<_>>>()?;
            crate::dynamic::verify(m, "Array", "include?", false).ok()?;
            if !values.is_empty() { crate::dynamic::verify(m, "Integer", "==", false).ok()?; }
            Predicate::Integer(name, IntegerTest::Member(id, values))
        }
        _ => return None,
    })
}

impl Predicate {
    fn chain(and: bool, terms: Vec<Self>) -> Self {
        // Keep correlated tests on one field together. A finite domain can
        // prove the whole expression even when it cannot prove either term.
        if let Self::Integer(field, _) = &terms[0] {
            if terms.iter().all(|term| matches!(term, Self::Integer(name, _) if name == field)) {
                return Self::Integer(field.clone(), IntegerTest::Chain(and, terms.into_iter().map(|term| {
                    let Self::Integer(_, test) = term else { unreachable!() };
                    test
                }).collect()));
            }
        }
        Self::Chain(and, terms)
    }

    fn evaluate(&self, m: &mut Machine, receiver: &Value) -> Option<Value> {
        let field = |key: &str| Some(m.resolve(&m.read_ivar(receiver, key).ok()?));
        match self {
            Self::Chain(and, terms) => {
                let (last, rest) = terms.split_last()?;
                for term in rest {
                    let value = term.evaluate(m, receiver)?;
                    if value.truth_known()? != *and { return Some(value); }
                }
                last.evaluate(m, receiver)
            }
            Self::Index(key, name) => literal_lookup(m, &field(key)?, name),
            Self::Case(class, owner, key) => crate::dynamic::builtin_case_equal(m, owner, class, &field(key)?),
            Self::Not(term) => {
                let value = term.evaluate(m, receiver)?;
                if let Value::Dynamic { types, .. } = value {
                    for (domain, _, class) in m.world.runtime_classes.clone().iter() {
                        if types.contains(domain) { crate::dynamic::verify(m, class, "!", false).ok()?; }
                    }
                } else {
                    let owner = m.world.owner(&value, &m.state).ok()?;
                    crate::dynamic::verify(m, &owner, "!", false).ok()?;
                }
                Some(Value::Bool(!value.truth_known()?))
            }
            Self::Integer(key, test) => {
                if !test.valid(m) { return None; }
                let binding = m.ivar_binding(receiver, key).ok()?;
                if let Some((pointer, domain)) = crate::request_environment::shared(&binding) {
                    let result = domain.finite_integer_predicate(|n| test.matches(n))?;
                    if let Some(frame) = &m.native_frame { frame.cell_demands.predicate(pointer, test, result); }
                    return Some(Value::Bool(result));
                }
                let value = crate::ivar_decimal::read(m, crate::instance_projection::slot_value(&binding).clone()).ok()?;
                let value = m.resolve(&value);
                if let Ok(n) = value.small() { return Some(Value::Bool(test.matches(n))); }
                if expr::types(&value) != Some(Types::INT) { return None; }
                test.emit(m, &crate::instance_projection::integer_value(m, &value)?.0)
            }
        }
    }
}

impl IntegerTest {
    fn valid(&self, m: &Machine) -> bool {
        match self {
            Self::Member(id, _) => {
                let saved = Value::Saved(*id);
                !m.state.forbidden_saved_reads.contains(&saved) && !m.state.world_ivars.contains_key(&saved)
                    && (m.resolve(&saved) == saved || m.saved_unchanged(*id))
            }
            Self::Compare(..) => true,
            Self::Chain(_, terms) => terms.iter().all(|term| term.valid(m)),
        }
    }

    pub(crate) fn matches(&self, n: i64) -> bool {
        match self {
            Self::Member(_, values) => values.contains(&n),
            Self::Compare(op, k) => match op {
                PureOp::GreaterEqual => n >= *k, PureOp::Greater => n > *k, PureOp::Less => n < *k,
                PureOp::LessEqual => n <= *k, PureOp::Equal => n == *k, _ => unreachable!(),
            },
            Self::Chain(true, terms) => terms.iter().all(|term| term.matches(n)),
            Self::Chain(false, terms) => terms.iter().any(|term| term.matches(n)),
        }
    }

    fn emit(&self, m: &Machine, value: &Value) -> Option<Value> {
        let compare = |op, n| m.expressions.borrow_mut().apply(op, vec![value.clone(), Value::int(n)], Types::BOOL);
        match self {
            Self::Compare(op, k) => Some(compare(op.clone(), *k)),
            Self::Member(_, values) => {
                let mut result = Value::Bool(false);
                for n in values {
                    let equal = compare(PureOp::Equal, *n);
                    result = m.expressions.borrow_mut().select(equal, Value::Bool(true), result).ok()?;
                }
                Some(result)
            }
            Self::Chain(and, terms) => {
                let (last, rest) = terms.split_last()?;
                let mut result = last.emit(m, value)?;
                for term in rest.iter().rev() {
                    let test = term.emit(m, value)?;
                    let (yes, no) = if *and { (result, Value::Bool(false)) } else { (Value::Bool(true), result) };
                    result = m.expressions.borrow_mut().select(test, yes, no).ok()?;
                }
                Some(result)
            }
        }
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

fn literal_lookup(m: &mut Machine, hash: &Value, name: &str) -> Option<Value> {
    let id = hash.local().ok()?;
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
    for (key, value) in &m.state.object(hash).ok()?.pairs {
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
    fn short_circuit_must_preserve_its_register_to_return() {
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
        assert!(guards(&record, 2).is_some());
        record.instructions[4].args = [2, 17].into();
        assert!(guards(&record, 2).is_none());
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
            "ireps":[]
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        let mode = Value::text("content-type");
        let length = Value::text("content-length");
        let (headers, state) = m.state.allocate("Hash", "Hash", Default::default(), vec![]);
        let (array, state) = state.allocate("Array", "Array", Default::default(), vec![Value::text("hi")]);
        let (response, state) = state.allocate("Envelope", "Instance",
            [("@headers".into(), headers.clone()), ("@body".into(), array.clone())].into_iter().collect(), vec![]);
        m.state = state;

        let p = Predicate::Chain(true, vec![
            Predicate::Index("@headers".into(), "content-type".into()),
            Predicate::Not(Box::new(Predicate::Index("@headers".into(), "content-length".into()))),
            Predicate::Case(Value::Class("Array".into()), "Class".into(), "@body".into()),
        ]);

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
