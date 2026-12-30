//! Typed Host boundary: data conversion, effect identity and explicit success/error continuations.
use crate::{
    builtins::Failure,
    expr::{self, Expr, Types},
    machine::{Machine, Step},
    value::Value,
};
use serde::{Deserialize, Serialize};
use serde_json::Value as J;
use std::rc::Rc;
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum Scalar {
    Integer {
        bytes: u8,
        signed: bool,
        min: i64,
        max: i64,
    },
    Bool,
    List(Box<Scalar>),
    Option(Box<Scalar>),
    Record(Vec<(String, Scalar)>),
    Tuple(Vec<Scalar>),
    StringMap(Box<crate::row_map::RowMap>),
    // A bounded tree of request-local Ruby values, with depth relative to the root.
    JsonValue(u8),
    JsonSymbolized,
    // Precomputed tree prefix for a Hash or Array represented in the analyzer.
    JsonFixed(Vec<u8>),
    Bytes {
        utf8: bool,
    },
    // Byte strings tagged UTF-8 in Ruby. The wire preserves invalid sequences.
    Utf8Bytes,
}

impl Scalar {
    pub(crate) fn map_list(&self) -> Option<&crate::row_map::RowMap> {
        if let Self::List(item) = self {
            if let Self::StringMap(layout) = item.as_ref() {
                return Some(layout);
            }
        }
        None
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct WireArgument {
    pub kind: Scalar,
    pub value: Value,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Slot {
    pub kind: Scalar,
    pub value: Value,
}
#[derive(Clone, Debug)]
pub(crate) enum ContinueWith {
    Backref {
        home: Value,
        value: Value,
        split_yield: Option<crate::regexp_split::SplitYield>,
    },
    Call(crate::machine::Call),
    Host(Invocation),
    Scanner {
        before: crate::runtime_hashes::Action,
        after: crate::runtime_hashes::Action,
        result: Value,
    },
    YieldPairs {
        block: Value, invalid: Value, invalid_class: Rc<str>, limit_class: Rc<str>,
    },
    ArgumentError { valid: Value, message: Value },
}
// Only the bundled contracts can opt into a specialized wire representation.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub(crate) enum ReplyCodec {
    #[default]
    Wit,
    OptionalObject,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Invocation {
    #[serde(default)]
    pub(crate) codec: ReplyCodec,
    pub event: u32,
    pub module: String,
    pub name: String,
    pub owner: String,
    pub args: Vec<WireArgument>,
    pub outputs: Vec<Slot>,
    /// When WIT declares a record error, the slots starting here belong to
    /// the error arm alone. Both arms resume guest code with their own value.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) error_start: Option<usize>,
    pub error: Value,
    pub result: Value,
    pub destination: usize,
    pub expected_wire: Option<Vec<u8>>,
    pub expected_list_length: Option<u32>,
    pub expected_span: Option<Value>,
    #[serde(skip)]
    pub(crate) chunked_uri: bool,
    #[serde(skip)]
    pub(crate) substitution: Option<Box<crate::regexp::HostSubstitution>>,
    #[serde(skip)]
    pub(crate) continue_with: Option<Box<ContinueWith>>,
}
/// Whether the emitted input checks can reject this invocation before its import.
pub(crate) fn request_fits(arena: &crate::expr::Expressions, call: &Invocation) -> bool {
    if crate::bulk_substitution::is_call(call) {
        return false;
    }
    if call.chunked_uri {
        return true;
    }
    let mut size = 0usize;
    for argument in &call.args {
        size += match &argument.kind {
            Scalar::Integer {
                min, max, bytes, ..
            } => {
                let Some((low, high)) = arena.integer_interval(&argument.value, 64) else {
                    return false;
                };
                if low < *min as i128 || high > *max as i128 {
                    return false;
                }
                *bytes as usize
            }
            Scalar::Bool => 1,
            Scalar::Bytes { utf8 } => {
                let Some(bytes) = arena.literal_bytes(&argument.value) else {
                    return false;
                };
                if bytes.len() > 1048572 || (*utf8 && std::str::from_utf8(&bytes).is_err()) {
                    return false;
                }
                4 + bytes.len()
            }
            _ => return false,
        };
        if size > 1048576 {
            return false;
        }
    }
    true
}

fn scalar(schema: &J) -> Option<Scalar> {
    Some(match schema["kind"].as_str()? {
        "s64" => Scalar::Integer {
            bytes: 8,
            signed: true,
            min: -(1 << 60),
            max: (1 << 60) - 1,
        },
        "s32" => Scalar::Integer {
            bytes: 4,
            signed: true,
            min: i32::MIN as i64,
            max: i32::MAX as i64,
        },
        "u32" => Scalar::Integer {
            bytes: 4,
            signed: false,
            min: 0,
            max: u32::MAX as i64,
        },
        "u8" => Scalar::Integer {
            bytes: 1,
            signed: false,
            min: 0,
            max: 255,
        },
        "bool" => Scalar::Bool,
        "string" => Scalar::Bytes { utf8: true },
        "list" if schema["args"][0]["kind"] == "u8" => {
            if schema["ruby_encoding"] == "utf8" {
                Scalar::Utf8Bytes
            } else {
                Scalar::Bytes { utf8: false }
            }
        }
        _ => return None,
    })
}
fn wire(schema: &J, depth: usize) -> Option<Scalar> {
    if depth > 16 {
        return None;
    }
    if let Some(kind) = scalar(schema) {
        return Some(kind);
    }
    Some(match schema["kind"].as_str()? {
        "option" => Scalar::Option(Box::new(wire(&schema["args"][0], depth + 1)?)),
        "list" => Scalar::List(Box::new(wire(&schema["args"][0], depth + 1)?)),
        "tuple" => Scalar::Tuple(schema["args"].as_array()?.iter()
            .map(|item| wire(item, depth + 1)).collect::<Option<Vec<_>>>()?),
        "record" => Scalar::Record(
            schema["fields"]
                .as_object()?
                .iter()
                .map(|(name, field)| Some((name.clone(), wire(field, depth + 1)?)))
                .collect::<Option<Vec<_>>>()?,
        ),
        _ => return None,
    })
}

pub(crate) fn unwrapped(kind: &Scalar) -> &Scalar {
    match kind {
        Scalar::Option(inner) => unwrapped(inner),
        kind => kind,
    }
}

pub(crate) fn string_encoding(kind: &Scalar) -> Option<expr::Encoding> {
    match unwrapped(kind) {
        Scalar::Bytes { utf8: true } | Scalar::Utf8Bytes => Some(expr::Encoding::Utf8),
        Scalar::Bytes { utf8: false } => Some(expr::Encoding::Binary),
        _ => None,
    }
}

pub(crate) fn value_type(kind: &Scalar) -> Types {
    match kind {
        Scalar::Integer { .. } => Types::INT,
        Scalar::Bool => Types::BOOL,
        Scalar::Bytes { .. } | Scalar::Utf8Bytes => Types::BYTES,
        Scalar::List(_) | Scalar::Tuple(_) => Types::ARRAY,
        Scalar::Option(value) => value_type(value).union(Types::NIL),
        Scalar::Record(_) | Scalar::StringMap(_) => Types::HASH,
        Scalar::JsonValue(_) | Scalar::JsonSymbolized => crate::json_host::VALUES,
        Scalar::JsonFixed(_) => Types::NIL,
    }
}
pub(crate) fn argument(
    m: &Machine,
    schema: &J,
    value: &Value,
    out: &mut Vec<WireArgument>,
) -> Result<(), Failure> {
    if let Some(kind) = scalar(schema) {
        if crate::expr::types(value) != Some(value_type(&kind)) {
            return Err("Host argument needs a proven scalar type".into());
        }
        // A scalar WIT string transmits bytes, never the Ruby object's identity.
        // Keep the original object in Ruby and only project this argument.
        let mut wire_value = value.clone();
        if matches!(kind, Scalar::Bytes { .. }) && matches!(value, Value::Dynamic { .. }) {
            let arena = m.expressions.borrow();
            if crate::string_encoding::known_frozen(&arena, value, &m.state) {
                if let Some(bytes) = arena.literal_bytes(value) {
                    wire_value = Value::Bytes(bytes.into());
                }
            }
        }
        out.push(WireArgument { kind, value: wire_value });
        return Ok(());
    }
    if matches!(value, Value::Dynamic { .. }) {
        let kind = wire(schema, 0).ok_or("Host input aggregate schema not lowered")?;
        if crate::expr::types(value).is_some_and(|ty| ty.subset(value_type(&kind)))
            && m.expressions.borrow().wire_shape(value) == Some(unwrapped(&kind))
        {
            out.push(WireArgument { kind, value: value.clone() });
            return Ok(());
        }
    }
    match schema["kind"].as_str() {
        Some("record") => {
            let o = m.state.object(value)?;
            let fields = schema["fields"].as_object().ok_or("Host record schema")?;
            if o.kind != "Hash" || o.pairs.len() != fields.len() {
                return Err("Host record requires exactly the schema fields".into());
            }
            for (key, schema) in fields {
                let pair = o
                    .pairs
                    .iter()
                    .find(|(k, _)| {
                        m.expressions.borrow().literal_bytes(&m.resolve(k)).as_deref() == Some(key.as_bytes())
                    })
                    .ok_or("Host record field absent")?;
                argument(m, schema, &m.resolve(&pair.1), out)?
            }
            Ok(())
        }
        Some("list") => {
            let array = m.state.object(value)?;
            if array.kind != "Array" || array.data.len() > 4096 {
                return Err("Host list input requires a bounded Array".into());
            }
            out.push(WireArgument {
                kind: scalar(&serde_json::json!({"kind":"u32"})).unwrap(),
                value: Value::int(array.data.len() as i64),
            });
            for item in &array.data {
                argument(m, &schema["args"][0], &m.resolve(item), out)?;
            }
            Ok(())
        }
        Some("option") => {
            if let Some(nil) = value.nil_known() {
                out.push(WireArgument {
                    kind: Scalar::Bool,
                    value: Value::Bool(!nil),
                });
                if !nil {
                    argument(m, &schema["args"][0], value, out)?;
                }
                Ok(())
            } else {
                Err("Host option input needs a refined value".into())
            }
        }
        _ => Err("Host input aggregate schema not lowered".into()),
    }
}
fn output(
    m: &mut Machine,
    schema: &J,
    event: u32,
    out: &mut Vec<Slot>,
    owner: &str,
    operation: &str,
    codec: ReplyCodec,
    field: &str,
    args: &[WireArgument],
) -> Result<Value, Failure> {
    if schema["kind"] != "record" {
        let optional_object = codec == ReplyCodec::OptionalObject;
        let mut kind = if owner == "Host::JSON" && operation == "parse-symbolized-value" {
            Scalar::JsonSymbolized
        } else if optional_object || owner == "Host::JSON" && operation == "parse-value" {
            Scalar::JsonValue(0)
        } else if let Some(layout) = schema.get("row_map") {
            let mut map = crate::row_map::RowMap::parse(layout)?;
            map.specialize(owner, operation, field, args)?;
            // The Wasm decoder fills each Hash directly, bypassing Ruby []=.
            for encoding in map.string_encodings() {
                crate::heap_strings::store_unfrozen(m, crate::heap_strings::Slot::Hash, Some(encoding));
            }
            Scalar::List(Box::new(Scalar::StringMap(Box::new(map))))
        } else {
            wire(schema, 0).ok_or("Host output schema not lowered")?
        };
        kind = crate::timestamp_lower::output_kind(owner, operation, field, kind);
        if owner == "Host::Stdio" && operation == "write" {
            if let Scalar::Integer { max, .. } = &mut kind {
                *max = crate::stdio_host::MAX_WRITE_BYTES;
            }
        }
        let types = if optional_object { Types::HASH.union(Types::NIL) } else { value_type(&kind) };
        let value = m.expressions.borrow_mut().fresh(
            Expr::HostSlot {
                event,
                slot: out.len() as u32,
                kind: kind.clone(),
            },
            types,
        );
        if matches!(kind, Scalar::JsonValue(_) | Scalar::JsonSymbolized) {
            let keys = if kind == Scalar::JsonSymbolized { Types::SYMBOL } else { Types::BYTES };
            m.expressions.borrow_mut().set_heap_regions(
                &value, crate::heap_regions::Regions::decoded_tree(crate::json_host::VALUES, keys),
            );
        }
        out.push(Slot {
            kind,
            value: value.clone(),
        });
        return Ok(value);
    }
    match schema["kind"].as_str() {
        Some("record") => {
            let mut pairs = vec![];
            for (key, schema) in schema["fields"].as_object().ok_or("Host record schema")? {
                pairs.push((
                    Value::text(key),
                    output(m, schema, event, out, owner, operation, codec, key, args)?,
                ))
            }
            let (v, state) = m.state.allocate("Hash", "Hash", Default::default(), vec![]);
            m.state = state.update(&v, |o| o.pairs = pairs)?;
            Ok(v)
        }
        _ => Err("Host output aggregate schema not lowered".into()),
    }
}
/// Reject absent required Regexp byte arguments before entering the Host.
pub(crate) fn regexp_facade_arguments(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value], block: &Value,
) -> Result<Option<Step>, Failure> {
    if *block != Value::Nil || !matches!(receiver, Value::Class(owner) if owner.as_ref() == "Host::Regexp") {
        return Ok(None);
    }
    let positions = match (name, args.len()) {
        ("test" | "search" | "search_spans", 4) | ("split" | "split_state", 6) => &[0, 2][..],
        ("metadata" | "metadata_tuple", 2) => &[0][..],
        _ => return Ok(None),
    };
    let Some(value) = positions.iter().map(|&index| &args[index]).find(|value| {
        matches!(expr::types(value), Some(Types::NIL | Types::OPTIONAL_BYTES))
    }) else {
        return Ok(None);
    };
    let owner = m.world.owner(receiver, &m.state)?;
    let Some(contracts) = &mut m.contracts else { return Ok(None) };
    contracts.source_method(&mut m.world, &owner, name)?;
    if *value == Value::Nil {
        return Err(Failure::Ruby(Value::error("TypeError")));
    }
    Ok(Some(Step::Refine { value: value.clone(), nil_test: true }))
}

pub(crate) fn source_contract() -> Result<&'static std::collections::BTreeMap<String, String>, String> {
    use sha2::{Digest, Sha256};
    use std::{collections::BTreeMap, sync::OnceLock};
    type Sources = BTreeMap<String, String>;
    static SOURCES: OnceLock<Result<Sources, String>> = OnceLock::new();
    macro_rules! source {
        ($path:literal) => { ($path, include_bytes!(concat!("../compiler/ruby/", $path)).as_slice()) };
    }
    SOURCES.get_or_init(|| {
        let files = [
            source!("host/host.wit"),
            source!("host/generated/boundary-ir.json"),
            source!("host/regexp.rb"),
            source!("host/generated/regexp.rb"),
            source!("host/codec.mjs"),
            source!("host/binding.mjs"),
            source!("host/text-storage.mjs"),
            source!("host/text-codec.mjs"),
            source!("host/text-substitution.mjs"),
            source!("host/text-trim.mjs"),
            source!("host/regexp-service.mjs"),
            source!("host/regexp-replace.mjs"),
            source!("host/regexp-algorithms.mjs"),
            source!("chiburu/lib/core/parity/regexp.rb"),
            source!("chiburu/lib/backref_ir.rb"),
            source!("chiburu/lib/hash_equal_runtime.wat"),
        ];
        let manifest: J = serde_json::from_str(include_str!("../compiler/ruby/build/static_host_contract.json"))
            .map_err(|error| error.to_string())?;
        let expected: Sources = serde_json::from_value(manifest["sources"].clone())
            .map_err(|error| error.to_string())?;
        let actual: Sources = files.into_iter().map(|(path, bytes)| {
            (path.to_owned(), format!("{:x}", Sha256::digest(bytes)))
        }).collect();
        if actual != expected {
            return Err("typed Host source contract changed".into());
        }
        Ok(actual)
    }).as_ref().map_err(Clone::clone)
}

fn catalog(sources: &[&str]) -> Vec<J> {
    sources.iter().flat_map(|source| {
        let mut json: J = serde_json::from_str(source).expect("embedded Host catalog");
        let J::Array(ops) = json["operations"].take() else { panic!("embedded Host operations") };
        ops
    }).collect()
}

fn operations() -> &'static [J] {
    static OPERATIONS: std::sync::OnceLock<Vec<J>> = std::sync::OnceLock::new();
    OPERATIONS.get_or_init(|| catalog(&[
        include_str!("contracts/host.json"),
        include_str!("contracts/json_values.json"),
        include_str!("contracts/uri.json"),
        include_str!("contracts/external_services.json"),
    ]))
}

