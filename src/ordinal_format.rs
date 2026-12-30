//! A closed gsub block of the form { |ch| sprintf(format, ch.ord) }.
//! Reject additional sends, captured variables and control-flow edges.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{Encoding, Types},
    flow::Record,
    machine::{Machine, Step},
    opcode::Opcode::*,
    value::Value,
};

fn format(record: &Record) -> Option<(String, String, bool, i64)> {
    let [enter, literal, argument, ordinal, call, ret] = record.instructions.as_slice() else {
        return None;
    };
    if [
        enter.op.clone(),
        literal.op.clone(),
        argument.op.clone(),
        ordinal.op.clone(),
        call.op.clone(),
        ret.op.clone(),
    ] != [Enter, StringLiteral, Move, SendZero, SendSelf, Return]
        || !record.catch_handlers.is_empty()
        || !record.children.is_empty()
        || enter.args.as_ref() != [262144]
    {
        return None;
    }
    let [reg, pool] = literal.args.as_ref() else {
        return None;
    };
    let [a, ord] = ordinal.args.as_ref() else {
        return None;
    };
    let [dest, send, 2] = call.args.as_ref() else {
        return None;
    };
    if *reg != dest.checked_add(1)?
        || *a != reg.checked_add(1)?
        || ret.args.as_ref() != [*dest]
        || argument.args.as_ref() != [*a, 1]
        || record.symbols.get(*ord as usize)? != "ord"
        || record.symbols.get(*send as usize)? != "sprintf"
    {
        return None;
    }
    let row = record.pool.get(*pool as usize)?;
    if row["type"] != 0 {
        return None;
    }
    let bytes = crate::value::unhex(row["bytes"].as_str()?).ok()?;
    if !bytes.is_ascii() || bytes.len() > 64 {
        return None;
    }
    let (prefix, field) = std::str::from_utf8(&bytes).ok()?.split_once('%')?;
    let (field, width) = if let Some(rest) = field.strip_prefix('0') {
        let width = rest.as_bytes().first()?.checked_sub(b'0')?;
        if !(1..=9).contains(&width) {
            return None;
        }
        (&rest[1..], i64::from(width))
    } else {
        (field, 0)
    };
    let upper = match field.as_bytes().first()? {
        b'X' => true,
        b'x' => false,
        _ => return None,
    };
    if field[1..].contains('%') {
        return None;
    }
    Some((prefix.into(), field[1..].into(), upper, width))
}

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    regexp: &Value,
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let Value::Block { rid, receiver: target, strict: false, .. } = block else {
        return Ok(None);
    };
    let Some((prefix, suffix, upper, width)) = m.records.get(rid).and_then(|rec| format(rec)) else {
        return Ok(None);
    };
    let Some((source, 0)) = crate::regexp::substitution_regexp(m, regexp)? else {
        return Ok(None);
    };
    let Some(body) = source.strip_prefix(b"[").and_then(|s| s.strip_suffix(b"]")) else {
        return Ok(None);
    };
    let (negate, body) = body.strip_prefix(b"^").map_or((false, body), |s| (true, s));
    let category = match body {
        b"[:print:]" => "print",
        b"[:cntrl:]" => "cntrl",
        b"[:ascii:]" => "ascii",
        _ => return Ok(None),
    };
    let binary = crate::string_encoding::is_encoding(m, receiver, Encoding::Binary);
    let ascii = crate::string_encoding::is_encoding(m, receiver, Encoding::Ascii);
    let owner = m.world.owner(target, &m.state)?;
    for selector in ["sprintf", "__sprintf", "Integer", "__vm_format_field"] {
        verify(m, &owner, selector, true)?;
    }
    for (class, selectors) in [
        (
            "String",
            &[
                "ord",
                "__core_string_codepoint",
                "getbyte",
                "bytesize",
                "byteslice",
                "dup",
                "<<",
                "*",
                "upcase",
            ][..],
        ),
        ("Integer", &["to_s", "abs", "chr", "&", "|", "-", "*", "==", "!=", "<", ">", ">="][..]),
        ("Class", &["==="][..]),
    ] {
        for selector in selectors {
            verify(m, class, selector, selector.starts_with("__"))?;
        }
    }
    let bang = name == "gsub!";
    crate::regexp::verify_table_substitution(m, name, implicit)?;
    crate::regexp::verify_substitution_receiver(m, receiver, bang)?;
    if let Some(step) = crate::string_encoding::validate_bytes(m, receiver)? {
        return Ok(Some(step));
    }
    replace(
        m,
        receiver,
        regexp,
        bang,
        destination,
        binary.clone(),
        ascii,
        "__wit_format_ordinals",
        &[
            receiver.clone(),
            binary,
            Value::text(category),
            Value::Bool(negate),
            Value::text(&prefix),
            Value::text(&suffix),
            Value::Bool(upper),
            Value::int(width),
        ],
    )
}

