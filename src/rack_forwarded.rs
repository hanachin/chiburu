//! Bounded lowering of the source-checked Rack 3.2.7 Forwarded parser.
use crate::{
    application::lexical,
    builtins::Failure,
    dynamic,
    expr::{self, Encoding, Expr, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
    world::World,
};
use serde_json::Value as J;
use std::sync::OnceLock;

const TOKENS: [&str; 4] = ["by", "for", "host", "proto"];
const PARSER: &str = "SingletonClass:Rack::Utils#forwarded_values";
const HEADER: &str = "Rack::Request::Env#get_header";
const WRAPPER: &str = "Rack::Request::Helpers#get_http_forwarded";

/// Route the port collector to ordered lowering. The iterator still analyzes
/// the block, its ordinary dispatch and every successful or exceptional exit.
pub(crate) fn authority_port_block(m: &Machine, block: &Value) -> bool {
    let Value::Block { rid, strict: false, .. } = block else { return false };
    m.stack.iter().rev().any(|frame|
        frame.entry.as_deref() == Some("Rack::Request::Helpers#forwarded_port"))
        && m.records.get(rid).is_some_and(|record| record.symbols == ["split_authority", "[]"])
}

pub(crate) fn scheme_block(m: &Machine, block: &Value) -> bool {
    let Value::Block { rid, strict: false, .. } = block else { return false };
    m.stack.iter().rev().any(|frame|
        frame.entry.as_deref() == Some("Rack::Request::Helpers#forwarded_scheme"))
        && m.records.get(rid).is_some_and(|record| record.symbols == ["allowed_scheme"])
}

fn matches_body(world: &mut World, rid: u64, owner: &str, expected: &J) -> Result<bool, String> {
    let body = world.records[&rid].clone();
    if body["children"] != expected["children"] {
        return Ok(false);
    }
    let snapshot = world.snapshot.clone();
    let Ok((mut actual, registrations)) = crate::source_literal_identity::normalize(
        &body,
        Some((
            &snapshot["source_query_sites"],
            &snapshot["source_record_paths"],
        )),
    ) else {
        return Ok(false);
    };
    for site in registrations {
        let name = site["synthetic_name"]
            .as_str()
            .ok_or("Forwarded source selector")?;
        if site["options"] != 0
            || !site["encoding"].is_null()
            || world
                .lookup(owner, name, true, true, false, None)?
                .is_some()
        {
            return Ok(false);
        }
    }
    actual["children"] = body["children"].clone();
    Ok(actual == *expected)
}

fn source_method(
    world: &mut World,
    owner: &str,
    key: &str,
    expected: &J,
    implicit: bool,
) -> Result<Option<u64>, String> {
    let (_, name) = key.split_once('#').ok_or("Forwarded selector")?;
    let Some((rid, closure, actual)) = world.lookup(owner, name, implicit, true, false, None)?
    else {
        return Ok(None);
    };
    if actual != key || !closure.is_null() || !matches_body(world, rid, owner, expected)? {
        return Ok(None);
    }
    Ok(Some(rid))
}

fn allowed_params(m: &mut Machine, rid: u64) -> Result<bool, Failure> {
    let table = lexical(&mut m.world, rid, "ALLOWED_FORWARDED_PARAMS")?;
    let table = m.materialize(&table)?;
    let Ok(object) = m.state.object(&table) else {
        return Ok(false);
    };
    if object.kind != "Hash"
        || object.class != "Hash"
        || object.default != Value::Nil
        || object.pairs.len() != TOKENS.len()
        || !m.state.frozen.contains(&table.local()?)
    {
        return Ok(false);
    }
    let mut tokens = 0u8;
    for (key, value) in object.pairs.clone() {
        let key = m.materialize(&key)?;
        let Value::Symbol(name) = value else {
            return Ok(false);
        };
        let Some(index) = TOKENS.iter().position(|&token| token == name.as_ref()) else {
            return Ok(false);
        };
        if m.expressions.borrow().literal_bytes(&key).as_deref() != Some(name.as_bytes()) {
            return Ok(false);
        }
        tokens |= 1 << index;
    }
    Ok(tokens == 0b1111)
}

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    owner: &str,
    rid: u64,
    args: &[Value],
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let [Value::Symbol(name)] = args else {
        return Ok(None);
    };
    let Some(token) = TOKENS.iter().position(|&t| t == name.as_ref()) else {
        return Ok(None);
    };
    if m.contracts.is_none() {
        return Ok(None);
    }
    let env = m.read_ivar(receiver, "@env")?;
    if env != Value::Environment
        && !m.state.object(&env).is_ok_and(|object| {
            object.class == "Hash" && object.kind == "Hash" && object.default == Value::Nil
        })
    {
        return Ok(None);
    }
    static CONTRACT: OnceLock<J> = OnceLock::new();
    let methods = &CONTRACT.get_or_init(|| {
        let mut contract: J = serde_json::from_str(include_str!("contracts/rack_forwarded.json"))
            .expect("bundled Rack contract");
        for method in contract["methods"]
            .as_object_mut()
            .expect("bundled Rack methods")
            .values_mut()
        {
            *method = crate::source_literal_identity::normalize(method, None)
                .expect("bundled Rack source identities")
                .0;
        }
        contract
    })["methods"];
    let Some(parser) = source_method(
        &mut m.world,
        "SingletonClass:Rack::Utils",
        PARSER,
        &methods[PARSER],
        false,
    )?
    else {
        return Ok(None);
    };
    if !matches_body(&mut m.world, rid, owner, &methods[WRAPPER])?
        || source_method(&mut m.world, owner, HEADER, &methods[HEADER], true)?.is_none()
        || lexical(&mut m.world, rid, "Utils")? != Value::Class("Rack::Utils".into())
        || lexical(&mut m.world, parser, "String")? != Value::Class("String".into())
        || !allowed_params(m, parser)?
    {
        return Ok(None);
    }
    let header_name = lexical(&mut m.world, rid, "HTTP_FORWARDED")?;
    let header_name = m.materialize(&header_name)?;
    if m.expressions
        .borrow()
        .literal_bytes(&header_name)
        .as_deref()
        != Some(b"HTTP_FORWARDED")
    {
        return Ok(None);
    }
    for (class, names) in [
        (
            "String",
            &[
                "to_s",
                "tr",
                "sub!",
                "index",
                "slice!",
                "chomp!",
                "strip!",
                "downcase!",
                "lstrip!",
                "empty?",
                "<<",
                "[]",
                "==",
                "hash",
                "eql?",
            ][..],
        ),
        ("Hash", &["[]", "[]="][..]),
        ("Array", &["<<"][..]),
        ("Symbol", &["hash", "eql?"][..]),
        ("Integer", &["+", ">"][..]),
    ] {
        for name in names {
            dynamic::verify(m, class, name, false)?;
        }
    }
    let string_owner = m.world.owner(&Value::Class("String".into()), &m.state)?;
    for (class, name, implicit) in [
        (string_owner.as_str(), "new", false),
        ("String", "initialize", true),
    ] {
        dynamic::verify(m, class, name, implicit)?;
    }
    let header = dynamic::send(m, &env, "[]", &[header_name], false)?
        .ok_or("Forwarded header field")?;
    let header = m.materialize(&header)?;
    if header == Value::Nil {
        return returning(m, Value::Nil, destination);
    }
    if !expr::types(&header).is_some_and(|t| t.subset(Types::OPTIONAL_BYTES)) {
        return Ok(None);
    }
    let encoding = m.expressions.borrow().encoding(&header);
    let result = m.expressions.borrow_mut().fresh(
        Expr::RackForwarded {
            header: header.clone(),
            token: token as u8,
            encoding,
        },
        Types::ARRAY.union(Types::NIL),
    );
    if encoding != Some(Encoding::Binary) && !m.expressions.borrow().known_valid(&header) {
        let ascii = crate::string_encoding::is_encoding(m, &header, Encoding::Ascii);
        let mut arena = m.expressions.borrow_mut();
        let valid = arena.apply(PureOp::ValidEncoding, vec![header.clone()], Types::BOOL);
        let absent = arena.apply(PureOp::IsNil, vec![header], Types::BOOL);
        let test = arena.select(absent, Value::Bool(true), valid)?;
        let message = arena.select(
            ascii,
            Value::text("invalid byte sequence in US-ASCII"),
            Value::text("invalid byte sequence in UTF-8"),
        )?;
        return Ok(Some(Step::Checked {
            success_alias: None,
            test,
            result,
            failure: crate::machine::Completion::Raise(Value::error_with_message(
                "ArgumentError",
                message,
            )),
            destination,
        }));
    }
    returning(m, result, destination)
}

fn returning(m: &mut Machine, value: Value, destination: usize) -> Result<Option<Step>, Failure> {
    m.reload()?;
    let caller = m.stack.last_mut().ok_or("Forwarded continuation")?;
    caller.registers[destination] = value;
    caller.pc += 1;
    Ok(Some(Step::Continue))
}
