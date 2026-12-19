//! Lower Rack's wire query parsing to a synchronous request-time Host call.
use crate::{
    builtins::Failure,
    expr::{self, Encoding, Types},
    host::{self, ContinueWith, Scalar, WireArgument},
    machine::{Machine, Step},
    value::Value,
};
use serde_json::Value as Json;
use sha2::{Digest, Sha256};
use std::sync::OnceLock;

// Only the producer and its component decoder are replaced by the wire
// service. The caller, its block and the subsequent uses are ordinary Ruby.
const EACH: &str = "0098de38903c380da6c86dbf28aab3cb787a86b7e4d159afbfc3ae637b5defcc";
const UNESCAPE: &str = "847755ede828cc287f953a9932e92f5d8b7220a7cb441ffa9f8a8f3057560d0c";

fn identity(m: &mut Machine, owner: &str, rid: u64, depth: usize) -> Option<Json> {
    let record = m.world.records.get(&rid).filter(|_| depth < 4)?.clone();
    let snapshot = m.world.snapshot.clone();
    // The standard separator excludes the interpolated regexp branch of
    // the producer. Patterns in its blocks must be static and option-free.
    let (mut body, sites) = crate::source_literal_identity::normalize_sites(
        &record, Some((&snapshot["source_query_sites"], &snapshot["source_record_paths"])), depth == 0,
    ).ok()?;
    for site in sites {
        let selector = site["synthetic_name"].as_str()?;
        let options_match = if depth == 0 {
            site["options"] == 32 && site["encoding"] == "n"
        } else {
            site["options"] == 0 && site["encoding"].is_null()
        };
        if !options_match || m.world.lookup(owner, selector, true, true, false, None).ok()?.is_some() {
            return None;
        }
    }
    let children = record["children"].as_array()?.iter()
        .map(|child| identity(m, owner, child.as_u64()?, depth + 1)).collect::<Option<Vec<_>>>()?;
    body["children"] = Json::Array(children);
    Some(body)
}

fn source_matches(m: &mut Machine, owner: &str, rid: u64, expected: &str) -> bool {
    identity(m, owner, rid, 0)
        .is_some_and(|body| format!("{:x}", Sha256::digest(body.to_string().as_bytes())) == expected)
}

fn ampersand(m: &mut Machine, value: &Value) -> bool {
    let value = m.resolve(value);
    let content = m.expressions.borrow().literal_bytes(&value)
        .or_else(|| crate::request_environment::text_bytes(m, &value).map(|bytes| bytes.as_ref().clone()));
    content.as_deref() == Some(b"&")
}

fn standard_separator(m: &mut Machine, rid: u64, separator: &Value) -> bool {
    let constant = if *separator == Value::Nil {
        m.world.resolve_constant(rid, "DEFAULT_SEP", None).ok()
    } else if ampersand(m, separator) {
        m.world.resolve_constant(rid, "COMMON_SEP", None).ok()
            .and_then(|table| m.saved_hash_lookup(&table, &Value::text("&"), false).ok().flatten())
    } else {
        None
    };
    constant.and_then(|value| m.materialize(&value).ok())
        .is_some_and(|value| ampersand(m, &value))
}

