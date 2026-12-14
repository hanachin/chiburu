//! Preserve observation order while removing redundant local traffic.
use super::binary::{Body, Module, Result, Rewrite};
use super::sequence::{indexed, Sequence};
use num_bigint::BigUint;
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashSet, VecDeque};

pub(super) fn moves<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    let mut rewrite = Rewrite::new(m);
    let mut counts = BTreeMap::new();
    for (body, edits) in m.bodies.iter().zip(&mut rewrite.edits) {
        let mut at = 0;
        while at < body.ops.len() {
            let end = at
                + body.ops[at..]
                    .iter()
                    .take_while(|op| matches!(op.code, 0x20..=0x22 | 0x1a | 0x41 | 0x42))
                    .count();
            if end == at {
                at += 1;
                continue;
            }
            let run = &body.ops[at..end];
            let mut values = run
                .iter()
                .map(|op| (op.code, op.arg, op.range.start))
                .collect::<Vec<_>>();
            loop {
                let before = values.clone();
                let mut needed: HashSet<_> = values
                    .iter()
                    .filter(|(code, _, _)| matches!(code, 0x20..=0x22))
                    .map(|entry| entry.1)
                    .collect();
                let mut backwards = Vec::with_capacity(values.len());
                for (code, index, pos) in values.into_iter().rev() {
                    match code {
                        0x20 => {
                            needed.insert(index);
                        }
                        0x21 | 0x22 if !needed.remove(&index) => {
                            *counts.entry("overwritten_local_write").or_insert(0) += 1;
                            if code == 0x21 {
                                backwards.push((0x1a, 0, pos));
                            }
                            continue;
                        }
                        _ => (),
                    }
                    backwards.push((code, index, pos));
                }
                backwards.reverse();
                let mut stack = Vec::new();
                let mut removed = vec![false; backwards.len()];
                for i in 0..backwards.len() {
                    match backwards[i].0 {
                        0x20 | 0x41 | 0x42 => stack.push(i),
                        0x22 => {
                            stack.pop();
                            stack.push(i);
                        }
                        0x21 => {
                            stack.pop();
                        }
                        0x1a => {
                            if let Some(source) = stack.pop() {
                                match backwards[source].0 {
                                    0x20 | 0x41 | 0x42 => {
                                        removed[source] = true;
                                        removed[i] = true;
                                        *counts.entry("unused_push_and_drop").or_insert(0) += 1;
                                    }
                                    0x22 => {
                                        backwards[source].0 = 0x21;
                                        removed[i] = true;
                                        *counts.entry("tee_to_set").or_insert(0) += 1;
                                    }
                                    _ => (),
                                }
                            }
                        }
                        _ => unreachable!(),
                    }
                }
                let mut after: Vec<(u8, i64, usize)> = Vec::new();
                for (entry, removed) in backwards.into_iter().zip(removed) {
                    if removed {
                        continue;
                    }
                    if let Some(last) = after.last_mut().filter(|last| last.1 == entry.1) {
                        match (last.0, entry.0) {
                            (0x20, 0x21) => {
                                after.pop();
                                *counts.entry("self_copy").or_insert(0) += 1;
                                continue;
                            }
                            (0x21, 0x20) => {
                                last.0 = 0x22;
                                *counts.entry("set_get_to_tee").or_insert(0) += 1;
                                continue;
                            }
                            _ => (),
                        }
                    }
                    after.push(entry);
                }
                values = after;
                if values == before {
                    break;
                }
            }
            let range = run[0].range.start..run.last().unwrap().range.end;
            let mut replacement = Sequence::default();
            for (code, arg, pos) in values {
                match code {
                    0x20..=0x22 => indexed(&mut replacement, code, arg as usize),
                    0x41 | 0x42 => {
                        let index = run.binary_search_by_key(&pos, |op| op.range.start).unwrap();
                        replacement.copy(&run[index], body.bytes_for(&run[index]));
                    }
                    _ => replacement.push(code),
                }
            }
            if replacement.bytes != body.bytes[range.clone()] {
                edits.push((range, replacement));
            }
            at = end;
        }
    }
    Ok((rewrite.apply(m)?, json!({ "patterns": counts })))
}

