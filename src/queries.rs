//! Structural admission of source-lowered defined? queries, independent of captured observations.
use crate::{
    builtins::Failure,
    expr::{Encoding, Expr, Types},
    machine::{Call, Machine, Step},
    opcode::Opcode,
    value::Value,
};
use sha2::{Digest, Sha256};

pub fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    keywords: &[(Value, Value)],
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let (kind, field, prefix) = if name.starts_with("__chiburu_defined_ivar_") {
        (
            "defined_instance_variable",
            "instance_variable",
            "__chiburu_defined_ivar_",
        )
    } else if name.starts_with("__chiburu_defined_const_") {
        ("defined_constant", "constant", "__chiburu_defined_const_")
    } else if name.starts_with("__chiburu_defined_method_") {
        ("defined_method_call", "method", "__chiburu_defined_method_")
    } else {
        return Ok(None);
    };
    let a = m.stack.last().ok_or("query frame")?;
    let ins = &a.record.instructions[a.pc];
    let rid = a.record.id;
    crate::load_hints::inputs::site(rid, ins.pc as u64);
    let record = m.world.records.get(&rid).ok_or("query record missing")?;
    let generated = &record["generated_sites"];
    let row = if let Some(sites) = generated.as_array() {
        let mut rows = sites.iter().filter(|r| r["pc"].as_u64() == Some(ins.pc as u64));
        let site = rows.next().ok_or("source query requires one structural site")?;
        if rows.next().is_some() { return Err("source query requires one structural site".into()); }
        site
    } else {
        m.world.source_query_site(rid, ins.pc as u64).map_err(|reason| match reason {
            "missing_table" => "query metadata",
            _ => "source query requires one structural site",
        })?
    };
    let selector = row[field].as_str().ok_or("query selector")?.to_owned();
    let selector = selector.as_str();
    let path = row["source_path"].as_str().ok_or("query source")?;
    let offset = row["start_offset"].as_u64().ok_or("query offset")?;
    let hash = format!(
        "{:x}",
        Sha256::digest(format!("{path}:{offset}:{selector}").as_bytes())
    );
    let token = &hash[..12];
    let method = kind == "defined_method_call";
    let mut expected = vec![selector.as_bytes(), token.as_bytes()];
    let implicit = method && row["receiver_kind"] == "implicit";
    let explicit_self = method && row["receiver_kind"] == "self";
    if method {
        expected.push(if implicit { b"implicit" } else if explicit_self { b"self" } else { b"local" });
    }
    let op_ok = if method && !implicit && !explicit_self {
        matches!(ins.op, Opcode::SendBlock | Opcode::SendSelfBlock)
            && row["receiver_kind"] == "local"
    } else {
        matches!(ins.op, Opcode::Send | Opcode::SendSelf) && *block == Value::Nil
    };
    let arena = m.expressions.borrow();
    // The lowering passes self once more as an operand. Its presence
    // changes visibility, but must never redirect the query to a different object.
    let arguments_ok = args.len() == expected.len() + usize::from(explicit_self)
        && (!explicit_self || args.last() == Some(receiver))
        && args
            .iter()
            .zip(&expected)
            .all(|(value, bytes)| arena.literal_bytes(value).as_deref() == Some(*bytes));
    drop(arena);
    if row["kind"] != kind
        || row["token"] != token
        || row["synthetic_name"] != name
        || name != format!("{prefix}{token}__")
        || if generated.is_array() { record["generated_path"] != path } else { m.world.snapshot["source_record_paths"][rid.to_string()] != path }
        || !op_ok
        || ins.args.get(2).copied() != Some(args.len() as i64)
        || ins
            .args
            .get(1)
            .and_then(|index| a.record.symbols.get(*index as usize))
            .map(String::as_str)
            != Some(name)
        || !keywords.is_empty()
        || !arguments_ok
    {
        return Err("source query structural site mismatch".into());
    }
    if explicit_self {
        let value = defined_method(m, receiver, selector)?;
        crate::arrays::returning(m, value, destination)?;
        return Ok(Some(Step::Continue));
    }
    if implicit {
        // A bare call can see non-public methods on self. No receiver
        // thunk is needed, and checking visibility must not call the method.
        let owner = m.world.owner(receiver, &m.state)?;
        let (found, _) = crate::reflection::presence(&mut m.world, &owner, selector)?;
        if !found && crate::reflection::response_hook(&mut m.world, &owner)?.is_some() {
            return Err("defined? dynamic method hook requires protocol analysis".into());
        }
        let value = if found { description(m, "method") } else { Value::Nil };
        crate::arrays::returning(m, value, destination)?;
        return Ok(Some(Step::Continue));
    }
    if method {
        let Value::Block {
            rid,
            receiver,
            incoming,
            ..
        } = block
        else {
            return Err("method query requires a lexical receiver block".into());
        };
        return Ok(Some(Step::DefinedMethod(
            Call {
                rid: *rid,
                receiver: receiver.as_ref().clone(),
                args: Vec::new(),
                closure: block.clone(),
                block: incoming.as_ref().clone(),
                entry: None,
                keywords: Vec::new(),
                destination,
            },
            selector.into(),
        )));
    }
    let exists = if kind == "defined_instance_variable" {
        crate::struct_values::check_capture_field(&m.world, receiver, selector)?;
        m.check_projected_field(receiver, selector, false)?;
        if m.state.forbidden_saved_reads.contains(receiver) {
            return Err("recursive saved-object query needs a state contract".into());
        }
        if !selector.starts_with('@') {
            return Err("ivar query selector".into());
        }
        if let Some(capture) = &m.projection_capture {
            capture.borrow_mut().observe(receiver, selector, &Value::Nil, false);
        }
        if let Some(value) = m.state
            .world_ivars
            .get(receiver)
            .and_then(|fields| fields.get(selector))
        {
            let test = crate::instance_projection::slot_presence(value);
            crate::branch_facts::known(m, &test).ok_or(Failure::Refine(test))?
        } else {
            match receiver {
                Value::Local(_) => {
                    if let Some((pointer, _)) = m.state.object(receiver)?.ivars.get(selector)
                        .and_then(crate::request_environment::shared)
                    {
                        let (present, action) = crate::request_environment::present_cell(m, pointer.clone());
                        let label = description(m, "instance-variable");
                        let value = m.expressions.borrow_mut().select(present, label, Value::Nil)?;
                        crate::arrays::returning(m, value, destination)?;
                        return Ok(Some(Step::IteratorHash(action)));
                    }
                    let test = m.local_ivar_presence(receiver, selector)?;
                    crate::branch_facts::known(m, &test).ok_or(Failure::Refine(test))?
                }
                Value::Saved(id) if m.world.objects[id]["kind"] == "Instance" => {
                    m.world.objects[id]["ivars"].get(selector).is_some()
                }
                Value::Class(c) => m.world.classes.get(c.as_ref()).ok_or("ivar query class")?
                    ["ivars"].get(selector).is_some(),
                _ => return Err("ivar query storage".into()),
            }
        }
    } else {
        if !valid_constant(selector) {
            return Err("constant query selector".into());
        }
        let (nesting, _) = m.world.lexical_scope(rid)?;
        if nesting.iter().any(|owner| {
            m.world
                .classes
                .get(owner)
                .is_some_and(|c| c["constants"].get(selector).is_some())
        }) {
            true
        } else {
            if m.world.has_constant_named(selector) {
                return Err("constant query inherited/autoload visibility".into());
            }
            false
        }
    };
    let label = if exists {
        Some(if kind == "defined_constant" {
            "constant"
        } else {
            "instance-variable"
        })
    } else {
        None
    };
    let value = label.map_or(Value::Nil, |label| description(m, label));
    m.reload()?;
    let caller = m.stack.last_mut().ok_or("query continuation")?;
    caller.registers[destination] = value;
    caller.pc += 1;
    Ok(Some(Step::Continue))
}