// Supplied by the build driver, never by the Rack request or saved Ruby objects.
fn application_operations() -> Result<&'static [J], String> {
    static OPS: std::sync::OnceLock<Result<Vec<J>, String>> = std::sync::OnceLock::new();
    OPS.get_or_init(|| {
        let Some(path) = std::env::var_os("CHIBURU_EXTERNAL_OPERATIONS") else {
            return Ok(Vec::new());
        };
        let bytes = std::fs::read(path).map_err(|e| format!("reading Host operations: {e}"))?;
        let rows: Vec<J> = serde_json::from_slice(&bytes).map_err(|e| format!("Host operations: {e}"))?;
        if rows.iter().any(|op| op.get("codec").is_some()) {
            return Err("expected public WIT operations".into());
        }
        Ok(rows)
    }).as_ref().map(Vec::as_slice).map_err(Clone::clone)
}

fn rack_operations() -> &'static [J] {
    static RACK: std::sync::OnceLock<Vec<J>> = std::sync::OnceLock::new();
    RACK.get_or_init(|| catalog(&[
        include_str!("contracts/rack_query.json"),
        include_str!("contracts/rack_multipart.json"),
    ]))
}

/// A delegated call has already passed Ruby dispatch and source checks.
/// The Rack operations are private to their adapters. Adding them to the
/// public primitive lookup would also admit arbitrary __wit_parse sends.
pub(crate) enum Delegated {
    Uri,
    Query,
    Multipart,
}

