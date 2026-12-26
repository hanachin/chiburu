//! Translate or count a single source-known ASCII character.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, Expr, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if matches!(name, "delete" | "delete!") {
        return delete(m, receiver, name, args, implicit, destination);
    }
    if !matches!((name, args.len()), ("count", 1) | ("tr", 2))
        || expr::types(receiver) != Some(Types::BYTES)
    {
        return Ok(None);
    }
    let arena = m.expressions.borrow();
    let bytes = args
        .iter()
        .map(|value| {
            let (literal, _) = arena.literal_content(value)?;
            let &[byte] = literal.as_slice() else {
                return None;
            };
            (byte.is_ascii() && (name == "count" || byte != b'\\')).then_some(byte)
        })
        .collect::<Option<Vec<_>>>();
    let mut mode = arena.encoding(receiver);
    let literal = arena.literal_content(receiver).map(|(bytes, _)| bytes);
    let valid = crate::branch_facts::valid_content(m, &arena, receiver);
    let table = if bytes.is_none() && name == "tr" {
        arena
            .literal_content(&args[0])
            .zip(arena.literal_content(&args[1]))
            .and_then(|((from, _), (to, encoding))| {
                translation(
                    &from,
                    &to,
                    encoding,
                    crate::constant_names::alphabet(&arena, receiver, 0),
                )
            })
    } else {
        None
    };
    drop(arena);
    if bytes.is_none() && table.is_none() {
        return Ok(None);
    }
    let ascii = crate::branch_facts::ascii_content(m, receiver);
    let needs_mode = !ascii && !valid
        || table.as_ref().is_some_and(|(_, unicode, _)| *unicode);
    if mode.is_none() && needs_mode {
        match crate::string_encoding::resolve_mode(m, receiver) {
            Ok(encoding) => mode = Some(encoding),
            Err(step) => return Ok(Some(step)),
        }
    }
    verify(m, "String", name, implicit)?;
    let helpers = if name == "count" {
        &["__core_ruby_string_sets", "__core_ruby_string_selected"][..]
    } else {
        &["__core_ruby_string_translate"][..]
    };
    for helper in helpers
        .iter()
        .copied()
        .chain(["__core_ruby_string_set", "each_codepoint"])
    {
        verify(m, "String", helper, true)?;
    }
    if name == "count" {
        for (owner, selectors) in [
            ("String", &["length", "__to_str", "encoding", "ascii_only?", "empty?"][..]),
            ("Encoding", &["==", "name"][..]),
            ("Array", &["empty?", "each", "index", "<<"][..]),
            ("Integer", &["+", "<", ">", "=="][..]),
        ] {
            for selector in selectors {
                verify(m, owner, selector, false)?;
            }
        }
    }
    let table = if let Some((table, unicode, alphabet)) = table {
        let table = Value::Bytes(table.into());
        let unicode = if unicode && mode != Some(Encoding::Utf8) {
            if !ascii {
                let test = m.expressions.borrow_mut().apply(
                    PureOp::AsciiOnly,
                    vec![receiver.clone()],
                    Types::BOOL,
                );
                match crate::branch_facts::known(m, &test) {
                    Some(true) => {}
                    Some(false) => return Err(Failure::Ruby(crate::string_encoding::incompatible(
                        mode.ok_or("String translation encoding")?,
                        Encoding::Utf8,
                    ))),
                    None => return Ok(Some(Step::Refine { value: test, nil_test: false })),
                }
            }
            let test = m.expressions.borrow_mut().intern(
                Expr::TableMatched { value: receiver.clone(), table: table.clone() },
                Types::BOOL,
            );
            match crate::branch_facts::known(m, &test) {
                Some(matched) => matched,
                None => return Ok(Some(Step::Refine { value: test, nil_test: false })),
            }
        } else {
            unicode
        };
        Some((table, unicode, alphabet))
    } else {
        None
    };
    let test = if !valid && !ascii && mode != Some(Encoding::Binary) {
        let mode = mode.ok_or("String operation encoding")?;
        let test = m.expressions.borrow_mut().apply(
            PureOp::ValidEncoding,
            vec![receiver.clone()],
            Types::BOOL,
        );
        match m.resolve(&test).truth_known() {
            Some(true) => None,
            Some(false) => return Err(Failure::Ruby(crate::string_encoding::invalid_bytes(mode))),
            None => Some(test),
        }
    } else {
        None
    };
    let mut arena = m.expressions.borrow_mut();
    let result = if let Some((table, unicode, alphabet)) = table {
        arena.fresh(
            Expr::TranslateAscii {
                value: receiver.clone(),
                table,
                unicode,
                alphabet: alphabet.map(Into::into),
            },
            Types::BYTES,
        )
    } else {
        let bytes = bytes.ok_or("String operation bytes")?;
        let from = bytes[0];
        let to = bytes.get(1).copied();
        match (literal, to) {
            (Some(bytes), None) => Value::int(bytes.iter().filter(|&&b| b == from).count() as i64),
            (Some(mut bytes), Some(to)) => {
                for byte in &mut bytes {
                    if *byte == from {
                        *byte = to;
                    }
                }
                let value = arena.fresh_copy(Value::Bytes(bytes.into()));
                arena.encoded(value, mode.ok_or("String literal encoding")?, Types::BYTES)
            }
            (None, _) => arena.fresh(
                Expr::AsciiStringOp {
                    value: receiver.clone(),
                    from,
                    to,
                },
                if to.is_some() {
                    Types::BYTES
                } else {
                    Types::INT
                },
            ),
        }
    };
    drop(arena);
    if let Some(test) = test {
        return Ok(Some(Step::Checked {
            success_alias: None,
            test,
            result,
            failure: crate::machine::Completion::Raise(crate::string_encoding::invalid_bytes(
                mode.ok_or("String operation encoding")?,
            )),
            destination,
        }));
    }
    returning(m, result, destination)
}

