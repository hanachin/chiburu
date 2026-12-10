//! Checked adapter replacement. The initialized Ruby method world remains authoritative.
use crate::{admission::Contracts, value::Value, world::World};
use serde_json::{Map, Value as J};
fn tree(world: &World, id: u64) -> Result<J, String> {
    let r = world.records.get(&id).ok_or("boundary method missing")?;
    let mut m = Map::new();
    for k in [
        "nlocals",
        "nregs",
        "rlen",
        "clen",
        "instructions",
        "catch_handlers",
        "pool",
        "symbols",
    ] {
        m.insert(k.into(), r[k].clone());
    }
    let children = r["children"]
        .as_array()
        .ok_or("boundary children")?
        .iter()
        .map(|id| tree(world, id.as_u64().ok_or("boundary child id")?))
        .collect::<Result<Vec<_>, _>>()?;
    m.insert("children".into(), J::Array(children));
    Ok(J::Object(m))
}
fn bindings(world: &mut World, id: u64, parent: u64) -> Result<(), String> {
    let scope = if world.snapshot["irep_nesting"].get(id.to_string()).is_some() {
        id
    } else {
        parent
    };
    let r = world.records[&id].clone();
    for i in r["instructions"]
        .as_array()
        .ok_or("boundary instructions")?
    {
        if i["op"] == "GETCONST" {
            let name = r["symbols"][i["args"][1].as_u64().ok_or("boundary symbol")? as usize]
                .as_str()
                .ok_or("boundary symbol name")?;
            if matches!(name, "Host" | "String")
                && crate::application::lexical(world, scope, name)? != Value::Class(name.into())
            {
                return Err(format!("boundary lexical constant changed: {name}"));
            }
        }
    }
    for id in r["children"].as_array().ok_or("boundary children")? {
        bindings(world, id.as_u64().ok_or("boundary child")?, scope)?
    }
    Ok(())
}
pub fn unwrap(
    world: &mut World,
    contracts: &mut Contracts,
    receiver: Value,
) -> Result<(Value, bool), String> {
    let Value::Saved(id) = receiver else {
        return Ok((receiver, false));
    };
    let object = world
        .objects
        .get(&id)
        .ok_or("boundary receiver missing")?
        .clone();
    if object["class"] != "Host::Rack::Boundary" {
        return Ok((Value::Saved(id), false));
    }
    if object["kind"] != "Instance"
        || object.get("singleton_class").is_some_and(|v| !v.is_null())
        || !object["ivars"]
            .as_object()
            .is_some_and(|m| m.len() == 1 && m.contains_key("@app"))
    {
        return Err("Rack byte boundary layout changed".into());
    }
    let contract: J = serde_json::from_str(include_str!("contracts/rack_boundary.json"))
        .map_err(|e| e.to_string())?;
    for (key, want) in contract["methods"]
        .as_object()
        .ok_or("boundary contract methods")?
    {
        let (owner, name) = key.split_once('#').ok_or("boundary method key")?;
        let (rid, closure, selected) = world
            .lookup(owner, name, true, false, false, None)?
            .ok_or("boundary dispatch missing")?;
        if !closure.is_null() || selected != *key || tree(world, rid)? != *want {
            return Err(format!("Rack byte boundary method changed: {key}"));
        }
        bindings(world, rid, rid)?;
    }
    for (owner, name, want) in [
        ("Object", "Host", "Host"),
        ("Host", "Rack", "Host::Rack"),
        ("Host::Rack", "Input", "Host::Rack::Input"),
        ("Object", "String", "String"),
    ] {
        let v = world
            .constant(owner, name, false)?
            .ok_or("boundary constant missing")?;
        if world.decode(&v)? != Value::Class(want.into()) {
            return Err("boundary constant rebound".into());
        }
    }
    for (owner, names) in [
        ("Hash", vec!["each", "[]=", "[]"]),
        ("String", vec!["b", "include?", "is_a?"]),
    ] {
        for name in names {
            contracts.intrinsic(world, owner, name, false)?
        }
    }
    Ok((world.decode(&object["ivars"]["@app"])?, true))
}
