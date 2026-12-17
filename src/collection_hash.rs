//! Hash scalars and source-known collections with mruby's visible #hash rules.
use crate::wasm_commands::Code;
use crate::{
    arrays::{returning, returning_with_action},
    builtins::Failure,
    dynamic::verify,
    expr::{self, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};
use num_traits::ToPrimitive;

type R<T> = Result<T, Failure>;
const SEED: u32 = 12347;
const BUDGET: usize = 8192;

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value],
    implicit: bool, destination: usize,
) -> R<Option<Step>> {
    if name != "hash" {
        return Ok(None);
    }
    let scalar = matches!(receiver, Value::Integer(_) | Value::Float(_) | Value::Nil | Value::Bool(_))
        || matches!(expr::types(receiver), Some(Types::INT | Types::BOOL));
    let collection = m.state.object(receiver).is_ok_and(|object| {
        matches!(object.kind.as_str(), "Array" | "Hash" | "Range")
    }) || expr::types(receiver) == Some(Types::ARRAY);
    if !scalar && !collection {
        return Ok(None);
    }
    if expr::types(receiver) != Some(Types::BOOL) || matches!(receiver, Value::Bool(_)) {
        verify(m, owner, name, implicit)?;
    }
    if !args.is_empty() {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    }
    let value = known_hash(m, receiver)?;
    if matches!(value, Value::Dynamic { .. }) && !m.pure_array_callback {
        let (value, action) = crate::predicate_values::snapshot(m, value)?;
        return returning_with_action(m, value, destination, Some(action));
    }
    returning(m, value, destination)
}

pub(crate) fn known_hash(m: &mut Machine, value: &Value) -> R<Value> {
    Hashing { path: Vec::new(), remaining: BUDGET }.value(m, value)
}

struct Hashing {
    path: Vec<Value>,
    remaining: usize,
}

impl Hashing {
    fn value(&mut self, m: &mut Machine, value: &Value) -> R<Value> {
        self.remaining = self.remaining.checked_sub(1)
            .ok_or(Failure::Budget("collection hash exceeds evaluation budget".into()))?;
        if self.path.len() >= 128 {
            return Err(Failure::Budget("collection hash exceeds nesting budget".into()));
        }
        let value = m.materialize(value)?;
        if crate::hash_keys::rebuilding(m, &value) {
            return Err("callback hashes a Hash index during rebuild".into());
        }
        if matches!(&value, Value::Dynamic { types: Types::BOOL, .. }) {
            for owner in ["TrueClass", "FalseClass"] {
                verify(m, owner, "hash", false)?;
            }
            return m.expressions.borrow_mut().select(value, Value::int(12), Value::int(4)).map_err(Into::into);
        }
        let owner = m.world.owner(&value, &m.state)?;
        verify(m, &owner, "hash", false)?;
        match value {
            Value::Integer(ref integer) => {
                let number = integer.to_i64().ok_or("Integer hash requires a machine Integer")?;
                Ok(Value::int(i64::from(bytes_hash(&number.to_le_bytes()))))
            }
            Value::Float(bits) => {
                let normalized = if f64::from_bits(bits) == 0.0 { 0 } else { bits };
                Ok(Value::int(i64::from(bytes_hash(&normalized.to_le_bytes()))))
            }
            Value::Nil => Ok(Value::int(0)),
            Value::Bool(value) => Ok(Value::int(if value { 12 } else { 4 })),
            _ if expr::types(&value) == Some(Types::INT) => {
                let mut arena = m.expressions.borrow_mut();
                if !arena.integer_interval(&value, 64).is_some_and(|(min, max)| {
                    min >= i64::MIN as i128 && max <= i64::MAX as i128
                }) {
                    return Err("Integer hash needs a represented machine Integer".into());
                }
                Ok(arena.apply(PureOp::IntegerHash, vec![value], Types::INT))
            }
            _ if expr::types(&value) == Some(Types::BYTES) =>
                crate::dynamic::send(m, &value, "hash", &[], false)?
                    .ok_or_else(|| "String hash needs represented bytes".into()),
            _ => self.collection(m, &owner, &value),
        }
    }