fn valid_constant(name: &str) -> bool {
    let mut bytes = name.bytes();
    bytes.next().is_some_and(|byte| byte.is_ascii_uppercase())
        && bytes.all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
}

fn description(m: &mut Machine, label: &str) -> Value {
    let v = m
        .expressions
        .borrow_mut()
        .encoded(Value::text(label), Encoding::Ascii, Types::BYTES);
    crate::string_mutability::intrinsically_frozen(m, &v);
    v
}

/// Evaluate only method visibility. The receiver thunk has already run.
pub(crate) fn defined_method(
    m: &mut Machine,
    receiver: &Value,
    selector: &str,
) -> Result<Value, Failure> {
    let receiver = m.resolve(receiver);
    if let Value::Dynamic { types, .. } = &receiver {
        let mut answers = Vec::new();
        for (domain, accepted, owner) in m.world.runtime_classes.clone().iter() {
            if types.contains(domain) {
                answers.push((accepted, method_visible(m, owner, selector)?));
            }
        }
        let Some((_, first)) = answers.first().copied() else {
            return Err("method query receiver has no established dispatch class".into());
        };
        if answers.iter().all(|&(_, result)| result == first) {
            return Ok(if first { description(m, "method") } else { Value::Nil });
        }
        let yes = description(m, "method");
        let accepted = answers.into_iter().filter(|&(_, visible)| visible)
            .fold(0, |mask, (accepted, _)| mask | accepted);
        let mut arena = m.expressions.borrow_mut();
        let test = arena.intern(Expr::TypeTest { value: receiver, accepted }, Types::BOOL);
        return Ok(arena.select(test, yes, Value::Nil)?);
    }
    if matches!(&receiver, Value::Pointer { .. } | Value::Record(_, _) | Value::Sequence(_)) {
        return Err("method query receiver has no established dispatch class".into());
    }
    let owner = m.world.owner(&receiver, &m.state)?;
    Ok(if method_visible(m, &owner, selector)? {
        description(m, "method")
    } else {
        Value::Nil
    })
}

