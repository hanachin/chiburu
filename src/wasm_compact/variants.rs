//! Share residual functions whose bodies differ only in typed calls or integer literals.
use super::binary::{self, Body, Module, Result, Rewrite};
use super::sequence::{indexed, signed_constant, Sequence};
use indexmap::IndexMap;
use serde_json::{json, Value};

// Preserve block types, local declarations, global indices and every
// non-varying operand. A call is interchangeable only with the same type.
fn shape(m: &Module<'_>, f: usize, body: &Body<'_>) -> Vec<u8> {
    let mut key = Vec::new();
    binary::push_leb(&mut key, m.ids[f + m.imports]);
    key.extend(&body.bytes[..body.ops[0].range.start]);
    for op in &body.ops {
        match op.code {
            0x10 => binary::indexed(&mut key, 0x10, m.ids[op.arg as usize]),
            0x41 | 0x42 => key.push(op.code),
            _ => key.extend(body.bytes_for(op)),
        }
    }
    key
}

fn variant(m: &Module<'_>, group: &[usize]) -> Option<Sequence> {
    let b = &m.bodies[group[0]];
    let mut code = Sequence::declarations(&b.locals[b.arity..]);
    // The new last parameter selects the original body. It is private and
    // immutable. Only non-parameter locals move up by one.
    let mut changes = 0;
    for (i, op) in b.ops.iter().enumerate() {
        if let Some(s) = op.local().filter(|&s| s >= b.arity) {
            indexed(&mut code, op.code, s + 1);
        } else if matches!(op.code, 0x10 | 0x41 | 0x42) && group[1..].iter().any(|&f| m.bodies[f].ops[i].arg != op.arg)
        {
            changes += 1;
            // Keep hot, densely differing code specialized.
            if changes * 32 > b.ops.len() {
                return None;
            }
            // A typed if carries the original call operands into exactly
            // one arm. Selecting between already evaluated calls would
            // duplicate effects, traps and possibly suspensions.
            let ty = match op.code {
                0x10 => m.ids[op.arg as usize] as i64,
                0x41 => -1,
                _ => -2,
            };
            for (row, &f) in group.iter().enumerate().skip(1).rev() {
                indexed(&mut code, 0x20, b.arity);
                if row != 1 {
                    signed_constant(&mut code, 0x41, row as i64);
                    code.push(0x46);
                }
                signed_constant(&mut code, 0x04, ty);
                let item = &m.bodies[f];
                code.copy(&item.ops[i], item.bytes_for(&item.ops[i]));
                code.push(5);
            }
            code.copy(op, b.bytes_for(op));
            for _ in 1..group.len() {
                code.push(11);
            }
        } else {
            code.copy(op, b.bytes_for(op));
        }
    }
    (changes != 0).then_some(code)
}

pub(super) fn compact<'a>(m: &Module<'a>) -> Result<(Option<Module<'a>>, Value)> {
    // Leave room for the selector and the two optional GC context
    // parameters within the engine limit of 1000.
    let mut groups = IndexMap::<_, Vec<usize>>::new();
    for (f, b) in m.bodies.iter().enumerate() {
        if b.bytes.len() >= 96 && b.arity < 998 {
            groups.entry(shape(m, f, b)).or_default().push(f);
        }
    }
    let mut rw = Rewrite::new(m);
    let mut members = 0;
    let mut aliases = vec![None; m.ids.len()];
    // Bound the depth of each selector independently of the input size.
    for group in groups.values().filter(|g| (2..=8).contains(&g.len())) {
        let Some(code) = variant(m, group) else { continue };
        let f = m.imports + group[0];
        let mut ty = m.signature(f).clone();
        let id = m.imports + rw.ids.len();
        let mut wrappers = vec![];
        for row in 0..group.len() {
            let mut wrapper = Sequence::declarations(&[]);
            for a in 0..ty.0.len() {
                indexed(&mut wrapper, 0x20, a);
            }
            signed_constant(&mut wrapper, 0x41, row as i64);
            indexed(&mut wrapper, 0x10, id);
            wrapper.push(0x0b);
            wrappers.push(wrapper);
        }
        let old = group.iter().map(|&f| m.bodies[f].bytes.len()).sum::<usize>();
        let new = code.len() + wrappers.iter().map(Sequence::len).sum::<usize>() + ty.0.len() + ty.1.len() + 12;
        if new >= old {
            continue;
        }
        ty.0.push(0x7f);
        rw.push_helper(ty, code);
        members += group.len();
        for (row, (&f, wrapper)) in group.iter().zip(wrappers).enumerate() {
            aliases[m.imports + f] = Some((row, id));
            rw.edits[f].push((0..m.bodies[f].bytes.len(), wrapper));
        }
    }
    let n = rw.helpers.len();
    let out = if n == 0 {
        None
    } else {
        // Keep original entry points for exports, table slots and ref.func.
        // Direct calls can supply the selector without a forwarding call.
        let m = rw.apply(m)?;
        let mut direct = Rewrite::new(&m);
        for (f, b) in m.bodies.iter().enumerate() {
            for op in b.ops.iter().filter(|op| op.code == 0x10) {
                let Some(&Some((row, id))) = aliases.get(op.arg as usize) else {
                    continue;
                };
                let mut seq = Sequence::default();
                signed_constant(&mut seq, 0x41, row as i64);
                indexed(&mut seq, 0x10, id);
                direct.edits[f].push((op.range.clone(), seq));
            }
        }
        let m = direct.apply(&m)?;
        super::function_indices::compact(&m)?.0
    };
    Ok((out, json!({"groups":n,"members":members})))
}
