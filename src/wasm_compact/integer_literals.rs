//! Replace repeated integer immediates with reads of private immutable constants.
use super::binary::{leb_size, Module, Result, Rewrite};
use super::sequence::{indexed, Sequence};
use serde_json::{json, Value};
use std::collections::BTreeMap;

pub(super) fn compact<'a>(m: &Module<'a>) -> Result<(Option<Module<'a>>, Value)> {
    let mut counts = BTreeMap::new();
    for body in &m.bodies {
        for op in &body.ops {
            if matches!(op.code, 0x41 | 0x42) && op.range.len() > 2 {
                *counts.entry(body.bytes_for(op)).or_insert(0usize) += 1;
            }
        }
    }
    let mut indices = BTreeMap::new();
    for (i, g) in m.initializers.iter().enumerate().skip(m.imported_globals) {
        let literal = &g[2..g.len() - 1];
        if g[1] == 0 && counts.contains_key(literal) && 1 + leb_size(i) < literal.len() {
            indices.entry(literal).or_insert(i);
        }
    }
    // A one-byte global index keeps the replacement to two bytes and bounds
    // the number of extra per-instance constants. Prefer the largest net saving.
    let mut candidates = Vec::new();
    for (&literal, &count) in &counts {
        if indices.contains_key(literal) {
            continue;
        }
        let saved = count * (literal.len() - 2);
        let declaration = literal.len() + 3; // type, mutability and end
        if saved > declaration {
            candidates.push((std::cmp::Reverse(saved - declaration), literal));
        }
    }
    candidates.sort_unstable();
    let mut added = Vec::new();
    let mut next = m.globals.len();
    for (_, literal) in candidates.into_iter().take(128usize.saturating_sub(next)) {
        let mut g = vec![if literal[0] == 0x41 { 0x7f } else { 0x7e }, 0];
        g.extend_from_slice(literal);
        g.push(11);
        added.push(g);
        indices.insert(literal, next);
        next += 1;
    }
    if indices.is_empty() {
        return Ok((None, json!({"added_globals":0,"reads":0})));
    }
    let mut rewrite = Rewrite::new(m);
    let mut reads = 0;
    for (f, body) in m.bodies.iter().enumerate() {
        for op in &body.ops {
            if !matches!(op.code, 0x41 | 0x42) {
                continue;
            }
            if let Some(&index) = indices.get(body.bytes_for(op)) {
                let mut get = Sequence::default();
                indexed(&mut get, 0x23, index);
                rewrite.edits[f].push((op.range.clone(), get));
                reads += 1;
            }
        }
    }
    let mut output = rewrite.apply(m)?;
    if !added.is_empty() {
        output.initializers.extend(added);
        output.update_globals();
    }
    Ok((
        Some(output),
        json!({"added_globals": next - m.globals.len(), "reads": reads}),
    ))
}
