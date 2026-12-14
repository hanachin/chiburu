//! Share constant argument tails and remove jointly unused results.
use super::binary::{leb_size, type_entry, type_id, Body, Module, Result, Rewrite};
use super::sequence::{indexed, Sequence};
use indexmap::IndexMap;
use serde_json::{json, Value};
use std::{collections::HashSet, ops::Range};

struct Site {
    function: usize,
    range: Range<usize>,
}

fn adapter(target: usize, prefix: usize, source: &Body<'_>, range: Range<usize>) -> Sequence {
    let mut body = Sequence::declarations(&[]);
    for index in 0..prefix {
        indexed(&mut body, 0x20, index);
    }
    let first = source.ops.partition_point(|op| op.range.start < range.start);
    for op in source.ops[first..].iter().take_while(|op| op.range.start < range.end) {
        body.copy(op, source.bytes_for(op));
    }
    indexed(&mut body, 0x10, target);
    body.push(0x0b);
    body
}

pub(super) fn constants<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    let mut groups: IndexMap<(usize, usize, &[u8]), Vec<Site>> = IndexMap::new();
    for (function, body) in m.bodies.iter().enumerate() {
        for (pos, call) in body.ops.iter().enumerate().filter(|(_, op)| op.code == 0x10) {
            let target = call.arg as usize;
            let params = &m.signature(target).0;
            for (n, (&ty, constant)) in params.iter().rev().zip(body.ops[..pos].iter().rev()).enumerate() {
                if constant.constant_type() != Some(ty) {
                    break;
                }
                let start = constant.range.start;
                groups
                    .entry((target, n + 1, &body.bytes[start..call.range.start]))
                    .or_default()
                    .push(Site {
                        function,
                        range: start..call.range.end,
                    });
            }
        }
    }
    let mut ranked = groups
        .into_iter()
        .filter(|(_, sites)| sites.len() > 1)
        .map(|(key, sites)| {
            let (target, count, values) = key;
            let prefix = m.signature(target).0.len() - count;
            let site = &sites[0];
            let start = site.range.start;
            let body = adapter(target, prefix, &m.bodies[site.function], start..start + values.len());
            let gain = sites.iter().map(|s| s.range.len() as isize - 3).sum::<isize>()
                - (body.len() + leb_size(body.len()) + 2) as isize;
            (gain, key, sites, body)
        })
        .collect::<Vec<_>>();
    ranked.sort_by_key(|entry| std::cmp::Reverse(entry.0));
    let mut rewrite = Rewrite::new(m);
    let mut used = HashSet::new();
    for (_, (target, count, _), sites, body) in ranked {
        let sites = sites
            .into_iter()
            .filter(|s| !used.contains(&(s.function, s.range.end)))
            .collect::<Vec<_>>();
        if sites.len() < 2 {
            continue;
        }
        let (params, results) = m.signature(target);
        let signature = (params[..params.len() - count].to_vec(), results.clone());
        let (type_index, type_cost) = rewrite.types.iter().position(|ty| *ty == signature).map_or_else(
            || {
                let mut entry = vec![];
                type_entry(&mut entry, &signature);
                (rewrite.types.len(), entry.len())
            },
            |id| (id, 0),
        );
        let mut call = Sequence::default();
        indexed(&mut call, 0x10, m.ids.len() + rewrite.helpers.len());
        let gain = sites
            .iter()
            .map(|s| s.range.len() as isize - call.len() as isize)
            .sum::<isize>()
            - (body.len() + leb_size(body.len()) + leb_size(type_index) + type_cost) as isize;
        if gain < 12 {
            continue;
        }
        rewrite.push_helper(signature, body);
        for site in sites {
            used.insert((site.function, site.range.end));
            rewrite.edits[site.function].push((site.range, call.clone()));
        }
    }
    let report = json!({ "helpers": rewrite.helpers.len(), "sites": used.len() });
    Ok((rewrite.apply(m)?, report))
}

pub(super) fn results<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    let referenced = m.section(4).is_some()
        || m.section(9).is_some()
        || m.section(8).is_some()
        || m.bodies
            .iter()
            .any(|body| body.ops.iter().any(|op| matches!(op.code, 0x11 | 0xd2)));
    prune_results(m, if referenced { None } else { m.pinned_signatures()? })
}

pub(super) fn results_shared<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    prune_results(m, m.pinned_signatures()?)
}

