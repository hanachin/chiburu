//! Share exits with the same payload on a typed Wasm block.
use super::binary::{Body, Module, Result, Rewrite};
use super::sequence::{signed_constant, Sequence};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

fn arity(m: &Module<'_>, ty: i64) -> (usize, usize) {
    match ty {
        -64 => (0, 0),
        ..0 => (0, 1),
        _ => {
            let (p, r) = &m.types[ty as usize];
            (p.len(), r.len())
        }
    }
}

// Recognize constants both in-line and after outlining.
fn payload<'a>(m: &'a Module<'_>, b: &'a Body<'_>, end: usize, n: usize) -> Option<(usize, &'a [u8])> {
    let (source, last, start) = if let Some(op) = b.ops[..end].last().filter(|op| op.code == 0x10) {
        let f = (op.arg as usize).checked_sub(m.imports)?;
        let target = &m.bodies[f];
        if target.arity != 0 || target.ops.len() != n + 1 {
            return None;
        }
        (target.as_ref(), n, end - 1)
    } else {
        (b, end, end.checked_sub(n)?)
    };
    let ops = &source.ops[last - n..last];
    if !ops.iter().all(|op| op.constant_type().is_some()) {
        return None;
    }
    Some((start, &source.bytes[ops[0].range.start..ops[n - 1].range.end]))
}

#[derive(Default)]
struct Landing<'a> {
    end: usize,
    groups: HashMap<&'a [u8], Vec<(usize, usize)>>,
}

// Redirect branches carrying the same constants to an inner, empty label.
// Other exits still target the original block. Normal fallthrough bypasses
// the constant producer with the values on the stack.
fn sink(m: &Module<'_>, b: &Body<'_>, results: usize) -> Option<(Sequence, usize)> {
    let mut labels = vec![];
    let mut candidates = HashMap::<usize, Landing>::new();
    let ops = &b.ops;
    for (i, op) in ops.iter().enumerate() {
        match op.code {
            0x02..=0x04 => labels.push(i),
            0x0b => {
                if let Some(land) = labels.pop().and_then(|id| candidates.get_mut(&id)) {
                    land.end = i;
                }
            }
            // The implicit function label has no opening instruction.
            // Use the index past the final end as its distinct key.
            0x0f if results > 0 => {
                if let Some((start, bytes)) = payload(m, b, i, results) {
                    let land = candidates.entry(ops.len()).or_default();
                    land.end = ops.len() - 1;
                    land.groups.entry(bytes).or_default().push((start, i));
                }
            }
            0x0c => {
                let Some(depth) = labels.len().checked_sub(1 + op.branches()[0]) else {
                    continue;
                };
                let id = labels[depth];
                if ops[id].code != 0x02 {
                    continue;
                }
                let (0, n @ 1..) = arity(m, ops[id].arg) else { continue };
                if let Some((start, bytes)) = payload(m, b, i, n) {
                    candidates
                        .entry(id)
                        .or_default()
                        .groups
                        .entry(bytes)
                        .or_default()
                        .push((start, i));
                }
            }
            _ => {}
        }
    }
    let mut starts = HashSet::new();
    let mut ends = HashMap::new();
    let mut sites = HashMap::new();
    for (id, land) in candidates {
        let best = land
            .groups
            .into_values()
            .filter_map(|g| {
                let cost = |&(x, i): &(usize, usize)| ops[i].range.start - ops[x].range.start;
                let &cheapest = g.iter().min_by_key(|e| cost(e))?;
                let gain = g.iter().map(cost).sum::<usize>().checked_sub(cost(&cheapest) + 5)?;
                (gain > 0).then_some((gain, cheapest, g))
            })
            .max_by_key(|(gain, first, _)| (*gain, *first));
        if let Some((_, producer, group)) = best {
            starts.insert(id);
            ends.insert(land.end, producer);
            sites.extend(group);
        }
    }
    if starts.is_empty() {
        return None;
    }
    let mut depth = 0;
    let mut levels = vec![0usize];
    let mut out = Sequence::default();
    if starts.contains(&ops.len()) {
        signed_constant(&mut out, 0x02, -64);
        depth = 1;
    }
    let mut i = 0;
    while i < ops.len() {
        if let Some(&last) = sites.get(&i) {
            let target = if ops[last].code == 0x0f {
                0
            } else {
                levels[levels.len() - 1 - ops[last].branches()[0]]
            };
            out.branch(0x0c, &[depth - target - 1]);
            i = last + 1;
            continue;
        }
        let op = &ops[i];
        match op.code {
            0x02..=0x04 => {
                out.copy(op, b.bytes_for(op));
                depth += 1;
                levels.push(depth);
                if starts.contains(&i) {
                    signed_constant(&mut out, 0x02, -64);
                    depth += 1;
                }
            }
            0x0b => {
                if let Some(&(x, y)) = ends.get(&i) {
                    if i + 1 == ops.len() {
                        out.push(0x0f);
                    } else {
                        out.branch(0x0c, &[1]);
                    }
                    out.push(0x0b);
                    for item in &ops[x..y] {
                        out.copy(item, b.bytes_for(item));
                    }
                }
                depth = levels.pop().unwrap().saturating_sub(1usize);
                out.push(0x0b);
            }
            0x0c..=0x0e => {
                let targets: Vec<_> = op
                    .branches()
                    .iter()
                    .map(|d| depth - levels[levels.len() - 1 - d])
                    .collect();
                out.branch(op.code, &targets);
            }
            _ => out.copy(op, b.bytes_for(op)),
        }
        i += 1;
    }
    (out.len() < b.bytes.len() - ops[0].range.start).then_some((out, sites.len()))
}
// Track the implicit function label, loop parameters and block results. Only
// jumps which transfer no stack values can become ordinary predicate tests.
fn empty_targets(m: &Module<'_>, f: usize) -> Vec<bool> {
    let b = &m.bodies[f];
    let mut labels = vec![m.signature(m.imports + f).1.len()];
    let mut empty = vec![false; b.ops.len()];
    for (i, op) in b.ops.iter().enumerate() {
        match op.code {
            0x02..=0x04 => {
                let (params, results) = arity(m, op.arg);
                labels.push(if op.code == 0x03 { params } else { results });
            }
            0x0b => {
                labels.pop();
            }
            0x0c | 0x0d => empty[i] = labels[labels.len() - 1 - op.branches()[0]] == 0,
            _ => {}
        }
    }
    empty
}

