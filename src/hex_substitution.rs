//! A source-proved %HH substitution with a lexical backreference.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, Expr, PureOp, Types},
    flow::Record,
    machine::{Machine, Step},
    opcode::Opcode::*,
    value::Value,
};

fn captured_encoding(record: &Record) -> Option<usize> {
    let [enter, matched, one, two, slice, array, format, pack, encoding, force, ret] =
        record.instructions.as_slice()
    else {
        return None;
    };
    if !record.catch_handlers.is_empty()
        || !record.children.is_empty()
        || [
            &enter.op,
            &matched.op,
            &one.op,
            &two.op,
            &slice.op,
            &array.op,
            &format.op,
            &pack.op,
            &encoding.op,
            &force.op,
            &ret.op,
        ] != [
            &Enter,
            &GetGlobal,
            &LoadI1,
            &LoadI2,
            &Send,
            &Array,
            &StringLiteral,
            &Send,
            &GetUpvar,
            &Send,
            &Return,
        ]
        || enter.args.as_ref() != [0]
    {
        return None;
    }
    let [text, backref] = matched.args.as_ref() else {
        return None;
    };
    let arg = text.checked_add(1)?;
    let [r, slice, 2] = slice.args.as_ref() else {
        return None;
    };
    let [fmt, literal] = format.args.as_ref() else {
        return None;
    };
    let [p, pack, 1] = pack.args.as_ref() else {
        return None;
    };
    let [e, slot, 0] = encoding.args.as_ref() else {
        return None;
    };
    let [f, force, 1] = force.args.as_ref() else {
        return None;
    };
    let pool = record.pool.get(*literal as usize)?;
    let symbol = |index: &i64| record.symbols.get(*index as usize).map(String::as_str);
    (one.args.as_ref() == [arg]
        && two.args.as_ref() == [arg.checked_add(1)?]
        && [r, p, f].into_iter().all(|reg| reg == text)
        && [fmt, e].into_iter().all(|reg| *reg == arg)
        && array.args.as_ref() == [*text, 1]
        && ret.args.as_ref() == [*text]
        && symbol(backref) == Some("$&")
        && symbol(slice) == Some("[]")
        && symbol(pack) == Some("pack")
        && symbol(force) == Some("force_encoding")
        && pool["type"] == 0
        && pool["bytes"] == "4832")
        .then_some(*slot as usize)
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
    if name != "gsub"
        || m.contracts.is_none()
        || expr::types(receiver) != Some(Types::BYTES)
        || m.world.owner(regexp, &m.state)? != "Regexp"
    {
        return Ok(None);
    }
    let Some(slot) = m.records.get(rid).and_then(|r| captured_encoding(r)) else {
        return Ok(None);
    };
    let home = Value::Local(*frame);
    if m.stack.last().is_none_or(|caller| caller.frame != home) {
        return Ok(None);
    }
    let activation = m.state.object(&home)?;
    let captured = m
        .state
        .capture_slots
        .get(&(*frame, slot))
        .and_then(|cell| m.state.capture_cells.get(cell))
        .or_else(|| activation.data.get(slot));
    let captured = captured.cloned();
    let source = m.read_ivar(regexp, "@source")?;
    let source = match m.resolve(&source) {
        Value::Saved(id) => {
            let object = &m.world.objects[&id];
            if object["kind"] != "String" || !object["singleton_class"].is_null() {
                return Ok(None);
            }
            object["bytes"]
                .as_str()
                .map(crate::value::unhex)
                .transpose()?
        }
        value => m.expressions.borrow().literal_bytes(&value),
    };
    if source.as_deref() != Some(br"%[a-fA-F\d]{2}")
        || m.read_ivar(regexp, "@options")?.small() != Ok(0)
    {
        return Ok(None);
    }
    let mode = match crate::string_encoding::resolve_mode(m, receiver) {
        Ok(mode) => mode,
        Err(step) => return Ok(Some(step)),
    };
    let replacement_mode = if mode == Encoding::Ascii { Encoding::Utf8 } else { mode };
    if captured != Some(crate::string_encoding::saved(m, replacement_mode)?) {
        return Ok(None);
    }
    for (owner, methods) in [
        (
            "String",
            &[
                "gsub",
                "__string_sub",
                "[]",
                "length",
                "__core_string_length",
                "__core_string_char_slice",
                "__chiburu_backref_substitution_set",
                "+",
                "dup",
                "empty?",
                "force_encoding",
            ][..],
        ),
        ("Regexp", &["match", "__search"]),
        ("MatchData", &["initialize", "[]", "begin"]),
        ("Array", &["[]", "pack", "length", "empty?"]),
        ("Integer", &["+", "-", "<="]),
    ] {
        for method in methods {
            verify(
                m,
                owner,
                method,
                if *method == "gsub" {
                    implicit
                } else {
                    method.starts_with("__") || *method == "initialize"
                },
            )?;
        }
    }
    if mode != Encoding::Binary && !m.expressions.borrow().known_valid(receiver) {
        let test = m.expressions.borrow_mut().apply(
            PureOp::ValidEncoding,
            vec![receiver.clone()],
            Types::BOOL,
        );
        match m.resolve(&test).truth_known() {
            None => {
                return Ok(Some(Step::Refine {
                    value: test,
                    nil_test: false,
                }))
            }
            Some(false) => {
                return Err(Failure::Ruby(Value::Error {
                    class: "ArgumentError".into(),
                    message: Box::new(Value::text(if mode == Encoding::Ascii {
                        "invalid byte sequence in US-ASCII"
                    } else {
                        "invalid byte sequence in UTF-8"
                    })),
                    identity: Box::new(Value::Nil),
                    backtrace: Box::new(Value::Nil),
                    cause: Box::new(Value::Nil),
                    cause_explicit: false,
                }))
            }
            Some(true) => {}
        }
    }
    let aggregate = m.expressions.borrow_mut().intern(
        Expr::HexSubstitute {
            value: receiver.clone(),
        },
        Types::ARRAY,
    );
    crate::regexp::finish_substitution_result(
        m,
        receiver,
        regexp,
        false,
        aggregate,
        (mode != Encoding::Ascii).then_some(mode),
        destination,
    )
}
