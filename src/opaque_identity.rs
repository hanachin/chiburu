//! An object_id result can stay in a private slot without a numeric ABI.
use crate::{builtins::Failure, dynamic::verify, machine::{Call, Machine, Step}, value::Value};
use num_traits::ToPrimitive;
use std::rc::Rc;

pub(crate) const KIND: &str = "object_identity";
const PROC_HASH: &str = "proc_hash";

pub(crate) fn token(reference: &Value) -> Value {
    Value::Record(KIND.into(), Rc::new(vec![reference.clone()]))
}

pub(crate) fn proc_hash(proc: &Value) -> Value {
    Value::Record(PROC_HASH.into(), Rc::new(vec![proc.clone()]))
}

fn origin(value: &Value) -> Option<(&str, &Value)> {
    match value {
        Value::Record(kind, values) if matches!(kind.as_ref(), KIND | PROC_HASH) => {
            values.first().map(|value| (kind.as_ref(), value))
        }
        _ => None,
    }
}

pub(crate) fn observe(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value],
    block: &Value, keywords: &[(Value, Value)], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let left = origin(receiver);
    if left.is_none() && args.iter().all(|value| origin(value).is_none())
        && keywords.iter().all(|(key, value)| origin(key).is_none() && origin(value).is_none())
    {
        return Ok(None);
    }
    if left.is_none() && m.native_frame.is_none() {
        let owner = m.world.owner(receiver, &m.state)?;
        if let Some((rid, saved, entry)) = m.world.lookup(&owner, name, implicit, true, false, None)? {
            if m.world.snapshot["core_methods"][&entry].as_u64() != Some(rid) {
                let closure = m.saved_closure(&saved, rid, receiver, true)?;
                return Ok(Some(Step::Call(Call {
                    rid, receiver: receiver.clone(), args: args.to_vec(), closure, block: block.clone(),
                    entry: Some(entry), keywords: keywords.to_vec(), destination,
                })));
            }
        }
    }
    if *block != Value::Nil || !keywords.is_empty() {
        return Err("object_id observation requires runtime identity lowering".into());
    }
    let result = match (left, name, args) {
        (Some(_), "class", []) => Value::Class("Integer".into()),
        (Some(_), "instance_of?" | "is_a?" | "kind_of?", [Value::Class(class)]) => {
            Value::Bool(if name == "instance_of?" {
                class.as_ref() == "Integer"
            } else {
                m.world.ancestors("Integer")?.iter().any(|ancestor| ancestor == class.as_ref())
            })
        }
        (Some((kind, a)), "==" | "!=" | "eql?", [other]) => {
            let equal = origin(other).filter(|(other, _)| *other == kind).and_then(|(_, b)| {
                if kind == KIND { same_object(m, a, b) } else { same_proc_hash(a, b) }
            }).ok_or("identity comparison requires runtime identity lowering")?;
            if name == "!=" {
                verify(m, "Integer", "==", false)?;
            }
            Value::Bool(equal != (name == "!="))
        }
        _ => return Err("object_id observation requires runtime identity lowering".into()),
    };
    verify(m, "Integer", name, implicit)?;
    crate::arrays::returning(m, result, destination)
}

fn same_object(m: &Machine, left: &Value, right: &Value) -> Option<bool> {
    if let (Value::Integer(left), Value::Integer(right)) = (left, right) {
        let fixnum = |value| (crate::integer_limits::MINIMUM..=crate::integer_limits::MAXIMUM).contains(&value);
        return (fixnum(left.to_i128()?) && fixnum(right.to_i128()?)).then_some(left == right);
    }
    if left == right {
        return Some(true);
    }
    match (left, right) {
        (Value::Local(_), Value::Local(_)) | (Value::Saved(_), Value::Saved(_)) => Some(false),
        (Value::Symbol(_), Value::Symbol(_)) => Some(false),
        _ => {
            let arena = m.expressions.borrow();
            let left = crate::string_identity::allocation(&arena, left)?;
            let right = crate::string_identity::allocation(&arena, right)?;
            Some(left == right)
        }
    }
}

fn same_proc_hash(left: &Value, right: &Value) -> Option<bool> {
    let (Value::Block { rid: a, frame: left, .. }, Value::Block { rid: b, frame: right, .. }) =
        (left, right) else { return None };
    // mruby XORs the body address with the shifted environment address.
    // With a common body or environment, the other address decides equality.
    (a == b || left == right).then_some(a == b && left == right)
}
