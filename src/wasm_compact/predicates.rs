//! Share the load behind boxed equality predicates. Keep the original load
//! width and offset (even for dropped results) so traps are unchanged.
use super::{
    binary::{Module, Result, Rewrite},
    function_indices,
    sequence::{signed_constant, Sequence},
};
use serde_json::{json, Value};

pub(super) fn compact<'a>(m: &Module<'a>) -> Result<(Option<Module<'a>>, Value)> {
    let Some(pinned) = m.pinned_signatures()? else {
        return Ok((None, Value::Null));
    };
    let mut candidates = vec![None; m.ids.len()];
    for (i, body) in m.bodies.iter().enumerate() {
        let id = m.imports + i;
        if pinned[id] || !body.ops.iter().map(|op| op.code).eq([
            0x41, 0x41, // true and false representations
            0x20, 0x29, 0xa7, // local.get, i64.load, i32.wrap_i64
            0x41, 0x46, 0x1b, 0x0b, // constant, i32.eq, select, end
        ]) {
            continue;
        }
        candidates[id] = Some((body.ops[0].arg as u32, body.ops[1].arg as u32, body.ops[5].arg));
    }
    if candidates.iter().all(Option::is_none) {
        return Ok((None, Value::Null));
    }

    // Every direct use must discard the box or recover the predicate.
    // Collect edits by callee so one escaping result vetoes all its edits.
    let mut uses = vec![vec![]; m.ids.len()];
    for (i, body) in m.bodies.iter().enumerate() {
        for (j, op) in body.ops.iter().enumerate().filter(|(_, op)| op.code == 0x10) {
            let id = op.arg as usize;
            let Some((yes, no, value)) = candidates[id] else {
                continue;
            };
            match &body.ops[j + 1..] {
                [drop, ..] if drop.code == 0x1a => (),
                [limit, test, ..] if limit.code == 0x41 && no <= limit.arg as u32
                    && (limit.arg as u32) < yes && matches!(test.code, 0x4b | 0x4d) => {
                    let mut replacement = Sequence::default();
                    signed_constant(&mut replacement, 0x41, value);
                    // gt_u keeps equality and le_u negates it.
                    replacement.push(if test.code == 0x4b { 0x46 } else { 0x47 });
                    uses[id].push((i, (limit.range.start..test.range.end, replacement)));
                }
                _ => candidates[id] = None,
            }
        }
    }
    let mut rewrite = Rewrite::new(m);
    let mut count = 0;
    for (id, candidate) in candidates.iter().enumerate() {
        if candidate.is_none() {
            continue;
        }
        count += 1;
        let i = id - m.imports;
        let ops = &m.bodies[i].ops;
        rewrite.edits[i].push((ops[0].range.start..ops[2].range.start, Sequence::default()));
        rewrite.edits[i].push((ops[5].range.start..ops[8].range.start, Sequence::default()));
        for (caller, edit) in uses[id].drain(..) {
            rewrite.edits[caller].push(edit);
        }
    }
    if count == 0 {
        return Ok((None, Value::Null));
    }
    let next = rewrite.apply(m)?;
    let (merged, detail) = function_indices::compact(&next)?;
    Ok((Some(merged.unwrap_or(next)), json!({"predicates":count,"indices":detail})))
}