    fn collection(&mut self, m: &mut Machine, owner: &str, value: &Value) -> R<Value> {
        if let Some(kind) = crate::collection_equality::known_kind(m, value)? {
            verify_enumerable(m, owner)?;
            if self.path.contains(value) {
                return Ok(Value::int(0));
            }
            self.path.push(value.clone());
            let entries = m.state.object(value)?;
            let mut result = Value::int(i64::from(SEED));
            if kind == "Array" {
                for (index, item) in entries.data.clone().iter().enumerate() {
                    let item = self.value(m, item)?;
                    result = mix(m, result, item, index);
                }
            } else {
                for (index, (key, entry)) in entries.pairs.clone().iter().enumerate() {
                    verify(m, "Array", "hash", false)?;
                    verify_enumerable(m, "Array")?;
                    let key = self.value(m, key)?;
                    let entry = self.value(m, entry)?;
                    let pair = mix(m, Value::int(i64::from(SEED)), key, 0);
                    let pair = mix(m, pair, entry, 1);
                    result = mix(m, result, pair, index);
                }
            }
            self.path.pop();
            return Ok(result);
        }
        if m.state.object(value).is_ok_and(|object| object.kind == "Range" && object.class == "Range") {
            return self.range(m, value);
        }
        if expr::types(value) == Some(Types::ARRAY)
            || matches!(value, Value::Local(id) if m.state.runtime_arrays.contains_key(id))
        {
            return runtime_array(m, owner, value);
        }
        Err("hash needs represented scalars or a known collection".into())
    }

    fn range(&mut self, m: &mut Machine, value: &Value) -> R<Value> {
        for selector in ["begin", "end", "exclude_end?"] {
            verify(m, "Range", selector, false)?;
        }
        let [start, end, Value::Bool(exclusive)] = m.state.object(value)?.data.as_slice() else {
            return Err(Failure::Ruby(Value::error_with_message(
                "ArgumentError", Value::text("uninitialized range"),
            )));
        };
        let (start, end, exclusive) = (start.clone(), end.clone(), *exclusive);
        if self.path.contains(value) {
            return Err("recursive Range hash requires a Ruby callback".into());
        }
        self.path.push(value.clone());
        let start = self.value(m, &start)?;
        let end = self.value(m, &end)?;
        self.path.pop();
        if let (Ok(start), Ok(end)) = (start.small(), end.small()) {
            return Ok(Value::int((start ^ end) + i64::from(exclusive)));
        }
        Ok(m.expressions.borrow_mut().apply(
            PureOp::RangeHash { exclusive }, vec![start, end], Types::INT,
        ))
    }
}

fn mix(m: &Machine, previous: Value, item: Value, index: usize) -> Value {
    let shift = (index % 16) as u8;
    if let (Ok(previous), Ok(item)) = (previous.small(), item.small()) {
        return Value::int(previous ^ i64::from((item as u32) << shift));
    }
    m.expressions.borrow_mut().apply(PureOp::CollectionHashMix { shift }, vec![previous, item], Types::INT)
}

fn runtime_array(m: &mut Machine, owner: &str, value: &Value) -> R<Value> {
    if owner != "Array" {
        return Err("runtime Array hash needs an exact Array".into());
    }
    verify_enumerable(m, owner)?;
    let array = crate::arrays::scalar_array(m, value)?;
    let (types, _) = m.expressions.borrow().element(&array).ok_or("Array hash needs known element types")?;
    if !types.subset(Types(15)) {
        return Err("Array hash needs scalar elements".into());
    }
    if types.subset(Types::NIL) {
        return Ok(Value::int(i64::from(SEED)));
    }
    for (domain, _, class) in m.world.runtime_classes.clone().iter() {
        if types.contains(domain) {
            verify(m, class, "hash", false)?;
        }
    }
    Ok(m.expressions.borrow_mut().apply(
        PureOp::ScalarArrayHash { elements: types }, vec![array], Types::INT,
    ))
}