/// Positive ASCII source alphabets with a literal UTF-8 replacement alphabet.
fn translation(
    from: &[u8],
    to: &[u8],
    encoding: expr::Encoding,
    source_alphabet: Option<crate::constant_names::Alphabet>,
) -> Option<(Vec<u8>, bool, Option<crate::constant_names::Alphabet>)> {
    if from.is_empty()
        || !from.is_ascii()
        || from[0] == b'^'
        || from.contains(&b'\\')
        || from[1..from.len().saturating_sub(1).max(1)].contains(&b'-')
        || (encoding != expr::Encoding::Utf8 && !to.is_ascii())
    {
        return None;
    }
    let mut replacement = std::str::from_utf8(to)
        .ok()?
        .chars()
        .map(|c| {
            if matches!(c, '\\' | '^' | '-') {
                return None;
            }
            let mut bytes = [0; 4];
            Some(c.encode_utf8(&mut bytes).as_bytes().to_vec())
        })
        .collect::<Option<Vec<_>>>()?;
    if replacement.is_empty() {
        replacement.push(vec![]);
    }
    let mut words = Vec::new();
    let mut mappings = std::collections::HashMap::new();
    for (index, byte) in from.iter().enumerate() {
        let word = vec![*byte];
        let value = replacement[index.min(replacement.len() - 1)].clone();
        if mappings.insert(word.clone(), value).is_none() {
            words.push(word);
        }
    }
    let pattern = crate::regexp_finite::Pattern {
        words,
        start: 0,
        end: 0,
    };
    let alphabet = source_alphabet.and_then(|alphabet| {
        alphabet.mapped(|c| {
            if c.is_ascii() {
                if let Some(bytes) = mappings.get(&vec![c as u8]) {
                    let mut mapped = std::str::from_utf8(bytes).ok()?.chars();
                    let first = mapped.next()?;
                    return mapped.next().is_none().then_some(first);
                }
            }
            Some(c)
        })
    });
    Some((
        pattern.replacement_table(&mappings),
        !to.is_ascii(),
        alphabet,
    ))
}

