//! Optional WIT transport for source-proved finite binary substitutions.
use crate::{
    builtins::Failure, dynamic::verify, expr::{Expr, Types}, host::{Invocation, Scalar, Slot, WireArgument},
    machine::Machine, value::Value,
};
use indexmap::IndexMap;
use sha2::{Digest, Sha256};
use std::{collections::HashMap, sync::OnceLock};

const CATALOG: &str = include_str!("../compiler/ruby/host/generated/regexp-bulk.json");

pub(crate) fn enabled() -> bool {
    std::env::var("CHIBURU_REGEXP_BULK").as_deref() == Ok("1")
}

fn contract() -> Result<(&'static str, &'static str), String> {
    static CONTRACT: OnceLock<Result<(String, String), String>> = OnceLock::new();
    CONTRACT.get_or_init(|| {
        let sources = [
            ("regexp-bulk.wit", include_bytes!("../compiler/ruby/host/regexp-bulk.wit").as_slice(),
             "de4ceb225ccf18a474261b528b61ea09baf2a764b076da22bc5280734db3899f"),
            ("regexp-bulk.json", CATALOG.as_bytes(),
             "2ad1316085197de4e9a2dda073ffe78e2b89560b756db749d90af8fa60327daa"),
            ("regexp-bulk-binding.mjs", include_bytes!("../compiler/ruby/host/generated/regexp-bulk-binding.mjs").as_slice(),
             "31ab57eaa8c608f1f2c7ff745ab7ccf3ddd66d66fbcbb89ee404c5831796cf79"),
            ("regexp-bulk-service.mjs", include_bytes!("../compiler/ruby/host/regexp-bulk-service.mjs").as_slice(),
             "8e1d9902b598c10e92a32dccb2001ad7567b94e4aa6f1732708574d7be865cc9"),
            ("runtime.mjs", include_bytes!("../compiler/ruby/host/runtime.mjs").as_slice(),
             "cf20b874da0617d818a70111731be748523fa31eee2c4848633cb9fe3d3c43c1"),
        ];
        for (name, source, expected) in sources {
            if format!("{:x}", Sha256::digest(source)) != expected {
                return Err(format!("bulk regexp source contract changed: {name}"));
            }
        }
        let catalog: serde_json::Value = serde_json::from_str(CATALOG).map_err(|e| e.to_string())?;
        let operation = &catalog["operations"][0];
        let field = |name: &str| operation[name].as_str().map(str::to_owned)
            .ok_or_else(|| format!("bulk regexp catalog has no {name}"));
        Ok((field("module")?, field("name")?))
    }).as_ref().map(|(module, name)| (module.as_str(), name.as_str())).map_err(Clone::clone)
}

pub(crate) fn table(source: &[u8], words: &[Vec<u8>], replacements: &HashMap<Vec<u8>, Vec<u8>>) -> (Vec<u8>, usize) {
    let mut mask = [0u8; 32];
    let mut groups = IndexMap::<(usize, usize), (Vec<u8>, Vec<u8>)>::new();
    let mut factor = 1;
    for word in words {
        let first = word[0];
        mask[(first / 8) as usize] |= 1 << (first % 8);
        let replacement = replacements.get(word).map(Vec::as_slice).unwrap_or_default();
        let (keys, values) = groups.entry((word.len(), replacement.len())).or_default();
        keys.extend_from_slice(word);
        values.extend_from_slice(replacement);
        factor = factor.max(replacement.len().div_ceil(word.len()));
    }
    let mut wire = mask.to_vec();
    fn u32(wire: &mut Vec<u8>, value: usize) {
        wire.extend((value as u32).to_le_bytes());
    }
    u32(&mut wire, source.len());
    wire.extend(source);
    wire.extend(0i64.to_le_bytes());
    u32(&mut wire, groups.len());
    for ((key_width, value_width), (keys, values)) in groups {
        for width in [key_width, value_width, keys.len()] {
            u32(&mut wire, width);
        }
        wire.extend(keys);
        u32(&mut wire, values.len());
        wire.extend(values);
    }
    (wire, factor)
}

fn verify_bindings(m: &mut Machine) -> Result<(), Failure> {
    for (owner, name, expected) in [("Object", "Host", "Host"), ("Host", "Regexp", "Host::Regexp")] {
        let value = m.world.decode(&m.world.classes[owner]["constants"][name])?;
        if value != Value::Class(expected.into()) {
            return Err("bulk Regexp Host class rebound".into());
        }
    }
    let owner = "SingletonClass:Host::Regexp";
    let contracts = m.contracts.as_mut().ok_or("bulk Regexp Host contracts missing")?;
    for name in ["search_spans", "search"] {
        contracts.source_method(&mut m.world, owner, name)?;
    }
    if m.world.lookup(owner, "__wit_search", true, true, false, None)?.is_some() {
        return Err("typed Host primitive overridden".into());
    }
    verify(m, "Array", "map", false)?;
    verify(m, "Hash", "[]", false)
}

pub(crate) fn prepare(
    m: &mut Machine, receiver: &Value, table: Vec<u8>, factor: usize, destination: usize,
) -> Result<Invocation, Failure> {
    let (module, name) = contract()?;
    verify_bindings(m)?;
    let mut arena = m.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    arena.nodes.push(Expr::Clock { event });
    let integer = Scalar::Integer { bytes: 8, signed: true, min: -1, max: 67_108_856 };
    let aggregate = Scalar::List(Box::new(Scalar::Bytes { utf8: false }));
    let result = arena.fresh(Expr::HostSlot { event, slot: 0, kind: aggregate.clone() }, Types::ARRAY);
    let error = arena.fresh(Expr::HostSlot { event, slot: u32::MAX, kind: Scalar::Bytes { utf8: true } }, Types::BYTES);
    Ok(Invocation {
        event, module: module.into(), name: name.into(), owner: "Host::RegexpBulk".into(),
        args: vec![
            WireArgument { kind: Scalar::Bytes { utf8: false }, value: receiver.clone() },
            WireArgument { kind: Scalar::Bytes { utf8: false }, value: Value::Bytes(table.into()) },
            WireArgument { kind: integer, value: Value::int(factor as i64) },
        ],
        outputs: vec![Slot { kind: aggregate, value: result.clone() }],
        error_start: None,
        error, result, destination, expected_wire: None, expected_list_length: None,
        expected_span: None, codec: Default::default(), chunked_uri: false, substitution: None, continue_with: None,
    })
}

pub(crate) fn is_call(call: &Invocation) -> bool {
    call.owner == "Host::RegexpBulk" && call.name == "replace-ascii-map"
}