fn input_encoding(m: &mut Machine, value: &Value) -> Result<Value, Failure> {
    if let Some(encoding) = m.expressions.borrow().encoding(value) {
        return Ok(Value::int(encoding as i64));
    }
    let utf8 = crate::string_encoding::is_encoding(m, value, Encoding::Utf8);
    let ascii = crate::string_encoding::is_encoding(m, value, Encoding::Ascii);
    let mut arena = m.expressions.borrow_mut();
    let non_utf8 = arena.select(ascii, Value::int(Encoding::Ascii as i64), Value::int(Encoding::Binary as i64))?;
    Ok(arena.select(utf8, Value::int(Encoding::Utf8 as i64), non_utf8)?)
}

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, each: u64, owner: &str, args: &[Value],
    block: &Value, destination: usize,
) -> Result<Option<Step>, Failure> {
    if !m.building_graph() || m.contracts.is_none() {
        return Ok(None);
    }
    let ([input, separator] | [input, separator, Value::Nil]) = args else { return Ok(None); };
    let Some(record) = m.records.get(&each) else { return Ok(None) };
    if !record.symbols.iter().any(|name| name == "@params_limit") { return Ok(None); }
    // The Ruby producer returns the original split fields on the nonempty
    // path. Decoded tuples cannot stand in for those fields.
    let Some(caller) = m.stack.last() else { return Ok(None) };
    if !caller.flow.valid || destination < caller.record.nlocals ||
        !m.register_liveness(caller).is_some_and(|live| live.before.get(caller.pc + 1)
            .is_some_and(|set| !set.bit(destination as u64)))
    { return Ok(None); }
    let Some((unescape, closure, _)) = m.world.lookup(owner, "unescape", true, true, false, None)?
        else { return Ok(None) };
    if !closure.is_null() || m.world.lookup(owner, "raise", true, true, false, None)?
        .is_some_and(|(_, closure, key)| !closure.is_null() || key != "Kernel#raise")
    { return Ok(None); }
    let (Ok(Value::Class(limit_class)), Ok(Value::Class(invalid_class))) = (
        m.world.resolve_constant(each, "QueryLimitError", None),
        m.world.resolve_constant(each, "InvalidParameterError", None),
    ) else { return Ok(None); };
    if expr::types(input) != Some(Types::BYTES) || !standard_separator(m, each, separator)
        || !source_matches(m, owner, each, EACH) || !source_matches(m, owner, unescape, UNESCAPE)
        || m.world.resolve_constant(each, "ArgumentError", None).ok() != Some(Value::Class("ArgumentError".into()))
        || m.world.resolve_constant(unescape, "URI", None).ok() != Some(Value::Class("URI".into()))
        || m.world.resolve_constant(unescape, "Encoding", None).ok() != Some(Value::Class("Encoding".into()))
        || crate::uri_host::eligible(m, "decode_www_form_component", false).is_none()
    {
        return Ok(None);
    }
    for (class, selectors) in [
        ("String", &["empty?", "bytesize", "split", "getbyte", "index", "slice!", "length", "count"][..]),
        ("Array", &["each", "map!", "size", "last"][..]),
        ("Integer", &["+", ">"][..]),
    ] {
        for selector in selectors {
            if crate::dynamic::verify(m, class, selector, false).is_err() {
                return Ok(None);
            }
        }
    }
    let bytes_limit = m.read_ivar(receiver, "@bytesize_limit")?;
    let params_limit = m.read_ivar(receiver, "@params_limit")?;
    if !bytes_limit.small().is_ok_and(|limit| u32::try_from(limit).is_ok())
        || !params_limit.small().is_ok_and(|limit| (0..=4096).contains(&limit)) {
        return Ok(None);
    }

    static CONTRACT: OnceLock<Json> = OnceLock::new();
    let contract = CONTRACT.get_or_init(|| serde_json::from_str(
        include_str!("contracts/rack_query.json")).expect("Rack query Host schema"));
    let encoding = input_encoding(m, input)?;
    let u32_kind = Scalar::Integer { bytes: 4, signed: false, min: 0, max: u32::MAX.into() };
    let mut call = host::invocation(m, "Host::Query", &contract["operations"][0], vec![
        WireArgument { kind: Scalar::Bytes { utf8: false }, value: input.clone() },
        WireArgument { kind: Scalar::Integer { bytes: 1, signed: false, min: 0, max: 255 }, value: encoding },
        WireArgument { kind: u32_kind.clone(), value: bytes_limit },
        WireArgument { kind: u32_kind, value: params_limit },
    ], destination)?;
    let [pairs, invalid] = call.outputs.as_slice() else {
        return Err("Rack query Host result shape changed".into());
    };
    m.expressions.borrow_mut().set_heap_regions(
        &pairs.value, crate::heap_regions::Regions::collected_pairs(Types::OPTIONAL_BYTES),
    );
    call.result = pairs.value.clone();
    call.continue_with = Some(Box::new(ContinueWith::YieldPairs {
        block: block.clone(), invalid: invalid.value.clone(), invalid_class, limit_class,
    }));
    Ok(Some(Step::Host(call)))
}
