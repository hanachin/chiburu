//! Ordered operations on the request-local state of the native strscan class.
use crate::{
    arrays::returning_with_action, builtins::Failure,
    expr::{self, Encoding, Expr, PureOp, Types}, machine::{Machine, Step},
    runtime_hashes::Action, value::Value,
};

#[derive(Clone, Copy, Debug, Hash, PartialEq, Eq)]
pub enum Op {
    New, Pos, Eos, Reset, ClearMatch, Matched, Capture, Run(u8), Literal(u8), HostFinish(u8),
    Get(bool), Peek, Seek, Rest, RestSize, Terminate, SetString, MatchInfo(u8),
}

impl Op {
    #[chiburu_wasm_templates::lower]
    pub(crate) fn wat(self, args: &[crate::wasm_commands::Code]) -> crate::wasm_commands::Code {
        if self == Self::New { return format!("(call $scanner_new {} {})", args[0], args[1]); }
        let p = format!("(i32.wrap_i64 (i64.load offset=8 {}))", args[0]);
        match self {
            Self::New => unreachable!(),
            Self::SetString => format!("(call $scanner_set_string {p} {})", args[1]),
            Self::Terminate => format!("(call $scanner_terminate {p})"),
            Self::Rest => format!("(call $scanner_peek {p} (i64.const 4294967295))"),
            Self::RestSize => format!("(call $scanner_rest_size {p})"),
            Self::MatchInfo(field) => format!("(call $scanner_match_info {p} (i32.const {field}))"),
            Self::Pos => format!("(call $scanner_pos {p})"),
            Self::Eos => format!("(call $scanner_eos {p})"),
            Self::ClearMatch => format!("(call $scanner_clear_match {p})"),
            Self::Reset => format!("(call $scanner_reset {p})"),
            Self::Matched => format!("(call $scanner_matched {p})"),
            Self::Literal(mode) => format!("(call $scanner_literal {p} {} (i32.const {mode}))", args[1]),
            Self::HostFinish(mode) => format!("(call $scanner_spans {p} {} (i32.const {mode}))", args[1]),
            Self::Run(mode) => format!("(call $scanner_run {p} {} (i32.const {mode}))", args[1]),
            Self::Get(character) => format!("(call $scanner_get {p} (i32.const {}))", u8::from(character)),
            Self::Capture | Self::Peek | Self::Seek => {
                let function = match self { Self::Capture => "capture", Self::Seek => "seek", _ => "peek" };
                format!("(call $scanner_{function} {p} (i64.load offset=8 {}))", args[1])
            }
        }
    }
}

fn arity(name: &str) -> Option<usize> {
    Some(match name {
        "scan_full" | "search_full" => 3,
        "string=" | "pos=" | "pointer=" | "peek" | "concat" | "<<" | "[]" | "scan" |
        "skip" | "check" | "match?" | "scan_until" | "skip_until" | "check_until" | "exist?" => 1,
        "string" | "fixed_anchor?" | "pos" | "pointer" | "eos?" | "reset" | "terminate" |
        "matched?" | "matched" | "size" | "matched_size" | "rest" | "rest_size" |
        "pre_match" | "post_match" | "getch" | "get_byte" => 0,
        _ => return None,
    })
}

pub(crate) fn native_method(class: &serde_json::Value, name: &str) -> bool {
    class["host_initialization_api"] == "strscan" && arity(name).is_some()
}

fn effect(m: &Machine, op: Op, args: Vec<Value>, types: Types, encoding: Option<Encoding>) -> (Value, Action) {
    let mut arena = m.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    // Captures allocate an independent String; the scanner keeps offsets only.
    let owned_string = op == Op::Capture;
    // Byte cursors, lengths and capture counts are bounded by the
    // address space. This also applies after refining an optional match.
    let slot = if types.contains(Types::INT) {
        arena.fresh(Expr::ScannerCount { event }, types)
    } else {
        arena.fresh(Expr::HashReadSlot {
            event, types, encoding, environment_string: false, owned_string,
        }, types)
    };
    (slot, Action::Scanner { op, event, args })
}

