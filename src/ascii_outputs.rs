//! Prove the content of String results independently of their encoding tag.
use crate::{
    expr::{self, Encoding, Expr, Expressions, PureOp, Types},
    ids::ExprId,
    value::Value,
};
use std::collections::HashSet;

pub(crate) fn proven(
    arena: &Expressions,
    value: &Value,
    mut assumed: impl FnMut(ExprId) -> bool,
) -> bool {
    if let Value::Bytes(bytes) = value {
        return bytes.is_ascii();
    }
    let mut pending = vec![(value, true)];
    let mut seen = HashSet::new();
    while let Some((value, use_assumptions)) = pending.pop() {
        if arena.mutable_string_content(value) {
            let Value::Dynamic { id, .. } = value else { return false };
            if !use_assumptions || !assumed(*id) {
                return false;
            }
            continue;
        }
        let id = match value {
            Value::Bytes(bytes) if bytes.is_ascii() => continue,
            Value::Dynamic { id, .. } => *id,
            _ => return false,
        };
        if !seen.insert((id, use_assumptions)) || (use_assumptions && assumed(id)) {
            continue;
        }
        match &arena.nodes[id.0 as usize] {
            Expr::ClassName { display, .. } if display.is_ascii() => {}
            Expr::CalendarTime { .. }
            | Expr::DiagnosticText { byte_escapes: true, .. }
            | Expr::Parameter { encoding: Some(Encoding::Ascii), valid: true, .. }
            | Expr::Apply { op: PureOp::JoinEncodingError, .. } => {}
            Expr::DiagnosticText { value, byte_escapes: false, .. } =>
                pending.push((value, use_assumptions)),
            // A captured copy can retain the proof at its creation site.
            // The mutable-content check above still guards escaped aliases.
            Expr::Snapshot { ascii: true, .. } => {}
            // Path facts about a live heap read cannot refine its old snapshot.
            Expr::Snapshot { value, .. } => pending.push((value, false)),
            // A group can consume only ASCII even when the rest of the
            // match spans arbitrary bytes. The mask belongs to this subject.
            Expr::MatchCapture { .. } if crate::regexp_capture_bytes::possible(arena, value)
                .is_some_and(|mask| mask[16..].iter().all(|bits| *bits == 0)) => {}
            Expr::Copy { value }
            | Expr::Encoded { value, .. }
            | Expr::StringRange { value, .. }
            | Expr::MatchCapture { subject: value, .. }
            | Expr::TranslateAscii { value, unicode: false, .. } => pending.push((value, use_assumptions)),
            Expr::AsciiStringOp { value, to: Some(to), .. } if to.is_ascii() => {
                pending.push((value, use_assumptions));
            }
            Expr::Substitute { value, replacement, .. }
            | Expr::FirstSubstitute { value, replacement, .. } => {
                pending.extend([(value, use_assumptions), (replacement, use_assumptions)]);
            }
            Expr::Select { yes, no, .. } => pending.extend([(yes, use_assumptions), (no, use_assumptions)]),
            Expr::Apply { op: PureOp::Concat, args } => pending.extend(args.iter().map(|arg| (arg, use_assumptions))),
            Expr::Apply {
                op: PureOp::Slice | PureOp::CharSlice | PureOp::ByteSliceOne | PureOp::StringRepeat | PureOp::Strip | PureOp::LStrip | PureOp::RStrip
                    | PureOp::Upcase | PureOp::Downcase | PureOp::Reverse
                    | PureOp::CapitalizeAscii | PureOp::SwapcaseAscii,
                args,
            } => pending.push((&args[0], use_assumptions)),
            Expr::Apply { op: PureOp::Pad { pad, .. }, args } if pad.is_ascii() => {
                pending.push((&args[0], use_assumptions));
            }
            Expr::Apply { op: PureOp::ToString, args }
                if expr::types(&args[0]).is_some_and(|types| {
                    types.subset(Types::INT.union(Types::NIL).union(Types::BOOL))
                }) => {}
            Expr::Apply { op: PureOp::ToString, args }
                if expr::types(&args[0]) == Some(Types::BYTES) => pending.push((&args[0], use_assumptions)),
            Expr::Apply { op: PureOp::ArrayAt, args } => {
                let Some(value) = split_source(arena, &args[0]) else { return false };
                pending.push((value, use_assumptions));
            }
            _ => return false,
        }
    }
    true
}

fn split_source<'a>(arena: &'a Expressions, mut array: &'a Value) -> Option<&'a Value> {
    while let Value::Dynamic { id, .. } = array {
        match &arena.nodes[id.0 as usize] {
            Expr::Split { value, .. } => return Some(value),
            Expr::ArrayCopy { value } | Expr::SplitFields { value, .. }
            | Expr::Snapshot { value, .. } => array = value,
            _ => break,
        }
    }
    None
}
