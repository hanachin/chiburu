//! Conservative byte sets for ASCII captures and single-byte exclusions.
use crate::{
    expr::{Expr, Expressions, PureOp},
    regexp_binary_atoms::{atom, Language, Mask},
    regexp_syntax::{capture_name, take, trivia},
    value::Value,
};
use std::collections::BTreeMap;

fn union(into: &mut Mask, from: Mask) {
    for (out, bits) in into.iter_mut().zip(from) {
        *out |= bits;
    }
}

fn ascii_atom(rest: &mut &[u8]) -> Option<Mask> {
    let bytes = atom(rest, Language::Dfa)?;
    bytes[16..].iter().all(|&byte| byte == 0).then_some(bytes)
}

fn consumed(rest: &mut &[u8], extended: bool, depth: u8) -> Option<Mask> {
    if depth >= 32 {
        return None;
    }
    let mut bytes = [0; 32];
    loop {
        trivia(rest, extended)?;
        if rest.is_empty() || rest.starts_with(b")") {
            return Some(bytes);
        }
        if take(rest, b"|") {
            continue;
        }
        let piece = if take(rest, b"(") {
            if take(rest, b"?") && !take(rest, b":") && !take(rest, b">") {
                if take(rest, b"<") {
                    capture_name(rest, b'>')?;
                } else if take(rest, b"'") {
                    capture_name(rest, b'\'')?;
                } else {
                    return None;
                }
            }
            let piece = consumed(rest, extended, depth + 1)?;
            if !take(rest, b")") {
                return None;
            }
            piece
        } else {
            ascii_atom(rest)?
        };
        union(&mut bytes, piece);
        // A quantifier does not add bytes to the atom it repeats.
        trivia(rest, extended)?;
        if take(rest, b"{") {
            let end = rest.iter().position(|&byte| byte == b'}')?;
            let mut limits = rest[..end].split(|&b| b == b',');
            let lower = limit(limits.next()?)?;
            let upper = if let Some(digits) = limits.next() { limit(digits)? } else { lower };
            if limits.next().is_some()
                || lower.is_none() && upper.is_none()
                || lower.zip(upper).is_some_and(|(lo, hi)| lo > hi)
            {
                return None;
            }
            *rest = &rest[end + 1..];
        }
        while rest.first().is_some_and(|byte| b"*+?".contains(byte)) {
            *rest = &rest[1..];
        }
    }
}

fn limit(digits: &[u8]) -> Option<Option<u32>> {
    if digits.is_empty() {
        return Some(None);
    }
    if !digits.iter().all(u8::is_ascii_digit) {
        return None;
    }
    Some(Some(std::str::from_utf8(digits).ok()?.parse().ok()?))
}

pub(crate) fn groups(
    source: &[u8], flags: i64, bodies: BTreeMap<i64, std::ops::Range<usize>>,
) -> Option<BTreeMap<i64, Mask>> {
    if flags & !38 != 0 || !source.is_ascii() {
        return None;
    }
    let result = bodies.into_iter().filter_map(|(index, range)| {
        let mut rest = &source[range];
        let bytes = consumed(&mut rest, flags & 2 != 0, 0)?;
        rest.is_empty().then_some((index, bytes))
    }).collect::<BTreeMap<_, _>>();
    (!result.is_empty()).then_some(result)
}

pub(crate) fn origin<'a>(arena: &'a Expressions, mut value: &'a Value) -> &'a Value {
    while let Value::Dynamic { id, .. } = value {
        match &arena.nodes[id.0 as usize] {
            Expr::Copy { value: inner } | Expr::Encoded { value: inner, .. } => value = inner,
            _ => break,
        }
    }
    value
}

pub(crate) fn possible(arena: &Expressions, value: &Value) -> Option<Mask> {
    let mut value = value;
    for _ in 0..128 {
        value = origin(arena, value);
        if let Value::Bytes(bytes) = value {
            if !bytes.is_ascii() {
                return None;
            }
            let mut result = [0; 32];
            for &b in bytes.iter() {
                result[usize::from(b / 8)] |= 1 << (b % 8);
            }
            return Some(result);
        }
        let Value::Dynamic { id, .. } = value else {
            return None;
        };
        match &arena.nodes[id.0 as usize] {
            Expr::StringRange { value: inner, .. } => value = inner,
            Expr::Apply { op: PureOp::Slice | PureOp::CharSlice, args } => value = args.first()?,
            Expr::MatchCapture { subject, spans: Value::Dynamic { id, .. }, indices, .. } => {
                let [index] = indices.as_slice() else {
                    return None;
                };
                let Expr::SpanPairs { capture_origin: Some(captured), .. } =
                    &arena.nodes[id.0 as usize]
                else {
                    return None;
                };
                let (original, groups) = captured.as_ref();
                return (origin(arena, subject) == origin(arena, original))
                    .then(|| groups.get(index).copied()).flatten();
            }
            _ => return None,
        }
    }
    None
}

fn excluded(mut rest: &[u8], flags: i64) -> Option<Mask> {
    if flags & !38 != 0 || !rest.is_ascii() || rest.len() > 4096 || !take(&mut rest, b"(?!") {
        return None;
    }
    let extended = flags & 2 != 0;
    let mut bytes = [0; 32];
    loop {
        trivia(&mut rest, extended)?;
        let mut first = None;
        let mut length = 0;
        while !rest.is_empty() && !matches!(rest[0], b'|' | b')') {
            let atom = ascii_atom(&mut rest)?;
            first.get_or_insert(atom);
            length += 1;
            trivia(&mut rest, extended)?;
        }
        if length == 1 {
            union(&mut bytes, first?);
        }
        if !take(&mut rest, b"|") {
            break;
        }
    }
    if !take(&mut rest, b")") {
        return None;
    }
    trivia(&mut rest, extended)?;
    if !take(&mut rest, b".") {
        return None;
    }
    trivia(&mut rest, extended)?;
    rest.is_empty().then_some(bytes)
}

fn initial_byte<'a>(arena: &'a Expressions, mut value: &'a Value) -> Option<u8> {
    for _ in 0..128 {
        if arena.mutable_string_content(value) {
            return None;
        }
        match value {
            Value::Bytes(bytes) => return bytes.first().copied(),
            Value::Dynamic { id, .. } => match &arena.nodes[id.0 as usize] {
                Expr::Copy { value: inner } | Expr::Encoded { value: inner, .. }
                | Expr::Snapshot { value: inner, .. } => value = inner,
                Expr::Apply { op: PureOp::Concat, args } => value = args.first()?,
                _ => return None,
            },
            _ => return None,
        }
    }
    None
}

pub(crate) fn impossible(arena: &Expressions, source: &Value, flags: &Value, subject: &Value) -> bool {
    let Some((source, flags)) = arena.literal_bytes(source).zip(flags.small().ok()) else {
        return false;
    };
    if source.starts_with(br"\A") {
        return initial_byte(arena, subject)
            .is_some_and(|byte| crate::regexp_binary_dfa::rejects_initial(&source, flags, byte));
    }
    let Some(excluded) = excluded(&source, flags) else { return false };
    possible(arena, subject)
        .is_some_and(|possible| possible.into_iter().zip(excluded).all(|(a, b)| a & !b == 0))
}