// In an if/else immediately followed by br, either arm may already
// transfer control. Keep an effectful producer on its original path.
fn branch_arms<'a>(m: &Module<'a>) -> Result<(Module<'a>, usize)> {
    let mut rw = Rewrite::new(m);
    let mut count = 0;
    for (f, b) in m.bodies.iter().enumerate() {
        let empty = empty_targets(m, f);
        let jump = |i: usize| {
            let op = &b.ops[i];
            op.code == 0x0c && empty[i] && op.branches()[0] > 0
        };
        for (i, ops) in b.ops.windows(6).enumerate() {
            let [test, _, mid, _, close, exit] = ops else {
                unreachable!()
            };
            if test.code != 0x04
                || arity(m, test.arg).0 != 0
                || mid.code != 0x05
                || close.code != 0x0b
                || exit.code != 0x0c
            {
                continue;
            }
            let mut out = Sequence::default();
            let (branch, other) = if jump(i + 1) {
                (i + 1, i + 3)
            } else if jump(i + 3) {
                out.push(0x45);
                (i + 3, i + 1)
            } else {
                continue;
            };
            out.branch(0x0d, &[b.ops[branch].branches()[0] - 1]);
            let value = &b.ops[other];
            if jump(other) {
                out.branch(0x0c, &[value.branches()[0] - 1]);
            } else if value.constant_type().is_some()
                || value.code == 0x10 && m.signature(value.arg as usize).0.is_empty()
            {
                out.copy(value, b.bytes_for(value));
                out.copy(exit, b.bytes_for(exit));
            } else {
                continue;
            }
            rw.edits[f].push((test.range.start..exit.range.end, out));
            count += 1;
        }
    }
    Ok((rw.apply(m)?, count))
}