pub(super) fn successors(body: &Body<'_>) -> Vec<Vec<usize>> {
    let ops = &body.ops;
    let n = ops.len();
    let mut ends = vec![n; n];
    let mut else_at = vec![None; n];
    let mut stack = Vec::new();
    let mut parent = Vec::with_capacity(n);
    for (i, op) in ops.iter().enumerate() {
        parent.push(stack.last().copied());
        match op.code {
            0x02..=0x04 => stack.push(i),
            0x05 => else_at[*stack.last().unwrap()] = Some(i),
            0x0b => {
                if let Some(other) = stack.pop() {
                    ends[other] = i;
                }
            }
            _ => (),
        }
    }
    let target = |at: usize, depth: usize| {
        let mut scope = parent[at];
        for _ in 0..depth {
            scope = scope.and_then(|site| parent[site]);
        }
        scope.map_or(n, |head| {
            if ops[head].code == 0x03 {
                head + 1
            } else {
                ends[head] + 1
            }
        })
    };
    ops.iter()
        .enumerate()
        .map(|(i, op)| {
            let mut edges = match op.code {
                0x00 | 0x0f => vec![],
                0x0c | 0x0e => op.branches().iter().map(|&depth| target(i, depth)).collect(),
                0x0d => vec![i + 1, target(i, op.branches()[0])],
                0x04 => vec![i + 1, else_at[i].unwrap_or(ends[i]) + 1],
                0x05 => vec![ends[parent[i].unwrap()] + 1],
                _ => vec![i + 1],
            };
            edges.retain(|&next| next < n);
            edges.sort_unstable();
            edges.dedup();
            edges
        })
        .collect()
}

pub(super) fn live_sets(body: &Body<'_>) -> (Vec<Vec<usize>>, Vec<BigUint>) {
    let edges = successors(body);
    let mut prev = vec![vec![]; edges.len()];
    for (site, next) in edges.iter().enumerate() {
        for &target in next {
            prev[target].push(site);
        }
    }
    let mut live = vec![BigUint::default(); edges.len()];
    let mut work: VecDeque<_> = (0..edges.len()).rev().collect();
    let mut queued = vec![true; edges.len()];
    while let Some(i) = work.pop_front() {
        queued[i] = false;
        let mut before = BigUint::default();
        for &j in &edges[i] {
            before |= &live[j];
        }
        let op = &body.ops[i];
        if let Some(local) = op.local() {
            before.set_bit(local as u64, op.code == 0x20);
        }
        if before == live[i] {
            continue;
        }
        live[i] = before;
        for &j in &prev[i] {
            if !std::mem::replace(&mut queued[j], true) {
                work.push_back(j);
            }
        }
    }
    (edges, live)
}

pub(super) fn liveness<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    let mut rewrite = Rewrite::new(m);
    let (mut dead_sets, mut dead_tees) = (0, 0);
    for (body, edits) in m.bodies.iter().zip(&mut rewrite.edits) {
        let (edges, live) = live_sets(body);
        for (i, op) in body
            .ops
            .iter()
            .enumerate()
            .filter(|(_, op)| matches!(op.code, 0x21 | 0x22))
        {
            if edges[i].iter().any(|&j| live[j].bit(op.arg as u64)) {
                continue;
            }
            if op.code == 0x21 {
                dead_sets += 1;
                let mut drop = Sequence::default();
                drop.push(0x1a);
                edits.push((op.range.clone(), drop));
            } else {
                dead_tees += 1;
                edits.push((op.range.clone(), Sequence::default()));
            }
        }
    }
    Ok((
        rewrite.apply(m)?,
        json!({ "dead_set": dead_sets, "dead_tee": dead_tees }),
    ))
}

/// Forward a saved value across stack-balanced instructions in one basic block.
pub(super) fn forward_values<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    let mut rewrite = Rewrite::new(m);
    let (mut removed, mut forwarded) = (0, 0);
    for (body, edits) in m.bodies.iter().zip(&mut rewrite.edits) {
        if body.ops.len() < 3 || !body.ops.iter().any(|op| op.code == 0x21) {
            continue;
        }
        let (edges, live) = live_sets(body);
        let mut next = 0;
        for (site, write) in body.ops.iter().enumerate() {
            if site < next || write.code != 0x21 {
                continue;
            }
            let local = write.arg as usize;
            let mut height = 0;
            for (read_at, read) in body.ops.iter().enumerate().skip(site + 1).take(64) {
                if read.local() == Some(local) {
                    if read.code == 0x20 && height == 0 {
                        let used_later = edges[read_at].iter().any(|&at| live[at].bit(local as u64));
                        let mut replacement = Sequence::default();
                        if used_later {
                            indexed(&mut replacement, 0x22, local);
                        } else {
                            removed += 1;
                        }
                        edits.push((write.range.clone(), replacement));
                        edits.push((read.range.clone(), Sequence::default()));
                        forwarded += 1;
                        // A second forwarded value must not sit above this value.
                        next = read_at + 1;
                    }
                    break;
                }
                let Some((pops, pushes)) = super::outline::effect(m, body, read, true) else {
                    break;
                };
                if pops > height {
                    break;
                }
                height = height - pops + pushes.len();
            }
        }
    }
    Ok((
        rewrite.apply(m)?,
        json!({ "forwarded": forwarded, "removed_writes": removed }),
    ))
}