fn prune_results<'a>(m: &Module<'a>, pinned: Option<Vec<bool>>) -> Result<(Module<'a>, Value)> {
    let mut rewrite = Rewrite::new(m);
    let Some(pinned) = pinned else {
        return Ok((
            rewrite.apply(m)?,
            json!({ "skipped": "externally addressable function references" }),
        ));
    };
    let mut calls: IndexMap<usize, Vec<(usize, usize)>> = IndexMap::new();
    for (f, body) in m.bodies.iter().enumerate() {
        for (index, op) in body.ops.iter().enumerate() {
            if op.code == 0x10 {
                calls.entry(op.arg as usize).or_default().push((f, index));
            }
        }
    }
    let mut functions = 0;
    let mut positions = 0;
    let mut removed_drops = 0;
    for (target, sites) in calls {
        if pinned[target] {
            continue;
        }
        let f = target - m.imports;
        let (params, results) = m.signature(target);
        let r = results.len();
        let ops = &m.bodies[f].ops;
        if r == 0 || ops.len() <= r || ops.last().unwrap().code != 0x0b {
            continue;
        }
        let producers = &ops[ops.len() - r - 1..ops.len() - 1];
        if producers.iter().any(|op| !matches!(op.code, 0x20 | 0x41..=0x44)) {
            continue;
        }
        // Every normal exit must execute the pure suffix before returning.
        let mut depth = 0;
        if ops.iter().take(ops.len() - 1).any(|op| {
            let early = op.code == 0x0f || op.branches().contains(&depth);
            match op.code {
                0x02..=0x04 => depth += 1,
                0x0b => depth -= 1,
                _ => (),
            }
            early
        }) {
            continue;
        }
        let suffixes = sites
            .iter()
            .map(|&(caller, call)| {
                m.bodies[caller]
                    .ops
                    .get(call + 1..call + 1 + r)
                    .filter(|suffix| suffix.iter().all(|op| matches!(op.code, 0x1a | 0x21)))
                    .map(|suffix| (caller, suffix))
            })
            .collect::<Option<Vec<_>>>();
        let Some(suffixes) = suffixes else { continue };
        let dead: Vec<_> = (0..r)
            .filter(|&i| suffixes.iter().all(|(_, suffix)| suffix[r - i - 1].code == 0x1a))
            .collect();
        if dead.is_empty() {
            continue;
        }
        let signature = (
            params.clone(),
            results
                .iter()
                .enumerate()
                .filter_map(|(i, ty)| (!dead.contains(&i)).then_some(*ty))
                .collect(),
        );
        let mut entry = vec![];
        if !rewrite.types.contains(&signature) {
            type_entry(&mut entry, &signature);
        }
        let gain = dead.iter().map(|&i| producers[i].range.len()).sum::<usize>() + sites.len() * dead.len();
        if gain <= entry.len() {
            continue;
        }
        rewrite.ids[f] = type_id(&mut rewrite.types, signature);
        for &index in &dead {
            rewrite.edits[f].push((producers[index].range.clone(), Sequence::default()));
            for (caller, suffix) in &suffixes {
                rewrite.edits[*caller].push((suffix[r - index - 1].range.clone(), Sequence::default()));
            }
        }
        functions += 1;
        positions += dead.len();
        removed_drops += sites.len() * dead.len();
    }
    Ok((
        rewrite.apply(m)?,
        json!({ "pruned_functions": functions,
        "pruned_result_positions": positions, "pruned_call_drops": removed_drops }),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn removes_ignored_results_only_from_functions_outside_the_table() {
        let input = wat::parse_str(
            r#"(module
            (type $pair (func (result i32 i32)))
            (type $single (func (result i32)))
            (table 1 funcref)
            (elem (i32.const 0) $listed)
            (func $listed (type $pair) (i32.const 11) (i32.const 23))
            (func $direct (type $pair) (i32.const 33) (i32.const 44))
            (func (export "wit_call") (result i32 i32 i32 i32)
              (local i32 i32)
              (call $direct) (drop) (local.set 0)
              (call $listed) (drop) (local.set 1)
              (local.get 0) (local.get 1)
              (i32.const 0) (call_indirect (type $pair))))"#,
        )
        .unwrap();
        let module = Module::parse(&input).unwrap();
        let (output, report) = results_shared(&module).unwrap();
        let output = output.encode();
        super::super::validate(&output).unwrap();
        assert_eq!(report["pruned_functions"], 1);
        let optimized = Module::parse(&output).unwrap();
        assert_eq!(optimized.signature(0).1.len(), 2);
        assert_eq!(optimized.signature(1).1.len(), 1);
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("table-results-input.wasm"), input).unwrap();
            std::fs::write(directory.join("table-results-output.wasm"), output).unwrap();
        }
    }
}
