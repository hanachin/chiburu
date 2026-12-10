//! Recognize a closed byte-formatting block and build the substitution table.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding},
    flow::Record,
    machine::{Machine, Step},
    opcode::Opcode::*,
    value::Value,
};

fn format(record: &Record) -> Option<(Vec<u8>, Vec<u8>, bool)> {
    let [enter, literal, backref, ordinal, modulo, ret] = record.instructions.as_slice() else {
        return None;
    };
    if [
        enter.op.clone(),
        literal.op.clone(),
        backref.op.clone(),
        ordinal.op.clone(),
        modulo.op.clone(),
        ret.op.clone(),
    ] != [Enter, StringLiteral, GetGlobal, SendZero, Send, Return]
        || !record.catch_handlers.is_empty()
        || !record.children.is_empty()
        || enter.args.as_ref() != [0]
    {
        return None;
    }
    let [reg, pool] = literal.args.as_ref() else {
        return None;
    };
    let [matched, global] = backref.args.as_ref() else {
        return None;
    };
    let [argument, ord] = ordinal.args.as_ref() else {
        return None;
    };
    let [format, percent, 1] = modulo.args.as_ref() else {
        return None;
    };
    if reg.checked_add(1)? != *matched
        || argument != matched
        || format != reg
        || ret.args.as_ref() != [*reg]
        || record.symbols.get(*global as usize)?.as_str() != "$&"
        || record.symbols.get(*ord as usize)?.as_str() != "ord"
        || record.symbols.get(*percent as usize)?.as_str() != "%"
    {
        return None;
    }
    let row = record.pool.get(*pool as usize)?;
    if row["type"] != 0 {
        return None;
    }
    let bytes = crate::value::unhex(row["bytes"].as_str()?).ok()?;
    if bytes.len() > 32 || !bytes.is_ascii() {
        return None;
    }
    let mut bytes = bytes.as_slice();
    let mut first = Vec::new();
    let mut second = Vec::new();
    let mut upper = None;
    while let Some((&byte, rest)) = bytes.split_first() {
        bytes = rest;
        let out = if upper.is_some() {
            &mut second
        } else {
            &mut first
        };
        if byte != b'%' {
            out.push(byte);
        } else if let Some(rest) = bytes.strip_prefix(b"%") {
            out.push(b'%');
            bytes = rest;
        } else if upper.is_none() {
            let [b'0', b'2', hex @ (b'X' | b'x'), rest @ ..] = bytes else {
                return None;
            };
            upper = Some(*hex == b'X');
            bytes = rest;
        } else {
            return None;
        }
    }
    Some((first, second, upper?))
}

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let ([regexp], Value::Block { rid, frame, .. }) = (args, block) else {
        return Ok(None);
    };
    if name != "gsub!"
        || expr::types(receiver) != Some(expr::Types::BYTES)
        || m.expressions.borrow().encoding(receiver) != Some(Encoding::Binary)
        || m.world.owner(regexp, &m.state)? != "Regexp"
    {
        return Ok(None);
    }
    let Some((prefix, suffix, upper)) = m.records.get(rid).and_then(|record| format(record)) else {
        return Ok(None);
    };
    let caller = m.stack.last().ok_or("byte formatting caller")?;
    let home = m.state.object(&caller.frame)?.ivars.get("backref_owner");
    if home.is_none()
        || home
            != m.state
                .object(&Value::Local(*frame))?
                .ivars
                .get("backref_owner")
    {
        return Ok(None);
    }
    let Some((source, flags)) = crate::regexp::substitution_regexp(m, regexp)? else {
        return Ok(None);
    };
    let Some(language) = crate::regexp_byte_exclusion::language(&source, flags) else {
        return Ok(None);
    };
    crate::regexp::verify_match_data(m)?;
    verify(m, "String", name, implicit)?;
    for (owner, methods) in [
        (
            "String",
            &[
                "__string_sub",
                "ord",
                "%",
                "__sprintf",
                "__vm_format_field",
                "__core_string_mutable",
                "__core_string_replace",
                "__core_type",
                "__core_string_codepoint",
                "__chiburu_backref_substitution_set",
                "Integer",
                "dup",
                "[]",
                "getbyte",
                "bytesize",
                "byteslice",
                "<<",
                "to_s",
                "+",
                "*",
                "length",
                "empty?",
                "upcase",
            ][..],
        ),
        (
            "Integer",
            &[
                "==",
                "!=",
                "<",
                "<=",
                ">=",
                ">",
                "+",
                "-",
                "*",
                "&",
                "|",
                "abs",
                "chr",
                "to_s",
                "===",
                "__core_type",
            ][..],
        ),
        ("Array", &["length", "[]", "empty?"][..]),
        ("Regexp", &["match", "__search"][..]),
        ("MatchData", &["begin", "end", "[]", "__group"][..]),
        ("Class", &["==="][..]),
    ] {
        for method in methods {
            verify(
                m,
                owner,
                method,
                method.starts_with("__") || *method == "Integer",
            )?;
        }
    }
    if m.contracts.is_some() {
        for class in ["Integer", "Array", "String", "Regexp", "MatchData"] {
            let Some(value) = m.world.constant("Object", class, false)? else {
                return Ok(None);
            };
            if m.world.decode(&value)? != Value::Class(class.into()) {
                return Ok(None);
            }
        }
    }
    let mut words = Vec::with_capacity(language.len());
    let mut replacements = std::collections::HashMap::with_capacity(language.len());
    let digits = if upper {
        b"0123456789ABCDEF"
    } else {
        b"0123456789abcdef"
    };
    for byte in language {
        let word = vec![byte];
        let mut text = prefix.clone();
        text.extend([digits[(byte >> 4) as usize], digits[(byte & 15) as usize]]);
        text.extend_from_slice(&suffix);
        replacements.insert(word.clone(), text);
        words.push(word);
    }
    let pattern = crate::regexp_finite::Pattern {
        words,
        start: 0,
        end: 0,
    };
    crate::regexp::finish_substitution(
        m,
        receiver,
        regexp,
        true,
        pattern.replacement_table(&replacements),
        destination,
    )
}
