//! Admit the text-only parser and expose the decoder to its Ruby adapter.
use crate::{
    builtins::Failure,
    expr::{self, PureOp, Types},
    host::{self, Scalar, WireArgument},
    machine::{Call, Machine, Step},
    request_resources::Resource,
    value::Value,
};
use serde_json::Value as Json;
use sha2::{Digest, Sha256};
use std::sync::OnceLock;

const MODULE: &str = "chiburu:multipart/multipart@0.1.0+typed-buffer-core-v2";
const ADAPTER: &str = "8ecdda5936e70e56f879f7fd5004dd76678d3874be7697ecd432db87bbd14161";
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

pub(crate) fn parse(m: &mut Machine, rid: u64, args: &[Value], destination: usize)
    -> Result<Option<Step>, Failure> {
    let [input, length, content_type, factory, buffer, Value::Class(params)] = args else { return Ok(None) };
    if params.as_ref() != "Rack::Multipart::ParamList" || m.contracts.is_none()
        || Resource::recognize(&m.state, input) != Some(Resource::Input)
        || !source_matches(m, rid, PARSER)
        || !expr::types(length).is_some_and(|ty| ty.subset(Types::INT.union(Types::NIL)))
        || !expr::types(content_type).is_some_and(|ty| ty.subset(Types::OPTIONAL_BYTES))
    {
        return Ok(None);
    }
    let parser = "Rack::Multipart::Parser";
    for (name, value) in [("TEMPFILE_FACTORY", factory), ("BUFSIZE", buffer)] {
        if m.world.resolve_constant(rid, name, Some(parser)).as_ref() != Ok(value) {
            return Ok(None);
        }
    }
    let info = m.world.resolve_constant(rid, "MultipartInfo", Some(parser))?;
    let empty = m.world.resolve_constant(rid, "EMPTY", None)?;
    let Some((adapter, closure, entry)) = m.world.lookup(
        "SingletonClass:Host::Rack::Boundary::Multipart", "parse", false, true, false, None,
    )? else { return Ok(None) };
    if entry != "SingletonClass:Host::Rack::Boundary::Multipart#parse" || !closure.is_null()
        || !source_matches(m, adapter, ADAPTER) {
        return Ok(None);
    }
    Ok(Some(Step::Call(Call {
        rid: adapter, receiver: Value::Class("Host::Rack::Boundary::Multipart".into()),
        args: vec![input.clone(), length.clone(), content_type.clone(), info, empty],
        block: Value::Nil, closure: Value::Nil, keywords: vec![], entry: Some(entry), destination,
    })))
}

pub(crate) fn decode(m: &mut Machine, args: &[Value], destination: usize) -> Result<Step, Failure> {
    let [input, content_type, content_length] = args else { return Err("multipart decoder arity".into()) };
    if Resource::recognize(&m.state, input) != Some(Resource::Input)
        || expr::types(content_type) != Some(Types::BYTES)
        || !expr::types(content_length).is_some_and(|ty| ty.subset(Types::INT.union(Types::NIL)))
        || !m.stack.last().is_some_and(|a| source_matches(m, a.record.id, ADAPTER))
    {
        return Err("multipart decoder needs the Rack input adapter".into());
    }
    static CONTRACT: OnceLock<Json> = OnceLock::new();
    let contract = CONTRACT.get_or_init(|| serde_json::from_str(
        include_str!("contracts/rack_multipart.json")).expect("Rack multipart Host schema"));
    let resource = m.state.object(input)?;
    let body = resource.ivars["@bytes"].clone();
    let stored = resource.ivars["@position"].clone();
    let start = match crate::rack_input::read_position(m, &stored) {
        Ok(position) => position,
        Err(action) => return Ok(Step::IteratorHash(action)),
    };
    let content_length = {
        let mut arena = m.expressions.borrow_mut();
        crate::ivar_decimal::snapshot(&mut arena, content_length)
            .unwrap_or_else(|| crate::ivar_decimal::digits(&mut arena, content_length.clone()))
    };
    let bytes = Scalar::Bytes { utf8: false };
    let mut call = host::invocation(m, "Host::Multipart", &contract["operations"][0], vec![
        WireArgument { kind: bytes.clone(), value: content_type.clone() },
        WireArgument { kind: Scalar::Option(Box::new(bytes.clone())), value: content_length },
        WireArgument { kind: bytes, value: body },
        WireArgument { kind: Scalar::Integer { bytes: 4, signed: false, min: 0, max: u32::MAX.into() }, value: start.clone() },
    ], destination)?;
    let [position, pairs] = call.outputs.as_slice() else {
        return Err("Rack multipart Host result shape changed".into());
    };
    m.expressions.borrow_mut().set_heap_regions(
        &pairs.value, crate::heap_regions::Regions::collected_pairs(Types::BYTES),
    );
    let consumed = m.expressions.borrow_mut().apply(PureOp::Subtract,
        vec![position.value.clone(), start], Types::INT);
    // Both positions are unsigned. Preserve a negative difference from a
    // faulty service so Input#read can reject it before moving the cursor.
    let consumed = m.expressions.borrow_mut().apply(
        PureOp::BoundedInteger { low: -i64::from(u32::MAX), high: u32::MAX.into() },
        vec![consumed], Types::INT);
    call.result = crate::struct_values::array(m, vec![consumed, pairs.value.clone()]);
    Ok(Step::Host(call))
}
