//! Lower String trimming and case conversion with encoding and identity checks.
use crate::{
    arrays::returning,
    branch_facts,
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, Expr, PureOp, Types},
    machine::{Machine, Step},
    string_mutability, string_replace,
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
    if name == "scrub" {
        return scrub(m, receiver, args, implicit, destination);
    }
    if name == "count" {
        return count_literal_byte(m, receiver, args, implicit, destination);
    }
    let operation = name.strip_suffix('!').unwrap_or(name);
    let mutating = operation != name;
    let op = match operation {
        "succ" | "next" => return successor(m, receiver, name, args, implicit, destination),
        "strip" => PureOp::Strip,
        "lstrip" => PureOp::LStrip,
        "rstrip" => PureOp::RStrip,
        "downcase" => PureOp::Downcase,
        "upcase" => PureOp::Upcase,
        "capitalize" => PureOp::CapitalizeAscii,
        "swapcase" => PureOp::SwapcaseAscii,
        "reverse" | "chop" | "chomp" => {
            return boundary(m, receiver, name, operation, args, implicit, destination);
        }
        _ => return Ok(None),
    };
    if !args.is_empty() || expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    let ascii_variant = matches!(op, PureOp::CapitalizeAscii | PureOp::SwapcaseAscii);
    if ascii_variant && !branch_facts::ascii_content(m, receiver)
        && m.expressions.borrow().encoding(receiver) != Some(Encoding::Binary)
    {
        return Ok(None);
    }
    let case = ascii_variant || matches!(op, PureOp::Downcase | PureOp::Upcase);
    verify(m, "String", name, implicit)?;
    if mutating {
        verify(m, "String", operation, true)?;
        verify(m, "String", "==", false)?;
        for selector in ["__core_string_mutable", "__core_string_replace", "__string_mutable", "__string_replace"] {
            verify(m, "String", selector, true)?;
        }
        string_mutability::check_for_content_change(m, receiver)?;
    }
    let helpers: &[&str] = if case {
        &["__core_ruby_string_case", "__core_string_unicode_case"]
    } else {
        &[
            "__core_string_length", "__core_string_codepoint", "__core_ruby_string_space",
            "__string_space", "__core_string_char_slice", "__string_length",
            "__string_codepoint", "__string_char_slice",
        ]
    };
    for selector in helpers {
        verify(m, "String", selector, true)?;
    }
    if op == PureOp::Strip {
        verify(m, "String", "__core_ruby_string_lstrip", true)?;
        verify(m, "String", "__core_ruby_string_rstrip", true)?;
    }
    // A no-op bang method still checks frozen state above. It leaves the
    // original object and its byte constraint intact and returns nil.
    if mutating && crate::request_environment::known_ascii(m, receiver).is_some_and(|bytes| match op {
        PureOp::RStrip => !bytes.last().is_some_and(|b| matches!(*b, 0 | b'\t'..=b'\r' | b' ')),
        PureOp::Downcase => !bytes.iter().any(u8::is_ascii_uppercase),
        PureOp::Upcase => !bytes.iter().any(u8::is_ascii_lowercase),
        _ => false,
    }) {
        return returning(m, Value::Nil, destination);
    }
    if case && !branch_facts::valid_content(m, &m.expressions.borrow(), receiver) {
        let test = m.expressions.borrow_mut().apply(
            PureOp::ValidEncoding, vec![receiver.clone()], Types::BOOL,
        );
        match branch_facts::known(m, &test) {
            Some(true) => {}
            Some(false) => return Err(Failure::Ruby(
                Value::error_with_message("ArgumentError", Value::text("input string invalid"))
            )),
            None => return Ok(Some(Step::Refine { value: test, nil_test: false })),
        }
    }
    let op = if case && !ascii_variant
        && !branch_facts::ascii_content(m, receiver)
    {
        let utf8 = crate::string_encoding::is_encoding(m, receiver, Encoding::Utf8);
        match branch_facts::known(m, &utf8) {
            Some(true) => PureOp::UnicodeCase { upper: op == PureOp::Upcase },
            Some(false) => op,
            None => return Ok(Some(Step::Refine { value: utf8, nil_test: false })),
        }
    } else {
        op
    };
    // Keeping a known byte sequence lets subsequent conversions, including
    // symbol lookup, run entirely during analysis. A shared mutable receiver
    // must still take the in-place path below.
    let literal = m.expressions.borrow().literal_content(receiver);
    if let Some((mut bytes, mode)) = literal.filter(|(bytes, _)| {
        bytes.is_ascii() && (!mutating || !string_mutability::shared(m, receiver))
    }) {
        let original = mutating.then(|| bytes.clone());
        if case {
            map_ascii_case(&op, &mut bytes).expect("known ASCII case conversion");
        } else {
            // Ruby treats NUL as padding only on the right.
            let space = |b: &u8| matches!(*b, b'\t'..=b'\r' | b' ');
            if op != PureOp::LStrip {
                while bytes.last().is_some_and(|b| *b == 0 || space(b)) {
                    bytes.pop();
                }
            }
            if op != PureOp::RStrip {
                let start = bytes.iter().take_while(|b| space(b)).count();
                bytes.drain(..start);
            }
        }
        if original.as_ref() == Some(&bytes) {
            return returning(m, Value::Nil, destination);
        }
        let mut arena = m.expressions.borrow_mut();
        let copy = arena.fresh_copy(Value::Bytes(bytes.into()));
        let result = if mode == Encoding::Utf8 { copy } else { arena.encoded(copy, mode, Types::BYTES) };
        drop(arena);
        if mutating {
            m.replace_string_alias(receiver, result.clone())?;
        }
        return returning(m, result, destination);
    }
    if !mutating {
        // ASCII case mapping preserves the runtime tag. Its output bytes
        // are known even when the tag belongs to a borrowed String.
        let text = if case { crate::request_environment::known_ascii(m, receiver) } else { None };
        let mut arena = m.expressions.borrow_mut();
        let result = arena.apply(op.clone(), vec![receiver.clone()], Types::BYTES);
        drop(arena);
        if let Some(mut bytes) = text {
            map_ascii_case(&op, std::rc::Rc::make_mut(&mut bytes).as_mut_slice()).expect("known ASCII case conversion");
            crate::request_environment::assume_text(m, &result, bytes);
        }
        return returning(m, result, destination);
    }
    let shared = string_mutability::shared(m, receiver);
    // An in-place operation compares its candidate with the original bytes
    // before committing the write. Keep the expression stable across refinement.
    let mut operands = vec![receiver.clone()];
    if matches!(op, PureOp::Strip | PureOp::RStrip) {
        // mruby's bang methods slice bytes. The copying methods use a character count.
        operands.push(Value::Bool(true));
    }
    let result = m.expressions.borrow_mut().intern(
        Expr::Apply { op, args: operands }, Types::BYTES,
    );
    let discarded = m.stack.last().is_some_and(|frame| {
        m.register_liveness(frame).is_some_and(|live| {
            live.after.get(frame.pc).is_some_and(|mask| !mask.bit(destination as u64))
        })
    });
    if discarded && !shared {
        m.replace_string_alias(receiver, result)?;
        return returning(m, Value::Nil, destination);
    }
    let same = m.expressions.borrow_mut().apply(
        PureOp::Equal, vec![receiver.clone(), result.clone()], Types::BOOL,
    );
    match branch_facts::known(m, &same) {
        Some(true) => returning(m, Value::Nil, destination),
        Some(false) if shared => {
            // Trimming retains the runtime tag. Case conversion retains it
            // through the ASCII path, or produces UTF-8 from checked UTF-8.
            let action = string_replace::write_shared_contents(m, receiver, &result)?;
            let returned = if discarded { Value::Nil } else { receiver.clone() };
            string_replace::finish(m, returned, Some(action), destination)
        }
        Some(false) => {
            m.replace_string_alias(receiver, result.clone())?;
            returning(m, result, destination)
        }
        None => Ok(Some(Step::Refine { value: same, nil_test: false })),
    }
}