fn delete(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let [pattern] = args else { return Ok(None) };
    if expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    let Some(bytes) = m.expressions.borrow().literal_bytes(pattern) else {
        return Ok(None);
    };
    let Some((table, _, _)) = translation(&bytes, b"", expr::Encoding::Utf8, None) else {
        return Ok(None);
    };
    verify(m, "String", name, implicit)?;
    for helper in [
        "__core_ruby_string_set",
        "__core_ruby_string_sets",
        "__core_ruby_string_selected",
        "each_codepoint",
    ] {
        verify(m, "String", helper, true)?;
    }
    let mutable = name == "delete!";
    let plain = bytes.is_ascii() && !bytes.iter().any(|byte| b"^-\\".contains(byte));
    if mutable {
        for helper in [
            "delete",
            "__core_string_mutable",
            "__core_string_replace",
            "==",
        ] {
            verify(m, "String", helper, true)?;
        }
        if m.state.frozen_bytes.contains(receiver) {
            if plain {
                let test = m.expressions.borrow_mut().apply(
                    PureOp::Equal,
                    vec![receiver.clone(), Value::text("")],
                    Types::BOOL,
                );
                match crate::branch_facts::known(m, &test) {
                    Some(true) => return returning(m, Value::Nil, destination),
                    Some(false) => {}
                    None => return Ok(Some(Step::Refine { value: test, nil_test: false })),
                }
            }
            return Err(Failure::Ruby(Value::error("FrozenError")));
        }
        if plain && crate::regexp_capture_bytes::possible(&m.expressions.borrow(), receiver)
            .is_some_and(|possible| bytes.iter().all(|b| possible[usize::from(b / 8)] & (1 << (b % 8)) == 0))
        {
            return returning(m, Value::Nil, destination);
        }
    }
    if let Some(step) = crate::string_encoding::validate_bytes(m, receiver)? {
        return Ok(Some(step));
    }
    let table = Value::Bytes(table.into());
    // A private String keeps its Ruby identity through the alias table.
    // With no selected character the translation is byte-for-byte identical,
    // so only a live return value needs to distinguish nil from self.
    let discard_result = mutable && m.stack.last().is_some_and(|frame| {
        frame.flow.valid && destination >= frame.record.nlocals
            && frame.record.instructions.get(frame.pc).is_some_and(|row|
                row.op == crate::opcode::Opcode::Send && row.args.first() == Some(&(destination as i64))
                && row.args.get(1).and_then(|i| frame.record.symbols.get(*i as usize)).is_some_and(|n| n == name))
            && m.register_liveness(frame).is_some_and(|live| live.before.get(frame.pc + 1)
                .is_some_and(|set| !set.bit(destination as u64)))
    }) && !crate::string_mutability::shared(m, receiver)
        && !m.state.world_ivars.contains_key(receiver)
        && crate::string_mutability::observe_frozen(m, receiver) == Value::Bool(false)
        && crate::string_replace::owned_copy(&m.expressions.borrow(), receiver);
    if mutable && !discard_result {
        let test = m.expressions.borrow_mut().intern(
            Expr::TableMatched {
                value: receiver.clone(),
                table: table.clone(),
            },
            Types::BOOL,
        );
        match m.resolve(&test).truth_known() {
            Some(false) => return returning(m, Value::Nil, destination),
            None => {
                return Ok(Some(Step::Refine {
                    value: test,
                    nil_test: false,
                }))
            }
            Some(true) => {}
        }
    }
    let result = m.expressions.borrow_mut().fresh(
        Expr::TranslateAscii {
            value: receiver.clone(),
            table,
            unicode: false,
            alphabet: None,
        },
        Types::BYTES,
    );
    if mutable {
        m.replace_string_alias(receiver, result.clone())?;
    }
    returning(m, result, destination)
}

fn returning(m: &mut Machine, value: Value, destination: usize) -> Result<Option<Step>, Failure> {
    crate::arrays::returning(m, value, destination)
}