impl Delegated {
    fn schema(&self) -> Result<&'static J, Failure> {
        let (catalog, owner, name, outputs) = match self {
            Self::Uri => (operations(), "Host::Uri", "decode-component", ["valid", "output"]),
            Self::Query => (rack_operations(), "Host::Query", "parse", ["pairs", "invalid"]),
            Self::Multipart => (rack_operations(), "Host::Multipart", "parse", ["position", "pairs"]),
        };
        let op = catalog.iter().find(|op| op["class"] == owner && op["name"] == name)
            .ok_or_else(|| format!("missing delegated Host operation: {owner}#{name}"))?;
        let fields = op["result"]["args"][0]["fields"].as_object().ok_or("delegated Host result")?;
        if !fields.keys().map(String::as_str).eq(outputs) {
            return Err("delegated Host result fields changed".into());
        }
        Ok(op)
    }

    pub(crate) fn invoke(&self, m: &mut Machine, args: &[(&str, Value)], destination: usize)
        -> Result<Invocation, Failure> {
        let op = self.schema()?;
        let owner = op["class"].as_str().ok_or("delegated Host class")?;
        let params = op["params"].as_object().ok_or("delegated Host parameters")?;
        if params.len() != args.len() { return Err("delegated Host arity changed".into()); }
        let mut input = Vec::with_capacity(args.len());
        for ((name, schema), (expected, value)) in params.iter().zip(args) {
            if name != expected { return Err("delegated Host parameter order changed".into()); }
            // The adapter has an already represented optional string. Keep
            // the presence test and payload together even for dynamic nil.
            if schema["kind"] == "option" {
                let kind = wire(schema, 0).ok_or("delegated Host option schema")?;
                if !matches!(unwrapped(&kind), Scalar::Bytes { .. })
                    || !expr::types(value).is_some_and(|ty| ty.subset(value_type(&kind))) {
                    return Err("delegated Host optional bytes expected".into());
                }
                input.push(WireArgument { kind, value: value.clone() });
            } else {
                argument(m, schema, value, &mut input)?;
            }
        }
        invocation(m, owner, op, input, destination)
    }
}

