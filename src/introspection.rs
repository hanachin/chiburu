//! Reflect on method and ivar tables already known to the compiler.
use crate::{
    arrays::returning, builtins::Failure, dynamic::verify, machine::{Machine, Step}, value::Value,
};
use serde_json::Value as Json;
use std::{collections::BTreeMap, sync::OnceLock};

type Result<T> = std::result::Result<T, Failure>;

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, selector: &str, args: &[Value],
    implicit: bool, destination: usize,
) -> Result<Option<Step>> {
    let (visibility, instance) = match selector {
        "instance_variables" => {
            verify(m, owner, selector, implicit)?;
            if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
            let entries = ivars(m, receiver)?;
            return array(m, entries, destination);
        }
        "instance_methods" => ("visible", true),
        "public_instance_methods" => ("public", true),
        "protected_instance_methods" => ("protected", true),
        "private_instance_methods" => ("private", true),
        "methods" => ("visible", false),
        "singleton_methods" | "public_methods" => ("public", false),
        "protected_methods" => ("protected", false),
        "private_methods" => ("private", false),
        _ => return Ok(None),
    };
    let recurse = match args {
        [] => true,
        [flag] => flag.truth_known().ok_or("method listing needs a known inheritance flag")?,
        _ => return Err(crate::exceptions::wrong_arguments(args.len(), "0..1")),
    };
    let target = if instance {
        let Value::Class(target) = receiver else { return Ok(None) };
        target.as_ref()
    } else { owner };
    verify(m, owner, selector, implicit)?;
    let singleton = selector == "singleton_methods";
    if !recurse && !instance && matches!(receiver, Value::Class(class)
        if m.world.classes[class.as_ref()]["module"] != true
            && m.world.classes[class.as_ref()]["singleton_of"].is_null()
            && m.world.classes[class.as_ref()]["singleton_class"].is_null()
            && !m.world.request_singletons.contains_key(class.as_ref())
            && crate::namespaces::is_local(m, class)) {
        return array(m, Vec::new(), destination);
    }
    if singleton && !is_singleton(m, owner) {
        return array(m, Vec::new(), destination);
    }
    let scopes = if recurse { m.world.ancestors(target)? } else { vec![target.to_owned()] };
    let mut entries = BTreeMap::new();
    for scope in scopes {
        if singleton && !is_singleton(m, &scope) && m.world.classes[&scope]["module"] != true {
            break;
        }
        methods(m, &scope, visibility, singleton, &mut entries)?;
    }
    array(m, entries.into_iter().filter_map(|(name, present)| present.then_some(name)).collect(), destination)
}

fn is_singleton(m: &Machine, owner: &str) -> bool {
    m.world.request_singletons.contains_key(owner) || m.world.classes[owner]["singleton_of"].is_string()
}

fn methods(
    m: &Machine, owner: &str, visibility: &str, singleton: bool, listed: &mut BTreeMap<String, bool>,
) -> Result<()> {
    static NATIVE: OnceLock<Json> = OnceLock::new();
    let native = NATIVE.get_or_init(|| serde_json::from_str(include_str!("contracts/mruby_method_tables.json"))
        .expect("pinned mruby method tables"));
    let select = |actual| actual == visibility || visibility == "visible" && actual != "private";
    let row = &m.world.classes[owner];
    let masks = |name: &str| row["undefined_methods"].as_array()
        .is_some_and(|a| a.iter().any(|item| item == name));
    let removes = |name: &str| row["removed_native_methods"].as_array()
        .is_some_and(|a| a.iter().any(|item| item == name));
    let declared = |key: &str, default| m.world.snapshot["method_visibility"].get(key).and_then(Json::as_str).unwrap_or(default);
    if m.contracts.as_ref().is_some_and(|c| c.baseline_class(owner)) && native.get(owner).is_none() {
        return Err(format!("method listing needs the native table for {owner}").into());
    }
    let native_owner = crate::class_copy::native_origin(&m.world, owner).unwrap_or(owner);
    for (flag, names) in native[native_owner].as_object().into_iter().flatten() {
        for name in names.as_array().into_iter().flatten().filter_map(Json::as_str) {
            let key = format!("{owner}#{name}");
            if !removes(name) && select(declared(&key, flag.as_str())) {
                listed.entry(name.to_owned()).or_insert(!masks(name) || singleton);
            }
        }
    }
    let prefix = format!("{owner}#");
    for table in ["methods", "method_native_aliases"] {
        for (key, value) in m.world.snapshot[table].as_object().into_iter().flatten() {
            let Some(name) = key.strip_prefix(&prefix) else { continue };
            let core = m.world.snapshot["core_methods"].get(key);
            let rid = value.as_u64().or_else(|| value["irep"].as_u64());
            if core.is_some() && rid == core.and_then(Json::as_u64) { continue; }
            if select(declared(key, "public")) {
                listed.entry(name.to_owned()).or_insert(true);
            }
        }
    }
    if select("public") {
        for name in row["undefined_methods"].as_array().into_iter().flatten().filter_map(Json::as_str) {
            listed.entry(name.to_owned()).or_insert(singleton);
        }
    }
    Ok(())
}

fn ivars(m: &Machine, receiver: &Value) -> Result<Vec<String>> {
    let names = match receiver {
        Value::Class(owner) if crate::namespaces::is_local(m, owner) => m
            .state.world_ivars.get(receiver).into_iter().flat_map(|fields| fields.keys().cloned())
            .collect::<Vec<_>>(),
        Value::Local(_) => {
            let object = m.state.object(receiver)?;
            if !matches!(object.kind.as_str(), "Instance" | "Hash" | "Struct" | "Data" | "Array" | "Range") {
                return Err("instance_variables needs a represented layout".into());
            }
            // Records, Array and Range have no native ivar table.
            if matches!(object.kind.as_str(), "Struct" | "Data" | "Array" | "Range") {
                return Ok(Vec::new());
            }
            let mut names = Vec::new();
            for (key, value) in &object.ivars {
                if !ivar_name(key) { continue; }
                if crate::request_environment::shared(value).is_some() {
                    return Err("instance_variables needs known field presence".into());
                }
                let present = crate::instance_projection::slot_presence(value);
                if crate::branch_facts::known(m, &present).ok_or(Failure::Refine(present))? {
                    names.push(key.clone());
                }
            }
            names
        }
        Value::Nil | Value::Integer(_) | Value::Float(_) | Value::Bool(_) | Value::Symbol(_) | Value::Bytes(_) => vec![],
        Value::Dynamic { types: crate::expr::Types::BYTES, .. } => vec![],
        _ => return Err("instance_variables needs a represented ivar table".into()),
    };
    Ok(names.into_iter().filter(|name| ivar_name(name)).collect())
}

fn ivar_name(name: &str) -> bool {
    name.strip_prefix('@').is_some_and(crate::class_objects::identifier)
}

fn array(m: &mut Machine, entries: Vec<String>, destination: usize) -> Result<Option<Step>> {
    let items = entries.into_iter().map(|name| Value::Symbol(name.into())).collect();
    let (value, state) = m.state.allocate("Array", "Array", Default::default(), items);
    m.state = state;
    returning(m, value, destination)
}
