//! Admit the text-only parser and expose the decoder to its Ruby adapter.
use crate::{
    builtins::Failure,
    expr::{self, PureOp, Types},
    host::Delegated,
    host_delegation as delegate,
    machine::{Call, Machine, Step},
    request_resources::Resource,
    value::Value,
};

pub(crate) const ADAPTER_OWNER: &str = "SingletonClass:Host::Rack::Boundary::Multipart";
const ADAPTER: &str = "SingletonClass:Host::Rack::Boundary::Multipart#parse";
pub(crate) const PARSER: &str = "SingletonClass:Rack::Multipart::Parser#parse";

pub(crate) fn parse(m: &mut Machine, owner: &str, rid: u64, args: &[Value], destination: usize)
    -> Result<Option<Step>, Failure> {
    let [input, length, content_type, factory, buffer, Value::Class(params)] = args else { return Ok(None) };
    if params.as_ref() != "Rack::Multipart::ParamList"
        || Resource::recognize(&m.state, input) != Some(Resource::Input)
        || !delegate::matches(m, owner, rid, PARSER)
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
    let byte_limit = m.world.resolve_constant(rid, "PARSER_BYTESIZE_LIMIT", None)?;
    let Some((adapter, entry)) = delegate::lookup(m, ADAPTER_OWNER, "parse", false)? else { return Ok(None) };
    if entry != ADAPTER || !delegate::matches(m, ADAPTER_OWNER, adapter, ADAPTER) {
        return Ok(None);
    }
    Ok(Some(Step::Call(Call {
        rid: adapter, receiver: Value::Class("Host::Rack::Boundary::Multipart".into()),
        args: vec![input.clone(), length.clone(), content_type.clone(), info, empty, byte_limit],
        block: Value::Nil, closure: Value::Nil, keywords: vec![], entry: Some(entry), destination,
    })))
}

pub(crate) fn decode(m: &mut Machine, args: &[Value], destination: usize) -> Result<Step, Failure> {
    let [input, content_type, content_length, byte_limit, part_limit] = args else {
        return Err("multipart decoder arity".into());
    };
    let adapter = m.stack.last().map(|frame| frame.record.id);
    if Resource::recognize(&m.state, input) != Some(Resource::Input)
        || expr::types(content_type) != Some(Types::BYTES)
        || !expr::types(content_length).is_some_and(|ty| ty.subset(Types::INT.union(Types::NIL)))
        || !adapter.is_some_and(|id| delegate::matches(m, ADAPTER_OWNER, id, ADAPTER))
    {
        return Err("multipart decoder needs the Rack input adapter".into());
    }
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
    let mut call = Delegated::Multipart.invoke(m, &[
        ("content-type", content_type.clone()), ("content-length", content_length),
        ("input", body), ("start", start.clone()),
        ("byte-limit", byte_limit.clone()), ("part-limit", part_limit.clone()),
    ], destination)?;
    let (Some(2), [position, pairs, ..]) = (call.error_start, call.outputs.as_slice()) else {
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
    call.result = crate::struct_values::array(m, vec![consumed, pairs.value.clone(), Value::Nil]);
    call.error = crate::struct_values::array(m, vec![Value::Nil, Value::Nil, call.error]);
    Ok(Step::Host(call))
}
