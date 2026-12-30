//! Byte predicates shared by the fixed-width and whole-subject Regexp proofs.
use crate::regexp_syntax::{literal_escape, next, take};

pub(crate) type Mask = [u8; 32];

#[derive(Clone, Copy)]
pub(crate) enum Language {
    Fixed,
    Dfa,
    Text,
    TextRun,
    Scanner,
}

pub(crate) fn mask(accept: impl Fn(u8) -> bool) -> Mask {
    let mut result = [0; 32];
    for byte in 0..=u8::MAX {
        if accept(byte) {
            result[usize::from(byte / 8)] |= 1 << (byte % 8);
        }
    }
    result
}

pub(crate) fn contains(mask: &Mask, byte: u8) -> bool {
    mask[usize::from(byte / 8)] & (1 << (byte % 8)) != 0
}

fn literal(byte: u8) -> (Mask, Option<u8>) {
    let mut result = [0; 32];
    result[usize::from(byte / 8)] = 1 << (byte % 8);
    (result, Some(byte))
}

fn escape(source: &mut &[u8], in_class: bool, language: Language) -> Option<(Mask, Option<u8>)> {
    let code = next(source)?;
    if matches!(language, Language::Text | Language::TextRun)
        && code.is_ascii_alphanumeric()
        && !b"abefnrtv".contains(&code)
    {
        return None;
    }
    let byte = match code {
        b'x' if matches!(language, Language::Scanner) => {
            let mut result = char::from(next(source)?).to_digit(16)? as u8;
            if let Some(digit) = source.first().and_then(|&b| char::from(b).to_digit(16)) {
                result = result * 16 + digit as u8;
                next(source);
            }
            result
        }
        b's' | b'w' if matches!(language, Language::Scanner) => {
            return Some((mask(|b| if code == b's' { matches!(b, 9..=13 | 32) }
                else { b.is_ascii_alphanumeric() || b == b'_' }), None));
        }
        b'h' | b'H' | b'd' | b'D' if !in_class || matches!(language, Language::Dfa | Language::Scanner) => {
            let positive = code.is_ascii_lowercase();
            let hex = code.eq_ignore_ascii_case(&b'h');
            return Some((
                mask(|b| {
                    (if hex {
                        b.is_ascii_hexdigit()
                    } else {
                        b.is_ascii_digit()
                    }) == positive
                }),
                None,
            ));
        }
        _ => literal_escape(source, code, in_class)?,
    };
    Some(literal(byte))
}

fn class(source: &mut &[u8], language: Language, depth: u8) -> Option<Mask> {
    if depth >= 32 {
        return None;
    }
    let negate = take(source, b"^");
    if negate && !matches!(language, Language::Dfa | Language::TextRun | Language::Scanner) {
        return None;
    }
    let mut first = true;
    let mut result = [0; 32];
    while first || !take(source, b"]") {
        first = false;
        let (mut part, low) = class_atom(source, language, depth)?;
        if source.starts_with(b"-") && !source.starts_with(b"-]") {
            next(source);
            let low = low?;
            let high = class_atom(source, language, depth)?.1?;
            if high < low {
                return None;
            }
            part = mask(|b| (low..=high).contains(&b));
        }
        for (out, bits) in result.iter_mut().zip(part) {
            *out |= bits;
        }
    }
    Some(if negate { result.map(|b| !b) } else { result })
}

fn class_atom(source: &mut &[u8], language: Language, depth: u8) -> Option<(Mask, Option<u8>)> {
    if matches!(language, Language::Scanner) {
        // Scanner programs using these POSIX classes are restricted to
        // binary or proven ASCII input. Unicode letters use the text matcher.
        if take(source, b"[:alpha:]") { return Some((mask(|b| b.is_ascii_alphabetic()), None)); }
        if take(source, b"[:alnum:]") { return Some((mask(|b| b.is_ascii_alphanumeric()), None)); }
    }
    if source.starts_with(b"&&") || source.starts_with(b"[:") {
        return None;
    }
    match next(source)? {
        b'\\' => escape(source, true, language),
        b'[' => Some((class(source, language, depth + 1)?, None)),
        byte => Some(literal(byte)),
    }
}

pub(crate) fn atom(source: &mut &[u8], language: Language) -> Option<Mask> {
    match next(source)? {
        b'\\' => Some(escape(source, false, language)?.0),
        b'[' => class(source, language, 0),
        b'.' if matches!(language, Language::Dfa | Language::Scanner) => Some(mask(|b| b != b'\n')),
        byte if !br".^$*+?{}[]()|".contains(&byte) => Some(literal(byte).0),
        _ => None,
    }
}