pub fn prepare(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
    block: &Value,
    destination: usize,
) -> Result<Option<Invocation>, Failure> {
    let Value::Class(owner) = receiver else {
        return Ok(None);
    };
    if !name.starts_with("__wit_") {
        return Ok(None);
    }
    if matches!(owner.as_ref(), "Host::Timestamp" | "Host::DateFormat") {
        return crate::timestamp_host::prepare(m, receiver, owner, name, args, implicit, block, destination);
    }
    let Some(op) = operations().iter().chain(application_operations()?).find(|op| {
        op["class"] == owner.as_ref() && op["ruby_name"].as_str() == name.strip_prefix("__wit_")
    }) else {
        return Err(format!("unknown typed Host primitive: {owner}#{name}").into());
    };
    if !implicit || *block != Value::Nil {
        return Err("Host primitive visibility/block contract".into());
    }
    if owner.as_ref() == "Host::Regexp" {
        source_contract()?;
    }
    let params = op["params"].as_object().ok_or("Host parameter schema")?;
    if params.len() != args.len() {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    }
    let input = if owner.as_ref() == "Host::JSON" && name == "__wit_generate_value" {
        crate::json_host::encode(m, &args[0])?
    } else {
        let mut input = vec![];
        for (schema, value) in params.values().zip(args) {
            argument(m, schema, value, &mut input)?;
        }
        input
    };
    invocation(m, owner, op, input, destination).map(Some)
}