fn retain_source(m: &mut Machine, source: &Value) {
    let encoding = m.expressions.borrow().encoding(source);
    crate::runtime_hashes::mark_escape(m, source);
    if let Some(encoding) = encoding {
        crate::string_encoding::assume_retag(m, source, encoding);
    }
}

fn string_result(m: &Machine, source: &Value, types: Types) -> Option<Encoding> {
    if !types.contains(Types::BYTES) { return None; }
    [Encoding::Binary, Encoding::Utf8, Encoding::Ascii].into_iter().find(|&mode| {
        let test = crate::string_encoding::is_encoding(m, source, mode);
        crate::branch_facts::known(m, &test) == Some(true)
    })
}

pub(crate) fn initialize(
    m: &mut Machine, receiver: &Value, args: &[Value], keywords: &[(Value, Value)], destination: usize,
) -> Result<Step, Failure> {
    let scanner = m.state.object(receiver)?;
    if scanner.kind != "StringScanner" || !scanner.data.is_empty() {
        return Err("StringScanner needs fresh native storage".into());
    }
    let source = match args {
        [source] | [source, _] => source,
        _ => return Err(crate::exceptions::wrong_arguments(args.len(), "1..2")),
    };
    let fixed = match keywords {
        [] => Value::Bool(false),
        [(Value::Symbol(key), value)] if key.as_ref() == "fixed_anchor" => value.clone(),
        _ => return Err("unsupported StringScanner constructor keywords".into()),
    };
    let source = m.materialize(source)?;
    if expr::types(&source) != Some(Types::BYTES) { return Err("StringScanner.new needs a represented String".into()); }
    retain_source(m, &source);
    let (pointer, action) = effect(m, Op::New, vec![source.clone(), fixed.clone()], Types::INT, None);
    m.state = m.state.replace_data(receiver, vec![pointer, source, fixed])?;
    returning_with_action(m, receiver.clone(), destination, Some(action))?
        .ok_or_else(|| "StringScanner constructor continuation".into())
}

