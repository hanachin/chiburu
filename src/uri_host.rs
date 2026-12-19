//! Admit the pinned URI facade before replacing its byte decoding with WIT.
use crate::{
    builtins::Failure,
    expr::{self, Encoding, PureOp, Types},
    host::{self, ContinueWith},
    machine::{Machine, Step},
    value::Value,
};
use serde_json::Value as Json;
use sha2::{Digest, Sha256};
use std::{collections::{BTreeMap, HashSet}, sync::OnceLock};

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

fn method(m: &mut Machine, name: &str, implicit: bool) -> Option<u64> {
    static METHODS: OnceLock<Json> = OnceLock::new();
    let methods = METHODS.get_or_init(|| {
        serde_json::from_str(include_str!("contracts/uri_methods.json")).expect("URI method pins")
    });
    let (rid, closure, key) = m
        .world
        .lookup(OWNER, name, implicit, true, false, None)
        .ok()??;
    let id = rid.to_string();
    let snapshot = m.world.snapshot.clone();
    let record = m.world.records.get(&rid)?;
    if key != format!("{OWNER}#{name}")
        || !closure.is_null()
        || snapshot["irep_nesting"][&id] != serde_json::json!(["URI"])
        || snapshot["irep_owners"][&id] != "URI"
        || !record["children"].as_array()?.is_empty()
    {
        return None;
    }
    let (actual, sites) = crate::source_literal_identity::normalize(
        record,
        Some((
            &snapshot["source_query_sites"],
            &snapshot["source_record_paths"],
        )),
    )
    .ok()?;
    let [site] = sites.as_slice() else {
        return None;
    };
    let selector = site["synthetic_name"].as_str()?;
    if actual != methods[name]
        || site["options"] != 0
        || !site["encoding"].is_null()
        || m.world
            .lookup(OWNER, selector, true, true, false, None)
            .ok()?
            .is_some()
    {
        return None;
    }
    Some(rid)
}

#[cfg(test)]
mod tests {
    #[test]
    fn uri_host_pins_match_the_runtime_sources() {
        super::source_contract().unwrap();
    }
}

fn table_matches(m: &Machine, value: &Value) -> bool {
    let Value::Saved(id) = value else {
        return false;
    };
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
    let bytes = |raw: &Json, must_be_frozen: bool| {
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
    true
}

pub(crate) fn eligible(m: &mut Machine, name: &str, implicit: bool) -> Option<()> {
    let facade = method(m, name, implicit)?;
    let implementation = method(m, "_decode_uri_component", true)?;
    let table = m
        .world
        .resolve_constant(implementation, "TBLDECWWWCOMP_", None)
        .ok()?;
    if m.world.resolve_constant(facade, "Encoding", None).ok()? != Value::Class("Encoding".into())
        || m.world
            .resolve_constant(implementation, "ArgumentError", None)
            .ok()?
            != Value::Class("ArgumentError".into())
        || !table_matches(m, &table)
    {
        return None;
    }
    if m.world
        .lookup(OWNER, "raise", true, true, false, None)
        .ok()?
        .is_some_and(|(_, closure, key)| !closure.is_null() || key != "Kernel#raise")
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
    let contracts = m.contracts.as_mut()?;
    for (owner, selectors) in [
        (
            "String",
            &[
                "b",
                "gsub",
                "__string_sub",
                "force_encoding",
                "to_s",
                "+",
                "length",
                "hash",
                "eql?",
                "downcase",
            ][..],
        ),
        ("Hash", &["[]"][..]),
        ("Encoding", &["name"][..]),
        ("Kernel", &["raise"][..]),
        ("Integer", &["+", "<="][..]),
        ("Regexp", &["match?", "match", "__search"][..]),
        ("MatchData", &["begin", "[]"][..]),
    ] {
        for selector in selectors {
            contracts
                .intrinsic(
                    &mut m.world,
                    owner,
                    selector,
                    selector.starts_with("__") || *selector == "raise",
                )
                .ok()?;
        }
    }
    for (owner, selector) in [
        (argument_error.as_str(), "exception"),
        (argument_error.as_str(), "new"),
        ("ArgumentError", "initialize"),
        ("ArgumentError", "exception"),
    ] {
        contracts
            .intrinsic(&mut m.world, owner, selector, true)
            .ok()?;
    }
    Some(())
}

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    owner: &str,
    name: &str,
    args: &[Value],
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if !m.building_graph()
        || owner != OWNER
        || *receiver != Value::Class("URI".into())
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
    if eligible(m, name, implicit).is_none() {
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
    let mut call = host::prepare(
        m,
        &Value::Class("Host::Uri".into()),
        "__wit_decode_component",
        &[
            input.clone(),
            Value::Bool(name == "decode_www_form_component"),
        ],
        true,
        &Value::Nil,
        destination,
    )?
    .ok_or("URI Host operation missing")?;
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
