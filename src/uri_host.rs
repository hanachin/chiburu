//! Admit the pinned URI facade before replacing its byte decoding with WIT.
use crate::{
    builtins::Failure,
    expr::{self, Encoding, PureOp, Types},
    host::{ContinueWith, Delegated},
    host_delegation as delegate,
    machine::{Machine, Step},
    value::Value,
};
use serde_json::Value as Json;
use sha2::{Digest, Sha256};
use std::{collections::{BTreeMap, BTreeSet, HashSet}, sync::OnceLock};

const OWNER: &str = "SingletonClass:URI";
pub(crate) const MODULE: &str = "chiburu:uri/uri@0.1.0+typed-buffer-core-v2+f694f40473b7471557036fbc";
pub(crate) const OPERATION: &str = "decode-component";

pub fn is_uri_decode(module: &str, name: &str) -> bool {
    module == MODULE && name == OPERATION
}

pub fn source_contract() -> Result<&'static BTreeMap<String, String>, String> {
    static SOURCES: OnceLock<Result<BTreeMap<String, String>, String>> = OnceLock::new();
    SOURCES.get_or_init(|| {
        let sources: BTreeMap<String, String> =
            serde_json::from_str(include_str!("contracts/uri_sources.json")).map_err(|e| e.to_string())?;
        let files = [
            ("uri.wit", include_bytes!("../compiler/ruby/host/uri.wit").as_slice()),
            ("uri-service.mjs", include_bytes!("../compiler/ruby/host/uri-service.mjs").as_slice()),
            ("uri-runtime.mjs", include_bytes!("../compiler/ruby/host/uri-runtime.mjs").as_slice()),
            ("relative-image.mjs", include_bytes!("../compiler/ruby/host/relative-image.mjs").as_slice()),
            ("generated/uri.json", include_bytes!("contracts/uri.json").as_slice()),
            ("generated/uri-binding.mjs", include_bytes!("../compiler/ruby/host/generated/uri-binding.mjs").as_slice()),
            ("generate-uri.rb", include_bytes!("../compiler/ruby/host/generate-uri.rb").as_slice()),
        ];
        if sources.len() != files.len() {
            return Err("URI Host source contract file set changed".into());
        }
        for (file, bytes) in files {
            let file = format!("host/{file}");
            if sources.get(&file) != Some(&format!("{:x}", Sha256::digest(bytes))) {
                return Err(format!("URI Host source contract changed: {file}"));
            }
        }
        Ok(sources)
    }).as_ref().map_err(Clone::clone)
}

fn method(m: &mut Machine, name: &str, rid: u64, entry: &str) -> bool {
    let id = rid.to_string();
    entry == format!("{OWNER}#{name}")
        && m.world.snapshot["irep_nesting"][&id] == serde_json::json!(["URI"])
        && m.world.snapshot["irep_owners"][&id] == "URI"
        && delegate::matches(m, OWNER, rid, entry)
}

// Rack relies on this decoder even when direct URI Host calls are disabled.
pub(crate) fn form_decoder(m: &mut Machine) -> bool {
    let name = "decode_www_form_component";
    let Ok(Some((rid, entry))) = delegate::lookup(m, OWNER, name, false) else { return false };
    eligible(m, name, rid, &entry).is_some()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::rc::Rc;

    #[test]
    fn table_proof_tracks_all_inputs_and_rechecks_request_writes() {
        let hex = b"0123456789ABCDEFabcdef";
        let mut objects = Vec::new();
        let mut entries = Vec::new();
        let mut add = |name: &[u8], byte: u8| {
            let key = objects.len() as u64 + 1;
            objects.push(json!({"id":key,"kind":"String","bytes":crate::value::hex(name),"frozen":true}));
            objects.push(json!({"id":key+1,"kind":"String","bytes":format!("{byte:02x}"),"string_mode":"binary"}));
            entries.push(json!([{"ref":key}, {"ref":key+1}]));
        };
        add(b"+", b' ');
        for &a in hex {
            for &b in hex {
                let byte = u8::from_str_radix(&format!("{}{}", a as char, b as char), 16).unwrap();
                add(&[b'%', a, b], byte);
            }
        }
        objects.push(json!({"id":0, "kind":"Hash", "entries":entries, "frozen":true}));
        let mut m = Machine::new(crate::world::World::new(json!({
            "objects":objects, "classes":{}, "methods":{}, "ireps":[]
        })).unwrap()).unwrap();
        m.world.cache_analysis();
        let table = Value::Saved(0);
        assert!(table_matches(&m, &table));
        assert!(m.world.delegation_cache().unwrap().uri_tables.contains_key(&0));
        crate::load_hints::inputs::start(1, 0);
        let hit = table_matches(&m, &table);
        let inputs = crate::load_hints::inputs::finish();
        assert!(hit);
        assert_eq!(inputs.objects, (0..=970).collect());
        let mut sibling = m.clone();
        sibling.state.aliases.insert(Value::Saved(2), Value::text("changed"));
        assert!(!table_matches(&sibling, &table));
        assert!(table_matches(&m, &table));
        Rc::make_mut(&mut m.shared_saved_collections).insert(0, Value::Nil);
        assert!(!table_matches(&m, &table));
        sibling.state.aliases.clear();
        Rc::make_mut(&mut sibling.world.objects)[&2]["bytes"] = json!("21");
        assert!(!table_matches(&sibling, &table));
    }

    #[test]
    fn uri_host_pins_match_the_runtime_sources() {
        super::source_contract().unwrap();
    }
}

