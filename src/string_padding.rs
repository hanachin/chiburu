//! Source-known widths and one-byte ASCII padding for String#ljust and #rjust.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, PureOp, Types},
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
    let [width, padding @ ..] = args else {
        return Ok(None);
    };
    let Ok(width @ 0..=256) = width.small() else {
        return Ok(None);
    };
    if expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    let pad = {
        let arena = m.expressions.borrow();
        if arena.encoding(receiver).is_none() {
            return Ok(None);
        }
        match padding {
            [] => b' ',
            [text] => match arena.literal_bytes(text).as_deref() {
                Some([byte]) if byte.is_ascii() => *byte,
                _ => return Ok(None),
            },
            _ => return Ok(None),
        }
    };
    verify_padding(m, name, implicit)?;
    let value = m.expressions.borrow_mut().apply(
        PureOp::Pad {
            width: width as u16,
            pad,
            right: name == "ljust",
        },
        vec![receiver.clone()],
        Types::BYTES,
    );
    crate::arrays::returning(m, value, destination)
}

pub(crate) fn verify_padding(m: &mut Machine, name: &str, implicit: bool) -> Result<(), Failure> {
    verify(m, "String", name, implicit)?;
    for selector in [
        "__core_ruby_string_pad",
        "__core_string_length",
        "__core_string_char_slice",
        "__to_str",
        "empty?",
        "dup",
        "initialize_dup",
        "initialize_copy",
        "replace",
        "+",
        "*",
        "length",
    ] {
        verify(
            m,
            "String",
            selector,
            selector.starts_with("__") || selector.starts_with("initialize_"),
        )?;
    }
    for selector in ["__to_int", "<=", "-", "+", "/"] {
        verify(m, "Integer", selector, selector == "__to_int")?;
    }
    Ok(())
}