pub(crate) fn invocation(
    m: &mut Machine,
    owner: &str,
    op: &J,
    input: Vec<WireArgument>,
    destination: usize,
) -> Result<Invocation, Failure> {
    if op["result"]["kind"] != "result" {
        return Err("unwrapped Host result not lowered".into());
    }
    let event = m.expressions.borrow().nodes.len() as u32;
    // A unique event node prevents two identical calls from being coalesced.
    m.expressions.borrow_mut().nodes.push(Expr::Clock { event });
    let mut outputs = vec![];
    let operation = op["name"].as_str().ok_or("Host operation")?.to_owned();
    let codec = op.get("codec").map(|value| serde_json::from_value(value.clone()))
        .transpose().map_err(|e| format!("Host reply codec: {e}"))?.unwrap_or_default();
    let result = output(
        m,
        &op["result"]["args"][0],
        event,
        &mut outputs,
        owner,
        &operation,
        codec,
        "",
        &input,
    )?;
    let failure = &op["result"]["args"][1];
    let (error_start, error) = if failure["kind"] == "record" {
        let start = outputs.len();
        let error = output(m, failure, event, &mut outputs, owner, &operation, ReplyCodec::Wit, "", &[])?;
        if start == 0 || start == outputs.len() {
            return Err("typed Host result needs nonempty arms".into());
        }
        (Some(start), error)
    } else {
        (None, m.expressions.borrow_mut().fresh(
            Expr::HostSlot {
                event,
                slot: u32::MAX,
                kind: Scalar::Bytes { utf8: true },
            },
            Types::BYTES,
        ))
    };
    let (result, expected_wire) = if owner == "Host::Regexp" && operation == "test" {
        let args: Vec<_> = input.iter().map(|arg| arg.value.clone()).collect();
        let native = crate::regexp_constant::evaluate(&m.expressions.borrow(), &args, true);
        let found = native.map(|found| found.is_some()).or_else(|| match crate::regexp_constant::host(m, &args, true) {
            Some(crate::regexp_constant_host::Answer::Test(found)) => Some(found),
            _ => None,
        });
        match found {
            Some(found) => (Value::Bool(found), Some(vec![u8::from(found)])),
            None => (result, None),
        }
    } else {
        (result, None)
    };
    Ok(Invocation {
        codec,
        event,
        module: op["module"].as_str().ok_or("Host module")?.into(),
        name: operation,
        owner: owner.to_string(),
        args: input,
        outputs,
        error_start,
        error,
        result,
        destination,
        expected_wire,
        expected_list_length: None,
        expected_span: None,
        chunked_uri: false,
        substitution: None,
        continue_with: None,
    })
}
pub fn error(call: &Invocation) -> Value {
    Value::Error {
        class: if let Some(ContinueWith::YieldPairs { limit_class, .. }) = call.continue_with.as_deref() {
            limit_class.clone()
        } else { "RuntimeError".into() },
        message: Box::new(call.error.clone()),
        identity: Box::new(Value::Record(
            "host-error".into(),
            Rc::new(vec![Value::int(call.event as i64)]),
        )),
        backtrace: Box::new(Value::Nil),
        cause: Box::new(Value::Nil),
        cause_explicit: false,
    }
}