fn count_literal_byte(
    m: &mut Machine, receiver: &Value, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let [pattern] = args else { return Ok(None) };
    if expr::types(receiver) != Some(Types::BYTES) || expr::types(pattern) != Some(Types::BYTES) {
        return Ok(None);
    }
    let bytes = crate::request_environment::text_bytes(m, pattern).or_else(|| {
        m.expressions.borrow().literal_bytes(pattern).map(std::rc::Rc::new)
    });
    let Some(bytes) = bytes else { return Ok(None) };
    let [needle] = bytes.as_slice() else { return Ok(None) };
    // A single ASCII character is a one-element set in every supported encoding.
    if !needle.is_ascii() {
        return Ok(None);
    }
    let mut proof = m.clone();
    for (owner, name, implicit) in [
        ("String", "count", implicit),
        ("String", "each_codepoint", false),
        ("String", "__core_ruby_string_sets", true),
        ("String", "__core_ruby_string_compatible", true),
        ("String", "__core_ruby_string_set", true),
        ("String", "__core_ruby_string_selected", true),
        ("String", "__to_str", false),
        ("String", "bytesize", false),
        ("String", "encoding", false),
        ("String", "empty?", false),
        ("String", "ascii_only?", false),
        ("String", "__core_string_length", true),
        ("String", "__core_string_decode", false),
        ("String", "__core_string_byte", false),
        ("String", "__core_string_codepoint", true),
        ("String", "__core_block_given", true),
        ("Encoding", "==", false),
        ("Array", "each", false),
        ("Array", "empty?", false),
        ("Array", "[]", false),
        ("Array", "index", false),
        ("Array", "<<", false),
        ("Array", "__core_block_given", true),
        ("Array", "__core_array_length", true),
        ("Array", "__core_array_get", true),
        ("Integer", "+", false),
        ("Integer", "<", false),
        ("Integer", "<=", false),
        ("Integer", ">", false),
        ("Integer", "==", false),
        ("NilClass", "__core_nil", false),
        ("Integer", "__core_nil", false),
        ("TrueClass", "!", false),
        ("FalseClass", "!", false),
        ("TrueClass", "==", false),
        ("FalseClass", "==", false),
    ] {
        if verify(&mut proof, owner, name, implicit).is_err() {
            return Ok(None);
        }
    }
    *m = proof;
    if !branch_facts::valid_content(m, &m.expressions.borrow(), receiver) {
        let test = m.expressions.borrow_mut().apply(
            PureOp::ValidEncoding, vec![receiver.clone()], Types::BOOL,
        );
        match branch_facts::known(m, &test) {
            Some(true) => {}
            Some(false) => return Err(Failure::Ruby(Value::error_with_message(
                "ArgumentError", Value::text("invalid byte sequence"),
            ))),
            None => return Ok(Some(Step::Refine { value: test, nil_test: false })),
        }
    }
    let value = m.expressions.borrow_mut().apply(
        PureOp::CountByte(*needle), vec![receiver.clone()], Types::INT,
    );
    returning(m, value, destination)
}