// An anchored, captureless, single ASCII word has the same offsets in
// bytes and in UTF-8. Keep the original encoding and the last match.
pub(crate) fn line_prefix(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    regexp: &Value,
    replacement: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some((source, 0)) = crate::regexp::substitution_regexp(m, regexp)? else { return Ok(None) };
    if !source.starts_with(b"^") || source.len() > 128 {
        return Ok(None);
    }
    let Some(pattern) = crate::regexp_finite::parse(&source, 0) else { return Ok(None) };
    // Case folding can match non-ASCII codepoints even for an ASCII
    // pattern. Only admit noncapturing groups with no added options.
    if pattern.start != 2 || pattern.end != 0 || pattern.words.is_empty()
        || source.split(|byte| *byte == b'(').skip(1).any(|group|
            !group.starts_with(b"?:") && !group.starts_with(b"?-"))
        || pattern.words.iter().any(|word| word.is_empty() || !word.is_ascii() || word.contains(&b'\n'))
    {
        return Ok(None);
    }
    // Keep the text matcher for UTF-8 alternatives. There is no need
    // to embed a trie when the host can scan the String directly.
    if pattern.words.len() > 1 && m.expressions.borrow().encoding(receiver) == Some(Encoding::Utf8) {
        return Ok(None);
    }
    let Some(text) = m.expressions.borrow().literal_bytes(replacement) else { return Ok(None) };
    if !text.is_ascii() || text.contains(&b'\\') || text.len() > 128 {
        return Ok(None);
    }
    let bang = name == "gsub!";
    crate::regexp::verify_table_substitution(m, name, implicit)?;
    crate::regexp::verify_replacement(m)?;
    crate::regexp::verify_substitution_receiver(m, receiver, bang)?;
    if let Some(step) = crate::string_encoding::validate_bytes(m, receiver)? {
        return Ok(Some(step));
    }
    let [word] = pattern.words.as_slice() else {
        // The ordered trie chooses the first matching alternative. It
        // copies the String tag even when it is only known at runtime.
        let table = pattern.words.iter().map(|word| (word.clone(), text.clone())).collect();
        let data = pattern.replacement_table_with_compact(&table, false);
        let result = crate::regexp::table_aggregate(m, receiver, data, true);
        let encoding = m.expressions.borrow().encoding(receiver);
        return crate::regexp::finish_substitution_result(m, receiver, regexp, bang, result, encoding, destination);
    };
    let binary = crate::string_encoding::is_encoding(m, receiver, Encoding::Binary);
    let ascii = crate::string_encoding::is_encoding(m, receiver, Encoding::Ascii);
    replace(
        m,
        receiver,
        regexp,
        bang,
        destination,
        binary,
        ascii,
        "__wit_replace_line_prefix",
        &[receiver.clone(), Value::Bytes(word.clone().into()), Value::Bytes(text.into())],
    )
}

fn replace(
    m: &mut Machine,
    receiver: &Value,
    regexp: &Value,
    bang: bool,
    destination: usize,
    binary: Value,
    ascii: Value,
    method: &str,
    args: &[Value],
) -> Result<Option<Step>, Failure> {
    let mut call = crate::host::prepare(
        m,
        &Value::Class("Regexp".into()),
        method,
        args,
        true,
        &Value::Nil,
        destination,
    )?
    .ok_or("missing ASCII substitution service")?;
    let [output, start, end] = call.outputs.as_slice() else {
        return Err("ASCII substitution result shape".into());
    };
    // The replacement consists only of ASCII. Retain the input tag on
    // the result as a value, without cloning the remainder of the method.
    let text = {
        let mut arena = m.expressions.borrow_mut();
        let raw = output.value.clone();
        let utf8 = arena.encoded(raw.clone(), Encoding::Utf8, Types::BYTES);
        let us = arena.encoded(raw.clone(), Encoding::Ascii, Types::BYTES);
        let text = arena.select(ascii, us, utf8)?;
        arena.select(binary, raw, text)?
    };
    let aggregate =
        Value::Record("substitution".into(), vec![text, start.value.clone(), end.value.clone()].into());
    call.substitution = Some(Box::new(crate::regexp::HostSubstitution::from_slots(
        m,
        receiver,
        regexp,
        bang,
        aggregate,
        Encoding::Binary,
    )));
    Ok(Some(Step::Host(call)))
}
