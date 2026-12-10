//! Route Rack's ordered multipart form pairs through a request-time Host operation.
use crate::{
    arrays::returning,
    branch_facts,
    builtins::Failure,
    expr::{self, Expr, PureOp, Types},
    host::{self, ContinueWith, Scalar, WireArgument},
    machine::{Machine, Step},
    request_resources::Resource,
    runtime_hashes::Action,
    value::Value,
};
use serde_json::Value as Json;
use sha2::{Digest, Sha256};
use std::sync::OnceLock;

const MODULE: &str = "chiburu:multipart/multipart@0.1.0+typed-buffer-core-v2";
const FACADE: &str = "22525bfd9d1b4dad5d782718edf4eb90a67df77aca528c9cf13b9ea500ccffc2";
const PARSER: &str = "c4910f4622943fd6973c243b76b00505c0cbe0660b15d03302864a3caf149f66";

pub(crate) fn is_parse(module: &str, operation: &str) -> bool {
    module == MODULE && operation == "parse"
}

fn source_matches(m: &Machine, rid: u64, expected: &str) -> bool {
    let Some(record) = m.world.records.get(&rid) else { return false };
    if !record["children"].as_array().is_some_and(Vec::is_empty) {
        return false;
    }
    let empty = Json::Null;
    crate::source_literal_identity::normalize(record, Some((&empty, &empty)))
        .is_ok_and(|(body, sites)| sites.is_empty()
            && format!("{:x}", Sha256::digest(body.to_string().as_bytes())) == expected)
}

fn empty_tempfiles(m: &mut Machine) {
    let (files, state) = m.state.allocate("Array", "Array", Default::default(), vec![]);
    m.state = state;
    m.state.bind_env(Value::text("rack.tempfiles"), files, true);
}

pub(crate) fn complete(m: &mut Machine, input: &Value, position: Value, result: Value,
    destination: usize) -> Result<Option<Action>, Failure> {
    let stored = m.state.object(input)?.ivars["@position"].clone();
    let pointer = crate::request_environment::shared(&stored).map(|(pointer, _)| pointer);
    let update = crate::rack_input::update_position(m, input, position, pointer)?;
    empty_tempfiles(m);
    returning(m, result, destination)?;
    Ok(update)
}

fn read_header(m: &mut Machine, key: &[u8]) -> Result<Value, Action> {
    let value = crate::request_environment::value(m, key);
    if let Some((pointer, domain)) = crate::request_environment::shared(&value) {
        let (value, action) = crate::request_environment::read_field(m, pointer.clone(), domain);
        if let Some(action) = action { return Err(action); }
        return Ok(value);
    }
    Ok(m.resolve(&value))
}

pub(crate) fn send(m: &mut Machine, rid: u64, args: &[Value], destination: usize)
    -> Result<Option<Step>, Failure> {
    let [Value::Environment, Value::Class(params)] = args else { return Ok(None) };
    if params.as_ref() != "Rack::Multipart::ParamList" || !m.rack_resources
        || m.contracts.is_none() || !source_matches(m, rid, FACADE) {
        return Ok(None);
    }
    if m.world.resolve_constant(rid, "Parser", None).ok()
        != Some(Value::Class("Rack::Multipart::Parser".into())) {
        return Ok(None);
    }
    let Some((parser, closure, entry)) = m.world.lookup(
        "SingletonClass:Rack::Multipart::Parser", "parse", false, true, false, None,
    )? else { return Ok(None) };
    if entry != "SingletonClass:Rack::Multipart::Parser#parse" || !closure.is_null()
        || !source_matches(m, parser, PARSER) {
        return Ok(None);
    }
    for key in ["rack.multipart.tempfile_factory", "rack.multipart.buffer_size", "rack.tempfiles"] {
        if m.resolve(&crate::request_environment::value(m, key.as_bytes())) != Value::Nil {
            return Ok(None);
        }
    }

    let input = crate::request_environment::value(m, b"rack.input");
    if Resource::recognize(&m.state, &input) != Some(Resource::Input) {
        return Ok(None);
    }
    let content_type = match read_header(m, b"CONTENT_TYPE") {
        Ok(value) => value,
        Err(action) => return Ok(Some(Step::IteratorHash(action))),
    };
    let multipart = match expr::types(&content_type) {
        Some(Types::OPTIONAL_BYTES) => {
            return Ok(Some(Step::Refine { value: content_type, nil_test: true }));
        }
        Some(Types::NIL) => Value::Bool(false),
        Some(Types::BYTES) => {
            let mut arena = m.expressions.borrow_mut();
            // This value is private to the guard and stays stable on refinement.
            let normalized = arena.intern(Expr::Apply { op: PureOp::Downcase, args: vec![content_type.clone()] }, Types::BYTES);
            arena.apply(PureOp::StartsWith, vec![normalized, Value::text("multipart/")], Types::BOOL)
        }
        _ => return Ok(None),
    };
    match branch_facts::known(m, &multipart) {
        Some(true) => {}
        Some(false) => {
            empty_tempfiles(m);
            return returning(m, Value::Nil, destination);
        }
        None => return Ok(Some(Step::Refine { value: multipart, nil_test: false })),
    }
    let content_length = match read_header(m, b"CONTENT_LENGTH") {
        Ok(value) => value,
        Err(action) => return Ok(Some(Step::IteratorHash(action))),
    };
    if !expr::types(&content_length).is_some_and(|types| types.subset(Types::OPTIONAL_BYTES)) {
        return Ok(None);
    }

    static CONTRACT: OnceLock<Json> = OnceLock::new();
    let contract = CONTRACT.get_or_init(|| serde_json::from_str(
        include_str!("contracts/rack_multipart.json")).expect("Rack multipart Host schema"));
    let resource = m.state.object(&input)?;
    let body = resource.ivars["@bytes"].clone();
    let stored = resource.ivars["@position"].clone();
    let start = match crate::rack_input::read_position(m, &stored) {
        Ok(position) => position,
        Err(action) => return Ok(Some(Step::IteratorHash(action))),
    };
    let bytes = Scalar::Bytes { utf8: false };
    let mut call = host::invocation(m, "Host::Multipart", &contract["operations"][0], vec![
        WireArgument { kind: bytes.clone(), value: content_type },
        WireArgument { kind: Scalar::Option(Box::new(bytes.clone())), value: content_length },
        WireArgument { kind: bytes, value: body },
        WireArgument { kind: Scalar::Integer { bytes: 4, signed: false, min: 0, max: u32::MAX.into() }, value: start },
    ], destination)?;
    let [position, pairs] = call.outputs.as_slice() else {
        return Err("Rack multipart Host result shape changed".into());
    };
    m.expressions.borrow_mut().set_heap_regions(
        &pairs.value, crate::heap_regions::Regions::collected_pairs(Types::BYTES),
    );
    call.result = pairs.value.clone();
    call.continue_with = Some(Box::new(ContinueWith::Multipart {
        input, position: position.value.clone(),
    }));
    Ok(Some(Step::Host(call)))
}