fn table_matches(m: &Machine, value: &Value) -> bool {
    let Value::Saved(id) = value else {
        return false;
    };
    let cached = m.world.delegation_cache().and_then(|cache| cache.uri_tables.get(id).cloned());
    if let Some(ids) = cached {
        crate::load_hints::inputs::objects(&ids);
        // A Saved value can only change through an alias or promotion to
        // a shared array. Check the request's changes, not all 970 strings.
        let unchanged = |id: &u64| {
            let saved = Value::Saved(*id);
            !ids.contains(id) || m.resolve(&saved) == saved || m.saved_unchanged(*id)
        };
        return m.state.aliases.keys().all(|key| match key {
            Value::Saved(id) => unchanged(id),
            _ => true,
        }) && m.shared_saved_collections.keys().all(unchanged);
    }
    let Some(table) = m.world.objects.get(id) else {
        return false;
    };
    if table["kind"] != "Hash"
        || !(table["class"].is_null() || table["class"] == "Hash")
        || !table["singleton_class"].is_null()
        || !table["default_proc"].is_null()
        || !table["default"].is_null()
        || !matches!(table["compare_by_identity"], Json::Null | Json::Bool(false))
        || table["frozen"] != true
        || (m.resolve(value) != *value && !m.saved_unchanged(*id))
    {
        return false;
    }
    let Some(entries) = table["entries"]
        .as_array()
        .filter(|rows| rows.len() == 22 * 22 + 1)
    else {
        return false;
    };
    let mut ids = BTreeSet::from([*id]);
    let mut bytes = |raw: &Json, must_be_frozen: bool| {
        let (id, text) = m.world.saved_reference(raw).ok()?;
        if text["kind"] != "String"
            || !(text["class"].is_null() || text["class"] == "String")
            || (must_be_frozen && text["frozen"] != true)
            || !text["singleton_class"].is_null()
        {
            return None;
        }
        let data = crate::value::unhex(text["bytes"].as_str()?).ok()?;
        if !data.is_ascii() && text["string_mode"] != "binary" {
            return None;
        }
        let resolved = m.resolve(&Value::Saved(id));
        if resolved != Value::Saved(id) && !m.saved_unchanged(id) {
            return None;
        }
        ids.insert(id);
        Some(data)
    };
    let mut seen = HashSet::new();
    for pair in entries {
        let Some([key, value]) = pair.as_array().map(Vec::as_slice) else {
            return false;
        };
        let (Some(key), Some(value)) = (bytes(key, true), bytes(value, false)) else {
            return false;
        };
        let expected = match key.as_slice() {
            b"+" => Some(b' '),
            [b'%', hi, lo] => char::from(*hi)
                .to_digit(16)
                .zip(char::from(*lo).to_digit(16))
                .map(|(hi, lo)| (16 * hi + lo) as u8),
            _ => None,
        };
        if value.len() != 1 || expected != value.first().copied() || !seen.insert(key) {
            return false;
        }
    }
    if let Some(mut cache) = m.world.delegation_cache() {
        cache.uri_tables.insert(*id, ids.into());
    }
    true
}

