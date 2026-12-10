//! Wire the legacy String web operations to the Rust analyzer and String heap.
use crate::{
    arrays::returning,
    branch_facts,
    builtins::Failure,
    dynamic::verify,
    expr::{self, PureOp, Types},
    machine::{Machine, Step},
    string_mutability, string_replace,
    value::Value,
};

pub(crate) fn delete_edge(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let suffix = match name {
        "delete_prefix" | "delete_prefix!" => false,
        "delete_suffix" | "delete_suffix!" => true,
        _ => return Ok(None),
    };
    if expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    verify(m, "String", name, implicit)?;
    let mutating = name.ends_with('!');
    if mutating {
        for helper in ["__core_string_mutable", "__core_string_replace"] {
            verify(m, "String", helper, true)?;
        }
        string_mutability::check_for_content_change(m, receiver)?;
    }
    let [pattern] = args else {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    };
    if expr::types(pattern) != Some(Types::BYTES) {
        return Ok(None);
    }
    if mutating {
        verify(m, "String", name.trim_end_matches('!'), true)?;
    }
    for selector in [
        if suffix { "end_with?" } else { "start_with?" },
        "__core_string_char_slice", "__core_string_length",
    ] {
        verify(m, "String", selector, true)?;
    }
    for selector in ["__to_str", "length", "=="] {
        verify(m, "String", selector, false)?;
    }
    for selector in ["dup", "initialize_dup", "initialize_copy"] {
        verify(m, "String", selector, true)?;
    }

    let literal = {
        let arena = m.expressions.borrow();
        arena.literal_content(receiver).zip(arena.literal_content(pattern))
    };
    let mut arena = m.expressions.borrow_mut();
    let (result, literal_unchanged) = match literal {
        Some(((mut bytes, encoding), (pattern, mode)))
            if bytes.is_ascii() && pattern.is_ascii()
                || encoding == crate::expr::Encoding::Binary && mode == encoding =>
        {
            let length = bytes.len();
            if suffix && bytes.ends_with(&pattern) {
                bytes.truncate(length - pattern.len());
            } else if !suffix && bytes.starts_with(&pattern) {
                bytes.drain(..pattern.len());
            }
            let unchanged = length == bytes.len();
            let result = arena.fresh_copy(Value::Bytes(bytes.into()));
            (arena.encoded(result, encoding, Types::BYTES), Some(unchanged))
        }
        _ if mutating => (arena.intern(
            expr::Expr::Apply {
                op: PureOp::StringDeleteEdge { suffix },
                args: vec![receiver.clone(), pattern.clone()],
            },
            Types::BYTES,
        ), None),
        _ => (arena.apply(
            PureOp::StringDeleteEdge { suffix },
            vec![receiver.clone(), pattern.clone()],
            Types::BYTES,
        ), None),
    };
    drop(arena);
    if !mutating {
        return returning(m, result, destination);
    }

    let unchanged = literal_unchanged.map_or_else(|| m.expressions.borrow_mut().apply(
        PureOp::Equal, vec![receiver.clone(), result.clone()], Types::BOOL,
    ), Value::Bool);
    match branch_facts::known(m, &unchanged) {
        Some(true) => returning(m, Value::Nil, destination),
        Some(false) if string_mutability::shared(m, receiver) => {
            let action = string_replace::write_shared_contents(m, receiver, &result)?;
            string_replace::finish(m, receiver.clone(), Some(action), destination)
        }
        Some(false) => {
            m.replace_string_alias(receiver, result.clone())?;
            returning(m, result, destination)
        }
        None => Ok(Some(Step::Refine { value: unchanged, nil_test: false })),
    }
}