// Walk backwards from an unconditional exit. A chain of pure comparisons
// with the same destination is redundant. An arbitrary condition may trap
// or have effects, so retain it and use br_if for the other simple exits.
fn guards<'a>(m: &Module<'a>) -> Result<(Module<'a>, usize, usize)> {
    let mut rw = Rewrite::new(m);
    let mut tests = 0;
    let mut branches = 0;
    for (f, b) in m.bodies.iter().enumerate() {
        let ops = &b.ops;
        let empty = empty_targets(m, f);
        let mut i = ops.len();
        while i != 0 {
            i -= 1;
            if ops[i].code == 0x0c && empty[i] {
                let target = ops[i].branches()[0] + 1;
                let end = i;
                while let [.., local, literal, cmp, test, exit, close] = &ops[..i] {
                    if local.code != 0x20
                        || literal.code != 0x41
                        || !matches!(cmp.code, 0x46 | 0x47)
                        || test.code != 0x04
                        || test.arg != -64
                        || exit.code != 0x0c
                        || exit.branches() != [target]
                        || close.code != 0x0b
                    {
                        break;
                    }
                    tests += 1;
                    i -= 6;
                }
                if end != i {
                    rw.edits[f].push((ops[i].range.start..ops[end].range.start, Sequence::default()));
                }
            } else if i >= 2
                && ops[i].code == 0x0b
                && empty[i - 1]
                && ops[i - 1].code == 0x0c
                && ops[i - 1].branches()[0] > 0
                && ops[i - 2].code == 0x04
                && ops[i - 2].arg == -64
            {
                let mut out = Sequence::default();
                out.branch(0x0d, &[ops[i - 1].branches()[0] - 1]);
                rw.edits[f].push((ops[i - 2].range.start..ops[i].range.end, out));
                i -= 2;
                branches += 1;
            }
        }
    }
    Ok((rw.apply(m)?, tests, branches))
}

// Eliminate a block ending in two complementary jumps if the straight
// expression before them leaves exactly its condition on the stack.
// Otherwise either transfer may be discarding additional operands.
fn flat<'a>(m: &Module<'a>) -> Result<(Module<'a>, usize)> {
    let mut rw = Rewrite::new(m);
    let mut changes = 0;
    for (f, b) in m.bodies.iter().enumerate() {
        let empty = empty_targets(m, f);
        let ops = &b.ops;
        let straight = |start: usize| {
            let mut height = 0usize;
            for (i, op) in ops.iter().enumerate().skip(start) {
                let Some((p, r)) = super::outline::effect(m, b, op, true) else {
                    return Some((i, height));
                };
                height = height.checked_sub(p)? + r.len();
            }
            None
        };
        for (first, block) in ops
            .iter()
            .enumerate()
            .filter(|(_, op)| op.code == 0x02 && op.arg == -64)
        {
            let Some((i, 1)) = straight(first + 1) else { continue };
            let (on_true, j, action) = match ops[i].code {
                0x0d if empty[i] => (ops[i].branches()[0], i + 1, &ops[0..0]),
                0x04 if ops[i].arg == -64 => {
                    let Some((k, 0)) = straight(i + 1) else { continue };
                    if ops[k].code != 0x0c || ops[k].branches() != [1] || ops[k + 1].code != 0x0b {
                        continue;
                    }
                    (0, k + 2, &ops[i + 1..k])
                }
                _ => continue,
            };
            let Some([exit, close, ..]) = ops.get(j..) else {
                continue;
            };
            if exit.code != 0x0c || close.code != 0x0b || !empty[j] {
                continue;
            }
            let (target, invert) = match (on_true, exit.branches()[0]) {
                (0, d) if d > 0 => (d - 1, true),
                (d, 0) if d > 0 => (d - 1, false),
                _ => continue,
            };
            let mut out = Sequence::default();
            let mut from = ops[i].range.start;
            if invert {
                if ops[i - 1].code == 0x45 {
                    from = ops[i - 1].range.start;
                } else {
                    out.push(0x45);
                }
            }
            out.branch(0x0d, &[target]);
            for item in action {
                out.copy(item, b.bytes_for(item));
            }
            rw.edits[f].push((block.range.clone(), Sequence::default()));
            rw.edits[f].push((from..close.range.end, out));
            changes += 1;
        }
    }
    Ok((rw.apply(m)?, changes))
}

pub(super) fn compact<'a>(m: &Module<'a>) -> Result<(Option<Module<'a>>, Value)> {
    let (source, arms) = branch_arms(m)?;
    let mut rw = Rewrite::new(&source);
    let mut sites = 0;
    for (f, b) in source.bodies.iter().enumerate() {
        if let Some((seq, n)) = sink(&source, b, source.signature(f + source.imports).1.len()) {
            sites += n;
            rw.edits[f].push((b.ops[0].range.start..b.bytes.len(), seq));
        }
    }
    let sunk = rw.apply(&source)?;
    let (guarded, tests, branches) = guards(&sunk)?;
    let (flat, blocks) = flat(&guarded)?;
    let mut stats = json!({"sites":sites,"tests":tests,"branches":branches,"blocks":blocks,"arms":arms});
    if sites + arms + tests + branches + blocks == 0 {
        return Ok((None, stats));
    }
    let (cleaned, info) = super::locals::liveness(&flat)?;
    stats["liveness"] = info;
    Ok((Some(cleaned), stats))
}
