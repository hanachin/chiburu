//! Source-only qualification of a saved Instance and its frozen descendants.
//! Request-local overlays are checked separately on every summary lookup.
use indexmap::IndexMap;
use serde_json::Value;
use std::collections::BTreeSet;

fn value(value: &Value, pending: &mut Vec<u64>) -> Option<()> {
    match value {
        Value::Null | Value::Bool(_) => Some(()),
        Value::Number(number) if !number.to_string().bytes().any(|b| matches!(b,b'.'|b'e'|b'E')) => Some(()),
        Value::Object(object) if object.len() == 1 => {
            if let Some(id) = object.get("ref") {
                pending.push(id.as_u64()?);
                Some(())
            } else if object.get("symbol").and_then(Value::as_u64).is_some() { Some(()) }
            else { None }
        }
        _ => None,
    }
}

fn empty(value: Option<&Value>) -> bool {
    match value {
        None | Some(Value::Null) => true,
        Some(Value::Object(v)) => v.is_empty(),
        _ => false,
    }
}

pub(crate) fn qualify(objects: &IndexMap<u64, Value>, root: u64) -> Option<Vec<u64>> {
    let mut seen = BTreeSet::new();
    let mut pending = vec![root];
    while let Some(id) = pending.pop() {
        if !seen.insert(id) { continue; }
        let object = objects.get(&id)?.as_object()?;
        let kind = object.get("kind")?.as_str()?;
        if seen.len() > 256 || !object.contains_key("frozen")
            || object.get("singleton_class").is_some_and(|v| !v.is_null() && v != &Value::Bool(false))
            || id == root && kind != "Instance"
            || id != root && object.get("frozen") != Some(&Value::Bool(true))
        { return None; }
        let allowed: &[&str] = match kind {
            "Instance" => &["id","kind","class","ivars","shape_id","frozen"],
            "String" => &["id","kind","bytes","encoding","string_mode","frozen","ivars"],
            "Hash" => &["id","kind","default","default_proc","default_mode","compare_by_identity","ruby2_keywords_hash","frozen","entries","key_hashes"],
            "Array" => &["id","kind","frozen","elements","ivars"],
            _ => return None,
        };
        if object.keys().any(|key| !allowed.contains(&key.as_str())) { return None; }
        match kind {
            "Instance" => for child in object.get("ivars")?.as_object()?.values() { value(child, &mut pending)?; },
            "String" => if !empty(object.get("ivars")) { return None; },
            "Array" => {
                if !empty(object.get("ivars")) { return None; }
                for child in object.get("elements")?.as_array()? { value(child, &mut pending)?; }
            }
            "Hash" => {
                if object.get("default_proc").is_some_and(|v| !v.is_null()) { return None; }
                value(object.get("default").unwrap_or(&Value::Null), &mut pending)?;
                for pair in object.get("entries")?.as_array()? {
                    for child in pair.as_array()? { value(child, &mut pending)?; }
                }
            }
            _ => unreachable!(),
        }
    }
    Some(seen.into_iter().collect())
}
