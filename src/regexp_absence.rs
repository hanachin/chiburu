//! Prove absence only for immutable ASCII text and anchored ASCII literals.
use crate::{
    expr::{Encoding, Expressions},
    value::Value,
};

pub(crate) fn proved(
    arena: &Expressions,
    source: &Value,
    flags: &Value,
    subject: &Value,
    offset: &Value,
) -> bool {
    if flags.small() != Ok(0)
        || offset.small() != Ok(0)
        || [source, subject].into_iter().any(|value| {
            !matches!(
                arena.encoding(value),
                Some(Encoding::Utf8 | Encoding::Ascii)
            )
        })
    {
        return false;
    }
    let (Some(pattern), Some(text)) = (arena.literal_bytes(source), arena.literal_bytes(subject))
    else {
        return false;
    };
    if !pattern.is_ascii() || !text.is_ascii() {
        return false;
    }
    let (literal, line_start) = if let Some(literal) = pattern.strip_prefix(b"\\A") {
        (literal, false)
    } else if let Some(literal) = pattern.strip_prefix(b"^") {
        (literal, true)
    } else {
        return false;
    };
    !literal.is_empty()
        && literal
            .iter()
            .all(|byte| byte.is_ascii_alphanumeric() || b"/_-".contains(byte))
        && !text.starts_with(literal)
        && (!line_start
            || !text
                .windows(literal.len() + 1)
                .any(|slice| slice[0] == b'\n' && &slice[1..] == literal))
}
