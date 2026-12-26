//! Replace a resolved Ruby call only after checking the implementation and
//! its dependencies. A missed guard leaves the normal Ruby send in charge.
use crate::{
    builtins::Failure, machine::{Machine, Step}, source_literal_identity, value::Value, world::World,
};
use serde::Deserialize;
use serde_json::Value as Json;
use std::{collections::{BTreeMap, BTreeSet, HashMap}, rc::Rc, sync::OnceLock};

/// Only immutable evidence is shared. Each caller still records its own
/// dependencies and checks the live receiver and request state.
#[derive(Debug, Default)]
pub(crate) struct Cache {
    selectors: HashMap<(u64, &'static str), Rc<[String]>>,
    pub(crate) uri_tables: HashMap<u64, Rc<BTreeSet<u64>>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Definition {
    body: Json,
    #[serde(default)]
    literals: Vec<Literal>,
    #[serde(default)]
    children: Vec<Definition>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Literal {
    options: u64,
    encoding: Option<String>,
    interpolated: bool,
}

impl Definition {
    // Recurse over the trusted tree. A missing or extra child, a cycle in
    // the program or an unregistered literal cannot extend the traversal.
    fn matches(&self, world: &mut World, owner: &str, rid: u64, selectors: &mut Vec<String>) -> bool {
        let Some(record) = world.records.get(&rid).cloned() else { return false };
        let Some(children) = record["children"].as_array() else { return false };
        if children.len() != self.children.len() { return false; }
        let snapshot = world.snapshot.clone();
        let registry = (&snapshot["source_query_sites"], &snapshot["source_record_paths"]);
        let Ok((body, sites)) = source_literal_identity::normalize_sites(
            &record, Some(registry), |i| self.literals.get(i).is_some_and(|site| site.interpolated),
        ) else { return false };
        if body != self.body || sites.len() != self.literals.len() { return false; }
        for (site, literal) in sites.iter().zip(&self.literals) {
            let Some(selector) = site["synthetic_name"].as_str() else { return false };
            let encoding_matches = match &literal.encoding {
                None => site["encoding"].is_null(),
                Some(name) => site["encoding"].as_str() == Some(name.as_str()),
            };
            if site["options"] != literal.options || !encoding_matches
                || !matches!(world.lookup(owner, selector, true, true, false, None), Ok(None))
            {
                return false;
            }
            selectors.push(selector.to_owned());
        }
        children.iter().zip(&self.children).all(|(child, expected)| {
            child.as_u64().is_some_and(|id| expected.matches(world, owner, id, selectors))
        })
    }
}

/// The definition name selects the reference body. The actual owner is
/// used for lookup, including calls inherited or aliased by a subclass.
pub(crate) fn matches(m: &mut Machine, owner: &str, rid: u64, definition: &str) -> bool {
    static METHODS: OnceLock<BTreeMap<String, Definition>> = OnceLock::new();
    let methods = METHODS.get_or_init(|| serde_json::from_str(
        include_str!("contracts/delegated_methods.json")).expect("delegated Ruby method definitions"));
    let Some((name, body)) = methods.get_key_value(definition) else { return false };
    let key = (rid, name.as_str());
    let cached = m.world.delegation_cache().and_then(|cache| cache.selectors.get(&key).cloned());
    if let Some(selectors) = cached {
        // An inherited definition may run with a different lookup owner.
        return selectors.iter().all(|selector|
            matches!(m.world.lookup(owner, selector, true, true, false, None), Ok(None)));
    }
    let mut selectors = Vec::new();
    if !body.matches(&mut m.world, owner, rid, &mut selectors) { return false; }
    if let Some(mut cache) = m.world.delegation_cache() {
        cache.selectors.insert(key, selectors.into());
    }
    true
}

/// Dependencies reached by the replaced Ruby body still use Ruby dispatch.
/// A closed-over environment can change the meaning of identical bytecode.
pub(crate) fn lookup(m: &mut Machine, owner: &str, name: &str, implicit: bool)
    -> Result<Option<(u64, String)>, Failure> {
    Ok(m.world.lookup(owner, name, implicit, true, false, None)?
        .and_then(|(rid, closure, key)| closure.is_null().then_some((rid, key))))
}

pub(crate) fn standard_raise(m: &mut Machine, owner: &str) -> Result<bool, Failure> {
    Ok(m.world.lookup(owner, "raise", true, true, false, None)?
        .is_none_or(|(_, closure, key)| closure.is_null() && key == "Kernel#raise"))
}

pub(crate) fn class_constant(m: &mut Machine, rid: u64, name: &str) -> bool {
    m.world.resolve_constant(rid, name, None).ok() == Some(Value::Class(name.into()))
}

pub(crate) fn intrinsics(m: &mut Machine, methods: &[(&str, &[&str])], implicit: bool) -> bool {
    let Some(contracts) = m.contracts.as_mut() else { return false };
    methods.iter().all(|(owner, selectors)| selectors.iter().all(|selector|
        contracts.intrinsic(&mut m.world, owner, selector, implicit).is_ok()))
}

// The caller has already resolved visibility, receiver class and aliases.
// Only the private Multipart primitive has no Ruby method of its own.
pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, found: Option<&(u64, Json, String)>,
    args: &[Value], block: &Value, destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some((rid, closure, entry)) = found else {
        if *block == Value::Nil && name == "__decode" && owner == crate::rack_multipart::ADAPTER_OWNER {
            return crate::rack_multipart::decode(m, args, destination).map(Some);
        }
        return Ok(None);
    };
    if !closure.is_null() || m.contracts.is_none() { return Ok(None); }
    match block {
        Value::Nil if owner == "SingletonClass:URI" && m.building_graph() =>
            crate::uri_host::send(m, receiver, name, *rid, entry, args, destination),
        Value::Nil if entry == crate::rack_multipart::PARSER
            && matches!(receiver, Value::Class(class) if class.as_ref() == "Rack::Multipart::Parser") =>
            crate::rack_multipart::parse(m, owner, *rid, args, destination),
        Value::Block { .. } if m.building_graph() && matches!(args, [_, _] | [_, _, Value::Nil]) =>
            crate::rack_query::send(m, receiver, *rid, owner, args, block, destination),
        _ => Ok(None),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::{self, Delegated};
    use serde_json::json;

    #[test]
    fn checks_nested_code_and_each_registered_literal_on_the_actual_receiver() {
        let fixture: Json = serde_json::from_str(include_str!(
            "../validation/fixtures/rack-source-registration.json")).unwrap();
        let record = &fixture["record"];
        let (body, sites) = source_literal_identity::normalize(record,
            Some((&fixture["sites"], &fixture["paths"]))).unwrap();
        let parent = json!({
            "nlocals": 1, "nregs": 1, "rlen": 1, "clen": 0,
            "instructions": [], "catch_handlers": [], "symbols": [], "pool": []
        });
        let reference = Definition {
            body: parent.clone(), literals: vec![],
            children: vec![Definition {
                body, children: vec![],
                literals: sites.iter().map(|_| Literal {
                    options: 0, encoding: None, interpolated: false,
                }).collect(),
            }],
        };
        let mut root = parent;
        root["id"] = json!(1);
        root["children"] = json!([record["id"]]);
        let program = json!({
            "classes":{"Receiver":{"id":1}}, "methods":{}, "objects":[], "ireps":[root, record],
            "source_query_sites":fixture["sites"], "source_record_paths":fixture["paths"]
        });
        let matches = |program| reference.matches(&mut World::new(program).unwrap(), "Receiver", 1, &mut Vec::new());
        assert!(matches(program.clone()));
        for (pointer, value) in [
            ("/ireps/0/children", json!([])),
            ("/ireps/0/children/0", json!(1)),
            ("/ireps/1/instructions/0/op", json!("NOP")),
            ("/source_query_sites/3/options", json!(32)),
            ("/source_query_sites/2/encoding", json!("n")),
            ("/source_query_sites/1/pc", json!(9999)),
        ] {
            let mut changed = program.clone();
            *changed.pointer_mut(pointer).unwrap() = value;
            assert!(!matches(changed), "{pointer}");
        }
        let mut changed = program.clone();
        changed["source_query_sites"][3]["interpolated"] = json!(true);
        assert!(!matches(changed));
        let mut shadowed = program;
        let selector = sites[4]["synthetic_name"].as_str().unwrap();
        shadowed["methods"][format!("Receiver#{selector}")] = json!(1);
        assert!(!matches(shadowed));
    }

    #[test]
    fn record_errors_use_separate_slots_and_resume_with_a_ruby_hash() {
        let mut m = Machine::new(World::new(json!({
            "classes":{}, "methods":{}, "objects":[], "ireps":[]
        })).unwrap()).unwrap();
        let mut op = json!({
            "module":"example:reader", "name":"read",
            "result":{"kind":"result","args":[{"kind":"u32"}, {"kind":"record","fields":{
                "code":{"kind":"u32"}, "detail":{"kind":"string"}
            }}]}
        });
        let call = host::invocation(&mut m, "Host::Reader", &op, vec![], 0).unwrap();
        assert_eq!(call.error_start, Some(1));
        assert_eq!(call.outputs.len(), 3);
        assert_eq!(call.result, call.outputs[0].value);
        assert_eq!(m.state.object(&call.error).unwrap().pairs, vec![
            (Value::text("code"), call.outputs[1].value.clone()),
            (Value::text("detail"), call.outputs[2].value.clone()),
        ]);
        op["result"]["args"][1] = json!({"kind":"string"});
        let legacy = host::invocation(&mut m, "Host::Reader", &op, vec![], 0).unwrap();
        assert_eq!(legacy.error_start, None);
        assert_eq!(legacy.outputs.len(), 1);
        assert!(matches!(host::error(&legacy), Value::Error { .. }));
    }

    #[test]
    fn invalid_delegations_never_emit_a_host_event() {
        let mut m = Machine::new(World::new(json!({
            "classes":{}, "methods":{}, "objects":[], "ireps":[]
        })).unwrap()).unwrap();
        let before = m.expressions.borrow().nodes.len();
        let input = Value::text("a+b");
        let form = Value::Bool(true);
        for args in [
            [("form", form.clone()), ("input", input)],
            [("input", form.clone()), ("form", form)],
        ] {
            assert!(Delegated::Uri.invoke(&mut m, &args, 0).is_err());
        }
        for owner in ["Host::Multipart", "Host::Query"] {
            let result = host::prepare(&mut m, &Value::Class(owner.into()), "__wit_parse",
                &[], true, &Value::Nil, 0);
            assert!(matches!(result, Err(Failure::Refusal(message))
                if message.contains("unknown typed Host primitive")));
        }
        assert_eq!(m.expressions.borrow().nodes.len(), before);
    }

    #[test]
    fn a_shared_definition_still_checks_each_literal_receiver() {
        let entry = "SingletonClass:URI#decode_www_form_component";
        let token = "0123456789abcdef";
        let selector = format!("__chiburu_regexp_literal_{token}__");
        let mut m = Machine::new(World::new(json!({
            "objects":[], "ireps":[], "classes":{"Parent":{"id":1}, "Child":{"id":2,"super":1}},
            "methods":{format!("Child#{selector}"):7}
        })).unwrap()).unwrap();
        let reference: Json = serde_json::from_str(include_str!("contracts/delegated_methods.json")).unwrap();
        let mut record = reference[entry]["body"].clone();
        record["children"] = json!([]);
        record["id"] = json!(7);
        let index = record["symbols"].as_array().unwrap().iter()
            .position(|name| name == "__verified_regexp_literal__").unwrap();
        let pc = record["instructions"].as_array().unwrap().iter()
            .find(|ins| ins["op"] == "SSEND" && ins["args"][1] == index).unwrap()["pc"].as_u64().unwrap();
        record["symbols"][index] = json!(selector);
        let bytes = crate::value::hex(b"__verified_source_token__");
        let literal = record["pool"].as_array_mut().unwrap().iter_mut()
            .find(|row| row["bytes"] == bytes).unwrap();
        literal["bytes"] = json!(crate::value::hex(token.as_bytes()));
        m.world.records.insert(7, Rc::new(record));
        let snapshot = Rc::make_mut(&mut m.world.snapshot);
        snapshot["source_record_paths"] = json!({"7":"example.rb"});
        snapshot["source_query_sites"] = json!([{
            "irep":7, "synthetic_name":selector, "token":token, "source_path":"example.rb",
            "pc":pc, "kind":"regexp_literal", "options":0
        }]);
        m.world.cache_analysis();
        assert!(matches(&mut m, "Parent", 7, entry));
        assert!(m.world.delegation_cache().unwrap().selectors.contains_key(&(7, entry)));
        assert!(!matches(&mut m, "Child", 7, entry));
        assert!(matches(&mut m, "Parent", 7, entry));
        Rc::make_mut(&mut m.world.snapshot)["source_query_sites"][0]["token"] = json!("wrong");
        assert!(!matches(&mut m, "Parent", 7, entry));
    }
}