fn successor(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    if expr::types(receiver) != Some(Types::BYTES) { return Ok(None); }
    verify(m, "String", name, implicit)?;
    if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
    let literal = m.expressions.borrow().literal_content(receiver);
    let mutating = name.ends_with('!');
    if mutating {
        verify(m, "String", "succ", false)?;
        verify(m, "String", "__core_string_replace", true)?;
        string_mutability::check_for_content_change(m, receiver)?;
    }
    let value = if let Some((mut bytes, encoding)) = literal {
        advance(&mut bytes, encoding);
        let mut arena = m.expressions.borrow_mut();
        let copy = arena.fresh_copy(Value::Bytes(bytes.into()));
        arena.encoded(copy, encoding, Types::BYTES)
    } else {
        m.expressions.borrow_mut().apply(PureOp::StringSuccessor, vec![receiver.clone()], Types::BYTES)
    };
    if mutating {
        let (value, effect) = string_replace::apply(m, receiver, &value)?;
        return string_replace::finish(m, value, effect, destination);
    }
    returning(m, value, destination)
}

// The compiler and Wasm use the same sorted runs. A character increments
// inside a run. Its last character has a possibly non-adjacent successor
// and an optional carry character. All replacements preserve encoded width.
fn successor_rows() -> &'static [[i32; 4]] {
    #[derive(serde::Deserialize)]
    struct Successors {
        ranges: Vec<[i32; 2]>,
        special: Vec<[i32; 3]>,
    }
    static ROWS: std::sync::OnceLock<Vec<[i32; 4]>> = std::sync::OnceLock::new();
    ROWS.get_or_init(|| {
        let table: Successors = serde_json::from_str(include_str!(
            "../compiler/ruby/chiburu/lib/string_succ_tables.json"
        )).expect("String successor data");
        let mut rows = Vec::new();
        let mut special = table.special.into_iter().peekable();
        for [mut low, high] in table.ranges {
            while let Some([end, next, prefix]) = special.next_if(|row| row[0] <= high) {
                assert!(low <= end);
                rows.push([low, end, next, prefix]);
                low = end + 1;
            }
            if low <= high { rows.push([low, high, high + 1, -1]); }
        }
        assert!(special.next().is_none());
        rows
    })
}

