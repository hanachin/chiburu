//! Character positions related to the exact String expression they came from.
use crate::{
    expr::{Encoding, Expr, Expressions, PureOp, StringEditSpan, Types},
    machine::Machine,
    value::Value,
};

fn same_source(left: &Value, right: &Value) -> bool {
    match (left, right) {
        (Value::Dynamic { id: left, .. }, Value::Dynamic { id: right, .. }) => left == right,
        _ => left == right,
    }
}

fn ascii_length(arena: &Expressions, value: &Value) -> Option<i128> {
    let bytes = arena.literal_bytes(value)?;
    bytes.is_ascii().then_some(bytes.len() as i128)
}

#[derive(Clone, Copy)]
struct Bounds {
    // minimum <= position <= characters(source) - end_margin
    minimum: i128,
    end_margin: i128,
}

fn relative(arena: &Expressions, source: &Value, position: &Value, depth: usize) -> Option<Bounds> {
    if depth == 0 {
        return None;
    }
    // An index narrowed to Integer has matched. A nullable index gives no bound.
    let Value::Dynamic {
        id,
        types: Types::INT,
    } = position else {
        return None;
    };
    match &arena.nodes[id.0 as usize] {
        Expr::Snapshot { value: Value::Dynamic { id, .. }, .. }
            if !arena.shared_string_retags || !arena.may_alias_retagged_string(source) =>
        {
            relative(arena, source, &Value::Dynamic { id: *id, types: Types::INT }, depth - 1)
        }
        Expr::StringIndex {
            value,
            needle,
            start,
            offset,
        } if same_source(value, source) => Some(Bounds {
            minimum: offset.as_ref()
                .map(|offset| arena.integer_interval(offset, 64).map_or(0, |(low, _)| low))
                .unwrap_or(i128::from(*start))
                .max(0),
            end_margin: ascii_length(arena, needle)?,
        }),
        Expr::Apply {
            op: op @ (PureOp::CharacterLength | PureOp::ByteSize),
            args,
        } if same_source(&args[0], source)
            && (*op == PureOp::CharacterLength || arena.encoding(source) == Some(Encoding::Binary)) =>
        {
            Some(Bounds {
                minimum: 0,
                end_margin: 0,
            })
        }
        Expr::Apply {
            op: op @ (PureOp::Add | PureOp::Subtract),
            args,
        } => {
            let [left, right] = args.as_slice() else {
                return None;
            };
            let offset = i128::from(right.small().ok()?);
            let offset = if *op == PureOp::Add { offset } else { -offset };
            let base = relative(arena, source, left, depth - 1)?;
            Some(Bounds {
                minimum: base.minimum + offset,
                end_margin: base.end_margin - offset,
            })
        }
        _ => None,
    }
}

// A successful splice retains the prefix preceding its start. For a
// binary result that prefix is at least as long in bytes as it was in
// characters, even for a character-indexed edit.
fn retained_prefix(arena: &Expressions, source: &Value) -> Option<i128> {
    let mut cursor = source;
    for _ in 0..16 {
        let Value::Dynamic { id, .. } = cursor else { return None };
        match &arena.nodes[id.0 as usize] {
            Expr::Copy { value } | Expr::Encoded { value, .. } | Expr::Snapshot { value, .. } =>
                cursor = value,
            Expr::StringSplice { span: StringEditSpan::Index { start, .. }, .. } =>
                return Some(i128::from(start.small().ok()?).max(0)),
            _ => return None,
        }
    }
    None
}

// A successful single-character read at n also proves that a slice
// starting at n+1 is present (possibly empty). The caller has already
// excluded mutable sources, and the proof follows the same expression.
fn present_character(arena: &Expressions, source: &Value, read: &Value) -> Option<i128> {
    let mut read = read;
    while let Value::Dynamic { id, .. } = read {
        match arena.nodes.get(id.0 as usize)? {
            Expr::Snapshot { value, .. } => read = value,
            Expr::Apply { op: PureOp::CharSlice, args } => {
                let [subject, index] = args.as_slice() else { return None };
                if !same_source(subject, source) { return None; }
                let index = i128::from(index.small().ok()?);
                return Some(if index < 0 { -index } else { index + 1 });
            }
            _ => return None,
        }
    }
    None
}

fn minimum_length(m: &Machine, arena: &Expressions, source: &Value) -> i128 {
    let literal = ascii_length(arena, source).unwrap_or(0);
    let binary = arena.encoding(source) == Some(Encoding::Binary)
        && !(arena.shared_string_retags && arena.may_alias_retagged_string(source));
    let prefix = if binary { retained_prefix(arena, source).unwrap_or(0) } else { 0 };
    m.state
        .assumptions
        .iter()
        .filter_map(|(test, outcome)| {
            let (Value::Dynamic { id, .. }, Value::Bool(truth)) = (test, outcome) else {
                return None;
            };
            let Expr::Apply { op, args } = &arena.nodes[id.0 as usize] else {
                return None;
            };
            match (op, args.as_slice(), truth) {
                (PureOp::StartsWith | PureOp::EndsWith | PureOp::Include, [value, literal], true)
                    if same_source(value, source) =>
                {
                    ascii_length(arena, literal)
                }
                (PureOp::Empty, [value], false) if same_source(value, source) => Some(1),
                (PureOp::IsNil, [read], false) | (PureOp::Truth, [read], true) =>
                    present_character(arena, source, read),
                (PureOp::Equal, [a, b], true) => {
                    let matched = |read, literal| {
                        let length = present_character(arena, source, read)?;
                        arena.literal_bytes(literal).map(|_| length)
                    };
                    matched(a, b).or_else(|| matched(b, a))
                }
                (_, [Value::Dynamic { id, .. }, limit], _) => {
                    let Expr::Apply { op: length, args } = &arena.nodes[id.0 as usize] else { return None };
                    if !(*length == PureOp::CharacterLength || binary && *length == PureOp::ByteSize)
                        || !same_source(&args[0], source) {
                        return None;
                    }
                    let limit = i128::from(limit.small().ok()?);
                    match (op, truth) {
                        (PureOp::Greater, true) | (PureOp::LessEqual, false) => Some(limit + 1),
                        (PureOp::GreaterEqual, true) | (PureOp::Less, false) => Some(limit),
                        _ => None,
                    }
                }
                _ => None,
            }
        })
        .max()
        .unwrap_or(0)
        .max(literal)
        .max(prefix)
}

pub(crate) fn slice_present(m: &Machine, source: &Value, args: &[Value]) -> bool {
    let (start, count, single_margin) = match args {
        [start] => (start, None, 1),
        [start, count] => (start, Some(count), 0),
        _ => return false,
    };
    let arena = m.expressions.borrow();
    if arena.mutable_string_content(source) {
        return false;
    }
    let count_bounds = count.and_then(|value| relative(&arena, source, value, 4));
    if let Some(count) = count {
        if !count_bounds.is_some_and(|bounds| bounds.minimum >= 0)
            && !arena.integer_interval(count, 64).is_some_and(|(low, _)| low >= 0)
        {
            return false;
        }
    }
    if let Some(bounds) = relative(&arena, source, start, 4) {
        return bounds.minimum >= 0 && bounds.end_margin >= single_margin;
    }
    let Ok(start) = start.small().map(i128::from) else {
        return false;
    };
    // A negative constant is adjusted by the String length.
    let required = if start < 0 { -start } else { start + single_margin };
    required == 0
        || count_bounds.is_some_and(|bounds| bounds.minimum + bounds.end_margin >= required)
        || minimum_length(m, &arena, source) >= required
}