/// A key's numerical hash may contain an mruby Symbol ID, even though the
/// compiler can prove that reading it is pure. Keep this proof private to
/// indexed Hash storage. It cannot stand in for the Ruby Integer from #hash.
pub(crate) fn prove_private_native_hash(m: &mut Machine, key: &Value) -> R<bool> {
    fn walk(m: &mut Machine, key: &Value, seen: &mut std::collections::HashSet<Value>) -> R<bool> {
        let key = m.materialize(key)?;
        if crate::hash_keys::rebuilding(m, &key) {
            return Err("callback hashes a Hash index during rebuild".into());
        }
        if !seen.insert(key.clone()) { return Ok(true); }
        if seen.len() > BUDGET { return Err("Hash graph exceeds its analysis budget".into()); }
        let owner = m.world.owner(&key, &m.state)?;
        if owner == "Array" || owner == "Hash" {
            if crate::collection_equality::known_kind(m, &key)? != Some(owner.as_str()) { return Ok(false); }
            verify(m, &owner, "hash", false)?;
            verify_enumerable(m, &owner)?;
            let object = m.state.object(&key)?.clone();
            for value in object.data.iter().chain(object.pairs.iter().flat_map(|(k,v)| [k,v])) {
                if !walk(m, value, seen)? { return Ok(false); }
            }
            return Ok(true);
        }
        if matches!(key, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Symbol(_))
            || expr::types(&key) == Some(Types::BYTES) {
            verify(m, &owner, "hash", false)?;
            return Ok(true);
        }
        Ok(false)
    }
    walk(m, key, &mut std::collections::HashSet::new())
}

fn verify_enumerable(m: &mut Machine, owner: &str) -> R<()> {
    let canonical = m.world.ancestors(owner)?.iter().find_map(|ancestor| {
        let key = format!("{ancestor}#hash");
        m.world.snapshot["core_methods"][&key].as_u64().map(|_| ancestor.as_str())
    }) == Some("Enumerable");
    if !canonical {
        return Err("collection hash needs the canonical Enumerable implementation".into());
    }
    for (selector, implicit) in [("each", false), ("__method_recursive?", true), ("__update_hash", true)] {
        verify(m, owner, selector, implicit)?;
    }
    Ok(())
}

pub(crate) fn bytes_hash(bytes: &[u8]) -> u32 {
    bytes.iter().fold(0x811c9dc5, |hash, byte| hash.wrapping_mul(0x01000193) ^ u32::from(*byte))
}

#[chiburu_wasm_templates::lower]
pub(crate) fn array_wat(domains: &std::collections::BTreeSet<u16>) -> Code {
    let mut wat = Code::new();
    for &domain in domains {
        let types = Types(domain);
        let mut part = "(i32.const 0)".to_owned();
        for (kind, tag, value) in [
            (Types::INT, 1, "(call $collection_integer_hash (i64.load offset=8 (local.get $item)))"),
            (Types::BOOL, 2, "(select (i32.const 12) (i32.const 4) (i32.load offset=4 (local.get $item)))"),
            (Types::BYTES, 3, "(i32.load offset=8 (call $string_hash (local.get $item)))"),
        ] {
            if !types.contains(kind) {
                continue;
            }
            part = if types == kind {
                value.to_owned()
            } else {
                format!("(if (result i32) (i32.eq (i32.load8_u (local.get $item)) (i32.const {tag})) (then {value}) (else {part}))")
            };
        }
        if types.contains(Types::NIL) {
            part = format!("(if (result i32) (i32.eqz (local.get $item)) (then (i32.const 0)) (else {part}))");
        }
        wat.push_str(&include_str!("collection_array_hash.wat")
            .replace("{{domain}}", &domain.to_string()).replace("{{part}}", &part));
    }
    wat
}