pub(crate) fn successor_table() -> Vec<u8> {
    let rows = successor_rows();
    (rows.len() as u32).to_le_bytes().into_iter()
        .chain(rows.iter().flatten().flat_map(|code| code.to_le_bytes())).collect()
}

pub(crate) fn successor_info(code: i64, mode: Encoding) -> (bool, i64, Option<i64>) {
    if mode == Encoding::Utf8 || code < 128 {
        let rows = successor_rows();
        let i = rows.partition_point(|row| i64::from(row[1]) < code);
        if let Some(&[lo, hi, next, carry]) = rows.get(i) {
            if code == i64::from(hi) {
                return (true, i64::from(next), (carry >= 0).then_some(i64::from(carry)));
            }
            if code >= i64::from(lo) { return (true, code + 1, None); }
        }
    }
    // Non-alphanumeric characters roll over within their encoded width.
    let (next, carry) = match (mode, code) {
        (Encoding::Binary, 255) => (0, Some(1)),
        (Encoding::Binary, _) => (code + 1, None),
        (_, 127) => (0, Some(1)),
        (_, 0x7ff) => (0x80, Some(1)),
        (_, 0xd7ff) => (0xe000, None),
        (_, 0xffff) => (0x800, Some(1)),
        (_, 0x10ffff) => (0x10000, Some(1)),
        _ => (code + 1, None),
    };
    (false, next, carry)
}

fn advance(bytes: &mut Vec<u8>, encoding: Encoding) {
    fn encoded(code: i64, encoding: Encoding, buffer: &mut [u8; 4]) -> &[u8] {
        if encoding == Encoding::Binary {
            buffer[0] = code as u8;
            return &buffer[..1];
        }
        char::from_u32(code as u32).expect("valid successor").encode_utf8(buffer).as_bytes()
    }
    if bytes.is_empty() { return; }
    let mut at = 0;
    let mut tokens = Vec::new();
    while at < bytes.len() {
        let (code, width) = crate::string_units::decode_strict(&bytes[at..], encoding);
        if code >= 0 { tokens.push((at, width as usize, code)); }
        at += width as usize;
    }
    let last = tokens.iter().rposition(|&(_, _, code)| successor_info(code, encoding).0);
    let mut carry = 1;
    let mut insert_at = 0;
    let mut buffer = [0; 4];
    for &(start, width, code) in tokens[..last.map_or(tokens.len(), |i| i + 1)].iter().rev() {
        let (alnum, next, prefix) = successor_info(code, encoding);
        if last.is_some() {
            if !alnum { continue; }
            // A separator permits carry within one series ("a-z" -> "b-a")
            // but separates numbers from letters ("9-z" -> "9-aa").
            if start + width < insert_at && (48..=57).contains(&code) != (carry == 49) { break; }
        }
        bytes.splice(start..start + width, encoded(next, encoding, &mut buffer).iter().copied());
        let Some(prefix) = prefix else { return; };
        carry = prefix;
        insert_at = start;
    }
    bytes.splice(insert_at..insert_at, encoded(carry, encoding, &mut buffer).iter().copied());
}

