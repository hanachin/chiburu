//! Split at character boundaries while retaining Ruby's record separators.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    keywords: &[(Value, Value)],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if expr::types(receiver) != Some(Types::BYTES)
        || !(matches!(block, Value::Block { .. }) || name == "lines" && *block == Value::Nil)
    {
        return Ok(None);
    }
    let chomp = match keywords {
        [] => false,
        [(Value::Symbol(key), value)] if key.as_ref() == "chomp" => {
            let Some(chomp) = value.truth_known() else { return Ok(None) };
            chomp
        }
        _ => return Ok(None),
    };
    let separator = {
        let arena = m.expressions.borrow();
        // The canonical iterator can evaluate literal inputs at build time.
        if arena.literal_content(receiver).is_some() {
            return Ok(None);
        }
        match args {
            [] => Value::text("\n"),
            [value] => {
                let Some((bytes, mode)) = arena.literal_content(value) else { return Ok(None) };
                if !bytes.is_ascii() && !(mode == Encoding::Utf8
                    && arena.encoding(receiver) == Some(mode)
                    && std::str::from_utf8(&bytes).is_ok())
                {
                    return Ok(None);
                }
                Value::Bytes(bytes.into())
            }
            _ => return Ok(None),
        }
    };
    verify(m, "String", name, implicit)?;
    if name == "lines" {
        verify(m, "String", "each_line", true)?;
        if *block == Value::Nil {
            verify(m, "Array", "__core_array_push", false)?;
        }
    }
    for selector in ["__core_block_given", "__to_str", "empty?", "index", "length",
                     "__core_string_length", "__core_string_char_slice"] {
        verify(m, "String", selector, selector.starts_with("__") || selector == "index")?;
    }
    if chomp {
        for selector in ["__core_ruby_string_chomp", "end_with?", "empty?", "chop", "=="] {
            verify(m, "String", selector, selector.starts_with("__"))?;
        }
    }
    for selector in ["<", "+", "-"] {
        verify(m, "Integer", selector, false)?;
    }
    let parts = m.expressions.borrow_mut().apply(
        PureOp::StringLines { chomp }, vec![receiver.clone(), separator], Types::ARRAY,
    );
    if *block == Value::Nil {
        return returning(m, parts, destination);
    }
    let method = if name == "lines" { "String#lines" } else { "String#each_line" };
    crate::host_each::analyze_string_parts(m, method, parts, block, receiver.clone(), destination).map(Some)
}
