//! Use the checked Regexp match and MatchData position for String#index.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Expr, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    args: &[Value],
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let [pattern @ (Value::Local(_) | Value::Saved(_)), position @ ..] = args else {
        return Ok(None);
    };
    let types = expr::types(receiver);
    if !matches!(types, Some(Types::BYTES | Types::OPTIONAL_BYTES))
        || position.len() > 1
        || m.world.owner(pattern, &m.state)? != "Regexp"
    {
        return Ok(None);
    }
    if m.world
        .lookup("String", "index", implicit, true, false, None)?
        .is_some_and(|(rid, _, key)| m.world.snapshot["core_methods"][key].as_u64() != Some(rid))
        || types == Some(Types::OPTIONAL_BYTES)
            && crate::reflection::presence(&m.world, "NilClass", "index")?.0
    {
        return Ok(None);
    }
    verify(m, "String", "index", implicit)?;
    verify(m, "Regexp", "match", false)?;
    verify(m, "MatchData", "begin", false)?;
    // The reference adapter passes an absent String to Regexp#match as nil.
    let offset = position.first().cloned().unwrap_or_else(|| Value::int(0));
    if types == Some(Types::BYTES) {
        if let Some(step) = char_class_index(m, receiver, pattern, &offset, destination)? {
            return Ok(Some(step));
        }
    }
    let Step::Call(call) = m.call(
        pattern.clone(),
        "match",
        vec![receiver.clone(), offset],
        Value::Nil,
        false,
        vec![],
        destination,
    )?
    else {
        return Err("Regexp index requires the checked match body".into());
    };
    Ok(Some(Step::RegexpIndex(call)))
}

// A single ASCII class can be searched without materializing MatchData.
// For a text subject the high-byte mask must be uniform, so the first byte
// of a validated codepoint is enough to decide membership.
fn backref_unobserved(m: &Machine) -> bool {
    let Some(frame) = m.stack.last() else { return false; };
    if m.state.object(&frame.frame).ok().and_then(|object| object.ivars.get("backref_owner")) != Some(&frame.frame) {
        return false;
    }
    // A nested lexical block can read or export the match. Leave the
    // ordinary MatchData path available in that case.
    frame.record.children.is_empty() && frame.record.symbols.iter().all(|name| {
        !matches!(name.as_str(), "last_match" | "__chiburu_backref_get" | "eval" | "binding")
            && !name.strip_prefix('$').is_some_and(|name| {
                name.as_bytes().first().is_some_and(|&c| matches!(c, b'0'..=b'9' | b'~' | b'&' | b'+' | b'`' | 39))
            })
    })
}

fn char_class_index(
    m: &mut Machine, subject: &Value, pattern: &Value, position: &Value, destination: usize,
) -> Result<Option<Step>, Failure> {
    use crate::regexp_binary_atoms::{atom, contains, Language};
    if !backref_unobserved(m) || m.read_ivar(pattern, "@options")? != Value::int(0)
        || !m.expressions.borrow().integer_interval(position, 64)
            .is_some_and(|(low, high)| i64::try_from(low).is_ok() && i64::try_from(high).is_ok())
    {
        return Ok(None);
    }
    let source = m.read_ivar(pattern, "@source")?;
    let source = m.materialize(&source)?;
    let Some(source) = m.expressions.borrow().literal_bytes(&source) else { return Ok(None); };
    if !source.starts_with(b"[") || !source.is_ascii() {
        return Ok(None);
    }
    let mut rest = source.as_slice();
    let Some(mask) = atom(&mut rest, Language::Dfa) else { return Ok(None); };
    if !rest.is_empty() || (128..=255).any(|b| contains(&mask, b) != contains(&mask, 128)) {
        return Ok(None);
    }
    verify(m, "Regexp", "__search", true)?;
    verify(m, "String", "length", false)?;
    verify(m, "String", "[]", false)?;
    verify(m, "String", "bytesize", false)?;
    for method in ["<", ">", "+"] {
        verify(m, "Integer", method, false)?;
    }
    match crate::string_encoding::validate_bytes(m, subject) {
        Ok(Some(step)) => return Ok(Some(step)),
        Ok(None) => {}
        Err(Failure::Ruby(error)) => {
            // String#index rejects an out-of-range character position
            // before asking the regexp engine to inspect the encoding.
            let out_of_range = invalid_subject_offset(m, subject, position)?;
            match crate::branch_facts::known(m, &out_of_range) {
                Some(true) => {
                    crate::regexp::mark_backref(m)?;
                    return crate::arrays::returning(m, Value::Nil, destination);
                }
                Some(false) => return Err(Failure::Ruby(error)),
                None => return Ok(Some(Step::Refine { value: out_of_range, nil_test: false })),
            }
        }
        Err(error) => return Err(error),
    }
    crate::regexp::mark_backref(m)?;
    let value = m.expressions.borrow_mut().intern(Expr::CharClassIndex {
        value: subject.clone(),
        mask: Value::Bytes(mask.to_vec().into()),
        position: position.clone(),
    }, Types::INT.union(Types::NIL));
    crate::arrays::returning(m, value, destination)
}

fn invalid_subject_offset(m: &Machine, subject: &Value, position: &Value) -> Result<Value, Failure> {
    let mut arena = m.expressions.borrow_mut();
    let limit = arena.apply(PureOp::CharacterLength, vec![subject.clone()], Types::INT);
    let start = arena.apply(PureOp::Subtract, vec![Value::int(0), limit.clone()], Types::INT);
    let before = arena.apply(PureOp::Less, vec![position.clone(), start], Types::BOOL);
    let after = arena.apply(PureOp::Greater, vec![position.clone(), limit], Types::BOOL);
    Ok(arena.select(before, Value::Bool(true), after)?)
}