fn scrub(
    m: &mut Machine, receiver: &Value, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    if expr::types(receiver) != Some(Types::BYTES) { return Ok(None); }
    verify(m, "String", "scrub", implicit)?;
    let encoding = match crate::string_encoding::resolve_mode(m, receiver) {
        Ok(mode) => mode,
        Err(step) => return Ok(Some(step)),
    };
    let replacement = match args {
        [] | [Value::Nil] => Value::text(if encoding == Encoding::Ascii { "?" } else { "�" }),
        [value] if expr::types(value) == Some(Types::BYTES) => {
            // Leave coercion, incompatible encodings and errors to the Ruby body.
            if !branch_facts::ascii_content(m, value)
                && (m.expressions.borrow().encoding(value) != Some(encoding)
                    || !branch_facts::valid_content(m, &m.expressions.borrow(), value))
            { return Ok(None); }
            value.clone()
        }
        _ => return Ok(None),
    };
    let value = if encoding == Encoding::Binary || branch_facts::valid_content(m, &m.expressions.borrow(), receiver) {
        m.expressions.borrow_mut().fresh_copy(receiver.clone())
    } else {
        m.expressions.borrow_mut().apply(PureOp::StringScrub,
            vec![receiver.clone(), replacement], Types::BYTES)
    };
    returning(m, value, destination)
}

pub(crate) fn map_ascii_case(op: &PureOp, bytes: &mut [u8]) -> Option<()> {
    if !bytes.is_ascii() { return None; }
    match op {
        PureOp::Upcase | PureOp::UnicodeCase { upper: true } => bytes.make_ascii_uppercase(),
        PureOp::Downcase | PureOp::UnicodeCase { upper: false } => bytes.make_ascii_lowercase(),
        PureOp::CapitalizeAscii => {
            if let Some((first, rest)) = bytes.split_first_mut() {
                first.make_ascii_uppercase();
                rest.make_ascii_lowercase();
            }
        }
        PureOp::SwapcaseAscii => {
            for byte in bytes {
                if byte.is_ascii_alphabetic() { *byte ^= 32; }
            }
        }
        _ => return None,
    }
    Some(())
}