fn eligible(m: &mut Machine, name: &str, facade: u64, entry: &str) -> Option<()> {
    if !method(m, name, facade, entry) { return None; }
    let inner = "_decode_uri_component";
    let (implementation, key) = delegate::lookup(m, OWNER, inner, true).ok()??;
    if !method(m, inner, implementation, &key) { return None; }
    let table = m.world.resolve_constant(implementation, "TBLDECWWWCOMP_", None).ok()?;
    if !delegate::class_constant(m, facade, "Encoding")
        || !delegate::class_constant(m, implementation, "ArgumentError")
        || !table_matches(m, &table)
        || !delegate::standard_raise(m, OWNER).ok()?
    {
        return None;
    }
    let argument_error = m
        .world
        .owner(&Value::Class("ArgumentError".into()), &m.state)
        .ok()?;
    let primitive_owner = m.world.owner(&Value::Class("Host::Uri".into()), &m.state).ok();
    if primitive_owner.is_some_and(|owner| {
        !matches!(m.world.lookup(&owner, "__wit_decode_component", true, true, false, None), Ok(None))
    }) {
        return None;
    }
    let public = delegate::intrinsics(m, &[
        ("String", &["b", "gsub", "force_encoding", "to_s", "+", "length", "hash", "eql?", "downcase"]),
        ("Hash", &["[]"]),
        ("Encoding", &["name"]),
        ("Integer", &["+", "<="]),
        ("Regexp", &["match?", "match"]),
        ("MatchData", &["begin", "[]"]),
    ], false);
    (public && delegate::intrinsics(m, &[
        ("String", &["__string_sub"]),
        ("Kernel", &["raise"]),
        ("Regexp", &["__search"]),
        (argument_error.as_str(), &["exception", "new"]),
        ("ArgumentError", &["initialize", "exception"]),
    ], true)).then_some(())
}

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, name: &str, rid: u64, entry: &str,
    args: &[Value], destination: usize,
) -> Result<Option<Step>, Failure> {
    if *receiver != Value::Class("URI".into())
        || !matches!(name, "decode_www_form_component" | "decode_uri_component")
        || !std::env::var_os("CHIBURU_URI_HOST").is_some_and(|value| value == "1")
    {
        return Ok(None);
    }
    let ([input] | [input, _]) = args else {
        return Ok(None);
    };
    if expr::types(input) != Some(Types::BYTES) {
        return Ok(None);
    }
    let result_encoding = if let Some(target) = args.get(1) {
        [Encoding::Utf8, Encoding::Binary, Encoding::Ascii]
            .into_iter()
            .find(|&mode| crate::string_encoding::saved(m, mode).as_ref() == Ok(target))
    } else {
        crate::string_encoding::saved(m, Encoding::Utf8)
            .ok()
            .map(|_| Encoding::Utf8)
    };
    let Some(result_encoding) = result_encoding else {
        return Ok(None);
    };
    if eligible(m, name, rid, entry).is_none() {
        return Ok(None);
    }
    source_contract()?;
    if !m.expressions.borrow().known_valid(input) {
        let test = m.expressions.borrow_mut().apply(
            PureOp::ValidEncoding,
            vec![input.clone()],
            Types::BOOL,
        );
        match crate::branch_facts::known(m, &test) {
            Some(true) => {}
            Some(false) => {
                // The wire carries raw bytes. The precise input encoding is
                // only needed for the error text. Binary is valid by definition.
                let ascii = crate::string_encoding::is_encoding(m, input, Encoding::Ascii);
                let name = match crate::branch_facts::known(m, &ascii) {
                    Some(true) => "US-ASCII",
                    Some(false) => "UTF-8",
                    None => return Ok(Some(Step::Refine { value: ascii, nil_test: false })),
                };
                let message = {
                    let mut arena = m.expressions.borrow_mut();
                    // Each raise creates a message that can leave this callback.
                    let bytes = arena.fresh_copy(Value::text(&format!("invalid byte sequence in {name}")));
                    arena.encoded(bytes, Encoding::Binary, Types::BYTES)
                };
                return Ok(Some(Step::Complete(crate::exceptions::argument_error(m, message)?)));
            }
            None => {
                return Ok(Some(Step::Refine {
                    value: test,
                    nil_test: false,
                }))
            }
        }
    }
    let mut call = Delegated::Uri.invoke(m, &[
        ("input", input.clone()), ("form", Value::Bool(name == "decode_www_form_component")),
    ], destination)?;
    let [valid, output] = &call.outputs[..] else {
        return Err("URI Host output schema changed".into());
    };
    if !is_uri_decode(&call.module, &call.name) {
        return Err("URI Host operation identity changed".into());
    }
    let mut arena = m.expressions.borrow_mut();
    call.result = arena.encoded(output.value.clone(), result_encoding, Types::BYTES);
    let prefix = arena.apply(
        PureOp::Concat,
        vec![Value::text("invalid %-encoding ("), input.clone()],
        Types::BYTES,
    );
    let message = arena.apply(PureOp::Concat, vec![prefix, Value::text(")")], Types::BYTES);
    call.chunked_uri = true;
    call.continue_with = Some(Box::new(ContinueWith::ArgumentError {
        valid: valid.value.clone(),
        message,
    }));
    Ok(Some(Step::Host(call)))
}
