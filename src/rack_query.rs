//! Lower Rack's wire query parsing to a synchronous request-time Host call.
use crate::{
    builtins::Failure,
    expr::{self, Encoding, Types},
    host::{ContinueWith, Delegated},
    host_delegation as delegate,
    machine::{Machine, Step},
    value::Value,
};

// Select a reference body independently of its caller's selector. A Ruby
// alias of each_query_pair can still have exactly this implementation.
const EACH: &str = "Rack::QueryParser#each_query_pair";
const UNESCAPE: &str = "Rack::QueryParser#unescape";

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
    let Some((unescape, _)) = delegate::lookup(m, owner, "unescape", true)? else { return Ok(None) };
    if !delegate::standard_raise(m, owner)? { return Ok(None); }
    let (Ok(Value::Class(limit_class)), Ok(Value::Class(invalid_class))) = (
        m.world.resolve_constant(each, "QueryLimitError", None),
        m.world.resolve_constant(each, "InvalidParameterError", None),
    ) else { return Ok(None); };
    if expr::types(input) != Some(Types::BYTES) || !standard_separator(m, each, separator)
        || !delegate::matches(m, owner, each, EACH) || !delegate::matches(m, owner, unescape, UNESCAPE)
        || !delegate::class_constant(m, each, "ArgumentError")
        || !delegate::class_constant(m, unescape, "URI")
        || !delegate::class_constant(m, unescape, "Encoding")
        || !crate::uri_host::form_decoder(m)
        || !delegate::intrinsics(m, &[
            ("String", &["empty?", "bytesize", "split", "getbyte", "index", "slice!", "length", "count"]),
            ("Array", &["each", "map!", "size", "last"]),
            ("Integer", &["+", ">"]),
        ], false)
    {
        return Ok(None);
    }
    let bytes_limit = m.read_ivar(receiver, "@bytesize_limit")?;
    let params_limit = m.read_ivar(receiver, "@params_limit")?;
    if !bytes_limit.small().is_ok_and(|limit| u32::try_from(limit).is_ok())
        || !params_limit.small().is_ok_and(|limit| (0..=4096).contains(&limit)) {
        return Ok(None);
    }

    let encoding = input_encoding(m, input)?;
    let mut call = Delegated::Query.invoke(m, &[
        ("input", input.clone()), ("encoding", encoding),
        ("bytesize-limit", bytes_limit), ("params-limit", params_limit),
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