fn method_visible(m: &mut Machine, owner: &str, selector: &str) -> Result<bool, Failure> {
    let (found, visibility) = crate::reflection::presence(&m.world, owner, selector)?;
    if found {
        return match visibility.as_str() {
            "public" => Ok(true),
            "private" => Ok(false),
            "protected" => crate::reflection::protected_access(m, owner, selector),
            _ => Err("unknown method visibility".into()),
        };
    }
    if crate::reflection::response_hook(&mut m.world, owner)?.is_some() {
        return Err("defined? dynamic method hook requires protocol analysis".into());
    }
    Ok(false)
}

/// Check the syntax and operands that authorize the synthetic literal send.
pub(crate) fn regexp_site<'a>(
    m: &Machine, name: &str, args: &'a [Value], block: &Value,
) -> Result<Option<(&'a Value, Vec<u8>, i64)>, Failure> {
    let Some(token) = name
        .strip_prefix("__chiburu_regexp_literal_")
        .and_then(|name| name.strip_suffix("__"))
    else {
        return Ok(None);
    };
    let [source, flags, argument_token] = args else {
        return Err("regexp literal arity".into());
    };
    let arena = m.expressions.borrow();
    let bytes = arena
        .literal_bytes(source)
        .ok_or("regexp literal source must be static")?;
    let flags = flags.small()?;
    let a = m.stack.last().ok_or("regexp literal frame")?;
    if *block != Value::Nil || arena.literal_bytes(argument_token).as_deref() != Some(token.as_bytes()) {
        return Err("regexp literal structural site mismatch".into());
    }
    check_regexp_site(m, &a.record, a.pc, name, flags, token)?;
    Ok(Some((source, bytes, flags)))
}

pub(crate) fn check_regexp_site(
    m: &Machine, record: &crate::flow::Record, pc: usize, name: &str, flags: i64, token: &str,
) -> Result<(), Failure> {
    let ins = &record.instructions[pc];
    let rid = record.id;
    crate::load_hints::inputs::site(rid, ins.pc as u64);
    let site = m.world.source_query_site(rid, ins.pc as u64).map_err(|reason| match reason {
        "missing_table" => "regexp literal metadata",
        "missing_site" => "missing regexp literal site",
        _ => "regexp literal structural site mismatch",
    })?;
    if token.len() != 16
        || !token
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        || site["kind"] != "regexp_literal"
        || site["interpolated"] == true
        || if flags & 32 != 0 {
            site["encoding"] != "n"
        } else {
            !site["encoding"].is_null()
        }
        || site["synthetic_name"] != name
        || site["token"] != token
        || site["options"] != flags
        || site["source_path"] != m.world.snapshot["source_record_paths"][rid.to_string()]
        || !matches!(ins.op, Opcode::Send | Opcode::SendSelf)
        || ins.args.get(2) != Some(&3)
        || ins.args.get(1).and_then(|index| record.symbols.get(*index as usize))
            .map(String::as_str) != Some(name)
    {
        return Err("regexp literal structural site mismatch".into());
    }
    Ok(())
}