fn boundary(
    m: &mut Machine, receiver: &Value, name: &str, operation: &str, args: &[Value],
    implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    if expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    let mutating = name != operation;
    let reverse = operation == "reverse";
    verify(m, "String", name, implicit)?;
    if args.len() > usize::from(operation == "chomp") {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    }
    let separator = match (operation, args) {
        ("chomp", []) => Some(Value::text("\n")),
        ("chomp", [value]) if *value == Value::Nil => return Err(Failure::Ruby(
            Value::error_with_message("TypeError", Value::text("nil cannot be converted to String")),
        )),
        ("chomp", [value]) if expr::types(value) == Some(Types::BYTES) => Some(value.clone()),
        ("chomp", [_]) => return Err("String chomp separator requires a represented String".into()),
        _ => None,
    };
    if operation == "chomp" {
        verify(m, "String", "__to_str", true)?;
        for selector in ["__core_ruby_string_chomp", "end_with?", "empty?", "chop", "=="] {
            verify(m, "String", selector, true)?;
        }
    }
    let character_helpers: &[&str] = match operation {
        "reverse" => &["__core_string_length", "__core_string_char_slice", "__core_string_add"],
        "chop" => &["__core_string_length", "__core_string_char_slice", "__core_string_codepoint"],
        _ => &[],
    };
    for selector in character_helpers {
        verify(m, "String", selector, true)?;
    }
    if mutating {
        verify(m, "String", operation, true)?;
        for selector in ["__core_string_mutable", "__core_string_replace"] {
            verify(m, "String", selector, true)?;
        }
        // mruby returns short strings before checking frozen state for reverse!.
        if reverse && (crate::heap_strings::proves_frozen(m, receiver)
            || string_mutability::observe_frozen(m, receiver) != Value::Bool(false))
        {
            let short = m.expressions.borrow_mut().apply(
                PureOp::StringReverseShort, vec![receiver.clone()], Types::BOOL,
            );
            match branch_facts::known(m, &short) {
                Some(true) => return returning(m, receiver.clone(), destination),
                Some(false) => {}
                None => return Ok(Some(Step::Refine { value: short, nil_test: false })),
            }
        }
        string_mutability::check_for_content_change(m, receiver)?;
    }
    let (result, ordered) = if reverse {
        let result = m.expressions.borrow_mut().apply(
            PureOp::StringReverse, vec![receiver.clone()], Types::BYTES,
        );
        (result, false)
    } else {
        let mut arena = m.expressions.borrow_mut();
        let remaining = match separator {
            Some(separator) => arena.apply(
                PureOp::StringChompLength, vec![receiver.clone(), separator], Types::INT,
            ),
            None => arena.apply(PureOp::StringChopLength, vec![receiver.clone()], Types::INT),
        };
        if mutating {
            let length = arena.apply(PureOp::ByteSize, vec![receiver.clone()], Types::INT);
            let unchanged = arena.apply(PureOp::Equal, vec![remaining.clone(), length], Types::BOOL);
            drop(arena);
            match branch_facts::known(m, &unchanged) {
                Some(true) => return returning(m, Value::Nil, destination),
                Some(false) => {}
                None => return Ok(Some(Step::Refine { value: unchanged, nil_test: false })),
            }
            arena = m.expressions.borrow_mut();
        }
        // The byte count can read an aliased separator independently of the receiver.
        let ordered = !m.pure_array_callback
            && crate::predicate_values::reads_mutable_text(&arena, &remaining);
        let result = arena.apply(PureOp::Slice, vec![receiver.clone(), Value::int(0), remaining], Types::BYTES);
        (result, ordered)
    };
    if mutating && string_mutability::shared(m, receiver) {
        let action = string_replace::write_shared_contents(m, receiver, &result)?;
        return string_replace::finish(m, receiver.clone(), Some(action), destination);
    }
    let (result, action) = if ordered {
        let (saved, action) = crate::predicate_values::snapshot(m, result)?;
        (saved, Some(action))
    } else {
        (result, None)
    };
    if mutating {
        m.replace_string_alias(receiver, result.clone())?;
    }
    string_replace::finish(m, result, action, destination)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn successor_runs_preserve_width_for_in_place_wasm_edits() {
        let width = |n: i32| char::from_u32(n as u32).unwrap().len_utf8();
        let mut previous = -1;
        for &[lo, hi, next, carry] in successor_rows() {
            assert!(previous < lo && lo <= hi);
            assert_eq!(width(hi), width(next));
            if carry >= 0 { assert!(width(carry) <= 4); }
            previous = hi;
        }
    }

    #[test]
    fn successor_leaves_bad_bytes_in_place_and_propagates_carries() {
        for (input, expected) in [
            ("a-z", "b-a"), ("9-z", "9-aa"), ("a-9", "a-10"), ("zz99", "aaa00"),
            ("あ", "ぃ"), ("９", "１０"), ("Ρ", "Σ"), ("\u{d7ff}", "\u{e000}"),
        ] {
            let mut bytes = input.as_bytes().to_vec();
            advance(&mut bytes, Encoding::Utf8);
            assert_eq!(bytes, expected.as_bytes(), "{input}");
        }
        let mut broken = vec![b'a', 0xff];
        advance(&mut broken, Encoding::Utf8);
        assert_eq!(broken, [b'b', 0xff]);
        let mut binary = vec![0xff, 0xff];
        advance(&mut binary, Encoding::Binary);
        assert_eq!(binary, [1, 0, 0]);
    }
}
