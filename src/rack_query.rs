//! Lower Rack's wire query parsing to a synchronous request-time Host call.
use crate::{
    builtins::Failure,
    expr::{self, Encoding, PureOp, Types},
    host::{self, ContinueWith, Scalar, WireArgument},
    host_each::{AfterEach, EachExit},
    machine::{Machine, Step},
    value::Value,
};
use serde_json::Value as Json;
use sha2::{Digest, Sha256};
use std::sync::OnceLock;

const MODULE: &str = "chiburu:query/query@0.1.0+typed-buffer-core-v2";
const NESTED: &str = "eea52a6896025b440ceeba42fc062597866793c6936ed7e3db0c65f446b4ddde";
const PAIRS: &str = "5258aec234537a410319b1b6353305ec6be036330ef9b42c7fe4280d8c9d88cd";
const EACH: &str = "0098de38903c380da6c86dbf28aab3cb787a86b7e4d159afbfc3ae637b5defcc";
const UNESCAPE: &str = "847755ede828cc287f953a9932e92f5d8b7220a7cb441ffa9f8a8f3057560d0c";
const INVALID: &str = "Rack::QueryParser::InvalidParameterError";
const RACK_QUERY_SOURCE: &str = "a3dfc18a990d58d010f0fa310ca2d425214cc8821d65ce176c6705d6c354a543";

pub(crate) fn is_parse(module: &str, operation: &str) -> bool {
    module == MODULE && operation == "parse"
}

fn identity(m: &Machine, rid: u64, remaining: usize) -> Option<Json> {
    let record = m.world.records.get(&rid).filter(|_| remaining > 0)?;
    let children = record["children"].as_array()?.iter()
        .map(|child| identity(m, child.as_u64()?, remaining - 1)).collect::<Option<Vec<_>>>()?;
    let mut fields = serde_json::Map::new();
    for field in ["nlocals", "nregs", "rlen", "clen", "instructions", "catch_handlers", "pool", "symbols"] {
        fields.insert(field.into(), record.get(field)?.clone());
    }
    // The unused custom-separator arm contains an interpolated regexp.
    // Certify the source registration before normalizing its path-dependent name.
    let snapshot = &m.world.snapshot;
    for selector in record["symbols"].as_array()?.iter().filter_map(Json::as_str) {
        if selector.starts_with("__chiburu_regexp_literal_") {
            let mut sites = snapshot["source_query_sites"].as_array()?.iter().filter(|site| {
                site["irep"].as_u64() == Some(rid) && site["synthetic_name"] == selector
            });
            let site = sites.next()?;
            if sites.next().is_some() || site["original_sha256"] != RACK_QUERY_SOURCE
                || site["source_path"] != snapshot["source_record_paths"][rid.to_string()] {
                return None;
            }
        }
    }
    let (mut body, _) = crate::source_literal_identity::normalize(&Json::Object(fields), None).ok()?;
    body["children"] = Json::Array(children);
    Some(body)
}

fn source_matches(m: &Machine, rid: u64, expected: &str) -> bool {
    identity(m, rid, 4)
        .is_some_and(|body| format!("{:x}", Sha256::digest(body.to_string().as_bytes())) == expected)
}

fn method(m: &mut Machine, name: &str) -> Result<Option<u64>, Failure> {
    Ok(m.world.lookup("Rack::QueryParser", name, true, true, false, None)?
        .filter(|(_, closure, key)| closure.is_null() && *key == format!("Rack::QueryParser#{name}"))
        .map(|(rid, _, _)| rid))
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
    m: &mut Machine, receiver: &Value, rid: u64, entry: &str, args: &[Value],
    block: &Value, destination: usize,
) -> Result<Option<Step>, Failure> {
    if !m.rack_resources || m.contracts.is_none() {
        return Ok(None);
    }
    let (each, input, separator) = match (entry, args, block) {
        ("Rack::QueryParser#each_query_pair", [input, separator], Value::Block { .. }) => {
            let Some(caller) = m.stack.last() else { return Ok(None) };
            if caller.entry.as_deref() != Some("Rack::QueryParser#parse_nested_query")
                || !source_matches(m, caller.record.id, NESTED) {
                return Ok(None);
            }
            (rid, input, separator)
        }
        ("Rack::QueryParser#parse_query_pairs", [input] | [input, _], Value::Nil)
            if source_matches(m, rid, PAIRS) => {
                let Some(each) = method(m, "each_query_pair")? else { return Ok(None) };
                (each, input, args.get(1).unwrap_or(&Value::Nil))
            }
        _ => return Ok(None),
    };
    let Some(unescape) = method(m, "unescape")? else { return Ok(None) };
    if expr::types(input) != Some(Types::BYTES) || !source_matches(m, each, EACH)
        || !source_matches(m, unescape, UNESCAPE) || !standard_separator(m, each, separator)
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
    call.continue_with = Some(Box::new(ContinueWith::Query {
        block: block.clone(), invalid: invalid.value.clone(),
    }));
    Ok(Some(Step::Host(call)))
}

pub(crate) fn invalid(m: &Machine, message: Value) -> AfterEach {
    let nil = m.expressions.borrow_mut().apply(PureOp::IsNil, vec![message.clone()], Types::BOOL);
    let test = m.expressions.borrow_mut().apply(PureOp::Not, vec![nil], Types::BOOL);
    let message = match message {
        Value::Dynamic { id, .. } => Value::Dynamic { id, types: Types::BYTES },
        value => value,
    };
    AfterEach { test, error: Value::error_with_message(INVALID, message) }
}

pub(crate) fn complete(
    m: &mut Machine, block: &Value, pairs: Value, after: AfterEach, destination: usize,
) -> Result<Step, Failure> {
    let mut step = crate::host_each::analyze_shared_array(m, pairs.clone(), block, &pairs, "each", destination)?;
    let Step::ArrayEach(each) = &mut step else {
        return Err("Rack query callback needs an iterator continuation".into());
    };
    each.receiver = Value::Nil;
    for exit in &mut each.exits {
        if let EachExit::Raise(Value::Error { class, .. }) = exit {
            if m.world.ancestors(class)?.iter().any(|ancestor| ancestor == "ArgumentError") {
                *class = INVALID.into();
            }
        }
    }
    each.after = Some(after);
    Ok(step)
}