pub(crate) fn send(m: &mut Machine, receiver: &Value, name: &str, args: &[Value],
    keywords: &[(Value, Value)], destination: usize) -> Result<Option<Step>, Failure> {
    let Ok(object) = m.state.object(receiver) else { return Ok(None) };
    if object.kind != "StringScanner" { return Ok(None); }
    let Some(expected) = arity(name) else { return Ok(None) };
    let [pointer, source, fixed] = object.data.as_slice() else { return Err("invalid StringScanner layout".into()); };
    let (pointer, source, fixed) = (pointer.clone(), source.clone(), fixed.clone());
    if !keywords.is_empty() { return Err("StringScanner method with unsupported keywords".into()); }
    if args.len() != expected { return Err(crate::exceptions::wrong_arguments(args.len(), expected)); }
    let mut operands = vec![pointer];
    let small_integer = |m: &Machine, value: &Value| {
        expr::types(value) == Some(Types::INT) && m.expressions.borrow().integer_interval(value, 64)
            .is_some_and(|(lo, hi)| i64::try_from(lo).is_ok() && i64::try_from(hi).is_ok())
    };
    let full_mode = match (name, args) {
        ("scan_full" | "search_full", [_, advance, return_string]) => {
            let a = advance.truth_known().ok_or("StringScanner needs a known advance flag")?;
            let bytes = return_string.truth_known().ok_or("StringScanner needs a known return flag")?;
            Some((a, !bytes, name == "search_full"))
        }
        _ => None,
    };
    let args = if full_mode.is_some() { &args[..1] } else { args };
    let (op, types) = match (name, args) {
        ("string", []) => return returning_with_action(m, source, destination, None),
        ("string=", [text]) => {
            let text = m.materialize(text)?;
            if expr::types(&text) != Some(Types::BYTES) { return Err("StringScanner#string= needs a represented String".into()); }
            retain_source(m, &text);
            m.state = m.state.update(receiver, |o| o.data[1] = text.clone())?;
            operands.push(text.clone());
            let (_, action) = effect(m, Op::SetString, operands, Types::BYTES, None);
            return returning_with_action(m, text, destination, Some(action));
        }
        ("concat" | "<<", [suffix]) if expr::types(suffix) == Some(Types::BYTES) => {
            let mode = crate::heap_strings::replacement_mode(m, &source)?;
            if !mode.is_some_and(|e| m.expressions.borrow().encoding(suffix) == Some(e))
                && !crate::branch_facts::ascii_content(m, suffix) {
                return Err("StringScanner append needs compatible String encodings".into());
            }
            let mut arena = m.expressions.borrow_mut();
            let bytes = arena.apply(PureOp::Concat, vec![source.clone(), suffix.clone()], Types::BYTES);
            let bytes = match mode {
                Some(mode) => arena.encoded(bytes, mode, Types::BYTES),
                None => bytes,
            };
            drop(arena);
            let (_, action) = crate::string_replace::apply(m, &source, &bytes)?;
            return returning_with_action(m, receiver.clone(), destination, action);
        }
        ("rest", []) => (Op::Rest, Types::BYTES),
        ("rest_size", []) => (Op::RestSize, Types::INT),
        ("terminate", []) => (Op::Terminate, Types::NIL),
        ("size", []) => (Op::MatchInfo(0), Types::INT.union(Types::NIL)),
        ("matched_size", []) => (Op::MatchInfo(1), Types::INT.union(Types::NIL)),
        ("pre_match", []) => (Op::MatchInfo(2), Types::OPTIONAL_BYTES),
        ("post_match", []) => (Op::MatchInfo(3), Types::OPTIONAL_BYTES),
        ("fixed_anchor?", []) => {
            let test = m.expressions.borrow_mut().apply(PureOp::Truth, vec![fixed], Types::BOOL);
            return returning_with_action(m, test, destination, None);
        }
        ("pos" | "pointer", []) => (Op::Pos, Types::INT),
        ("eos?", []) => (Op::Eos, Types::BOOL),
        ("reset", []) => (Op::Reset, Types::NIL),
        ("matched?", []) => (Op::Matched, Types::BOOL),
        ("getch" | "get_byte", []) => (Op::Get(name == "getch"), Types::OPTIONAL_BYTES),
        ("matched", []) => {
            operands.push(Value::int(0));
            (Op::Capture, Types::OPTIONAL_BYTES)
        }
        ("[]", [i]) if small_integer(m, i) => {
            operands.push(i.clone());
            (Op::Capture, Types::OPTIONAL_BYTES)
        }
        ("peek", [count]) if small_integer(m, count) => {
            let negative = m.expressions.borrow_mut().apply(PureOp::Less, vec![count.clone(), Value::int(0)], Types::BOOL);
            match crate::branch_facts::known(m, &negative) {
                None => return Ok(Some(Step::Refine { value: negative, nil_test: false })),
                Some(true) => return Err(Failure::Ruby(Value::error_with_message("ArgumentError",
                    Value::text("negative string size (or size too big)")))),
                Some(false) => {}
            }
            operands.push(count.clone());
            (Op::Peek, Types::BYTES)
        }
        ("pos=" | "pointer=", [index]) if small_integer(m, index) => {
            let negative = m.expressions.borrow_mut().apply(PureOp::Less, vec![index.clone(), Value::int(0)], Types::BOOL);
            let Some(negative) = crate::branch_facts::known(m, &negative) else {
                return Ok(Some(Step::Refine { value: negative, nil_test: false }));
            };
            let mut arena = m.expressions.borrow_mut();
            let size = arena.apply(PureOp::ByteSize, vec![source.clone()], Types::INT);
            let position = if negative { arena.apply(PureOp::Add, vec![size.clone(), index.clone()], Types::INT) } else { index.clone() };
            let invalid = if negative { arena.apply(PureOp::Less, vec![position.clone(), Value::int(0)], Types::BOOL) }
                else { arena.apply(PureOp::Greater, vec![position.clone(), size], Types::BOOL) };
            drop(arena);
            match crate::branch_facts::known(m, &invalid) {
                None => return Ok(Some(Step::Refine { value: invalid, nil_test: false })),
                Some(true) => return Err(Failure::Ruby(Value::error_with_message("RangeError", Value::text("index out of range")))),
                Some(false) => {}
            }
            operands.push(position);
            (Op::Seek, Types::INT)
        }
        ("scan" | "skip" | "check" | "match?" | "scan_until" | "skip_until" | "check_until" | "exist?" | "scan_full" | "search_full", [re]) => {
            let advance = matches!(name, "scan" | "skip" | "scan_until" | "skip_until");
            let length = matches!(name, "skip" | "match?" | "skip_until" | "exist?");
            let search = name.ends_with("_until") || name == "exist?";
            let (advance, length, search) = full_mode.unwrap_or((advance, length, search));
            let mode = u8::from(advance) | u8::from(length) << 1 | u8::from(search) << 2;
            let result_type = if length { Types::INT.union(Types::NIL) } else { Types::OPTIONAL_BYTES };
            let argument = m.materialize(re)?;
            if expr::types(&argument) == Some(Types::BYTES) {
                if !crate::branch_facts::compatible_strings(m, &source, &argument) {
                    match crate::string_join::check_concat(m, &source, &argument) {
                        Err(Failure::Ruby(error)) => {
                            let (_, clear) = effect(m, Op::ClearMatch, operands, Types::NIL, None);
                            return Ok(Some(Step::IteratorHashRaise(clear, error)));
                        }
                        result => result?,
                    }
                }
                operands.push(argument);
                let (value, action) = effect(m, Op::Literal(mode), operands, result_type, string_result(m, &source, result_type));
                return returning_with_action(m, value, destination, Some(action));
            }
            let Some((bytes, flags)) = crate::regexp::substitution_regexp(m, re)? else { return Err("StringScanner needs a literal Regexp".into()); };
            let encoding = m.expressions.borrow().non_ascii_encoding(&source);
            let binary = encoding == Some(Encoding::Binary)
                || crate::branch_facts::known(m, &crate::string_encoding::is_encoding(m, &source, Encoding::Binary)) == Some(true);
            if !binary {
                match crate::string_encoding::validate_bytes(m, &source) {
                    Ok(Some(step)) => return Ok(Some(step)),
                    Err(Failure::Ruby(error)) => {
                        let (_, clear) = effect(m, Op::ClearMatch, operands, Types::NIL, None);
                        return Ok(Some(Step::IteratorHashRaise(clear, error)));
                    }
                    Err(other) => return Err(other),
                    Ok(None) => {}
                }
            }
            let program = m.world.cursor_patterns.borrow_mut().get(bytes.clone(), flags);
            let Some(program) = program else {
                if binary && !crate::branch_facts::ascii_content(m, &source) {
                    return Err("StringScanner host search needs a text subject".into());
                }
                // The scanner's cursor is a byte offset. In the default mode anchors
                // and lookbehind see only the suffix. With fixed_anchor the original
                // subject remains visible and search starts at the current position.
                let fixed = fixed.truth_known().ok_or("dynamic StringScanner anchor mode")?;
                let (subject, offset, before) = if fixed {
                    let (pos, read) = effect(m, Op::Pos, operands.clone(), Types::INT, None);
                    (source.clone(), pos, read)
                } else {
                    let (rest, read) = effect(m, Op::Rest, operands.clone(), Types::BYTES, Some(Encoding::Utf8));
                    (rest, Value::int(0), read)
                };
                let args = [Value::Bytes(bytes.into()), Value::int(flags), subject, offset];
                let mut call = crate::host::prepare(m, &Value::Class("Host::Regexp".into()), "__wit_search",
                    &args, true, &Value::Nil, destination)?.ok_or("missing scanner search primitive")?;
                operands.push(call.result.clone());
                let (result, after) = effect(m, Op::HostFinish(mode), operands, result_type,
                    string_result(m, &source, result_type));
                call.continue_with = Some(Box::new(crate::host::ContinueWith::Scanner { before, after, result }));
                return Ok(Some(Step::Host(call)));
            };
            if program.binary_only && !binary
                && !crate::branch_facts::ascii_content(m, &source) { return Err("StringScanner byte pattern needs a binary or ASCII-only subject".into()); }
            operands.push(Value::Bytes(program.table));
            (Op::Run(mode), result_type)
        }
        _ => return Err(format!("unsupported StringScanner#{name} arguments").into()),
    };
    let (value, action) = effect(m, op, operands, types, string_result(m, &source, types));
    returning_with_action(m, if matches!(op, Op::Reset|Op::Terminate) { receiver.clone() } else { value }, destination, Some(action))
}
