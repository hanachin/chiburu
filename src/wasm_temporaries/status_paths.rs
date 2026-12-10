//! Paths reaching a result without assigning it, refined by status tests.
use super::{Control, I, Index};
use std::collections::HashSet;

pub(super) fn initialized(
    ops: &[I<'_>], edges: &Control, status_local: &str,
    unwritten_returns: Option<(usize, &[i32])>, assignment: impl Fn(usize) -> Option<bool>,
) -> bool {
    if ops.iter().any(|op| matches!(op, I::local_set(Index::Num(..)) | I::local_tee(Index::Num(..)))) {
        return false;
    }
    let predecessors = edges.predecessors();
    let straight = |pos: usize| pos > 0 && predecessors.targets(pos).eq(std::iter::once(pos - 1));
    let compared = |pos: usize| {
        if !straight(pos) || !straight(pos - 1) {
            return None;
        }
        match &ops[pos - 2..pos] {
            [I::local_get(Index::Id(id)), I::i32_eqz] if id.name() == status_local => Some(0),
            [I::i32_const(value), I::i32_eq] if straight(pos - 2)
                && matches!(&ops[pos - 3], I::local_get(Index::Id(id)) if id.name() == status_local) => Some(*value),
            _ => None,
        }
    };
    let mut seen = HashSet::new();
    let mut pending = vec![(0, None)];
    while let Some((pos, mut status)) = pending.pop() {
        if pos == ops.len() || !seen.insert((pos, status)) {
            continue;
        }
        if seen.len() > ops.len().saturating_mul(16) {
            return false;
        }
        match assignment(pos) {
            Some(true) => continue,
            Some(false) => return false,
            None => (),
        }
        match &ops[pos] {
            I::local_set(Index::Id(id)) | I::local_tee(Index::Id(id)) if id.name() == status_local => {
                if let Some((_, statuses)) = unwritten_returns.filter(|&(site, _)| site == pos) {
                    if !straight(pos) {
                        return false;
                    }
                    for next in edges.targets(pos) {
                        pending.extend(statuses.iter().map(|&value| (next, Some(value))));
                    }
                    continue;
                }
                status = match straight(pos).then(|| &ops[pos - 1]) {
                    Some(I::i32_const(value)) => Some(*value),
                    _ => None,
                };
            }
            I::if_(_) | I::br_if(_) => {
                if let Some(value) = compared(pos) {
                    let mut successors = edges.targets(pos);
                    let yes = successors.next().expect("conditional true edge");
                    let no = successors.next().expect("conditional false edge");
                    if status.is_none_or(|known| known == value) {
                        pending.push((yes, Some(value)));
                    }
                    if status != Some(value) {
                        pending.push((no, status));
                    }
                    continue;
                }
            }
            _ => (),
        }
        pending.extend(edges.targets(pos).map(|next| (next, status)));
    }
    true
}
