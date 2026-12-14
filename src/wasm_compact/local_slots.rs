//! Reuse numeric local slots whose values cannot be live at the same time.
use super::binary::{leb_size, Module, Result, Rewrite};
use super::locals::live_sets;
use super::sequence::{indexed, Sequence};
use serde_json::{json, Value};
use std::collections::HashSet;

pub(super) fn compact<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    let mut rewrite = Rewrite::new(m);
    let (mut functions, mut removed, mut saved) = (0, 0, 0);
    for (f, (body, edits)) in m.bodies.iter().zip(&mut rewrite.edits).enumerate() {
        let params = m.signature(m.imports + f).0.len();
        let n = body.locals.len();
        if n <= params || n > 2048 || body.ops.is_empty() {
            continue;
        }
        let (edges, live) = live_sets(body);
        let mut used = vec![0usize; n];
        for op in &body.ops {
            if let Some(i) = op.local() {
                used[i] += 1;
            }
        }
        let mut conflicts = vec![HashSet::new(); n];
        let mut connect = |a: usize, b: usize| {
            if a != b && a >= params && b >= params && body.locals[a] == body.locals[b] {
                conflicts[a].insert(b);
                conflicts[b].insert(a);
            }
        };
        // Entry values are all zero, but they must remain zero until their first read.
        let entry: Vec<_> = (params..n).filter(|&i| live[0].bit(i as u64)).collect();
        for (pos, &a) in entry.iter().enumerate() {
            for &b in &entry[pos + 1..] {
                connect(a, b);
            }
        }
        for (i, op) in body.ops.iter().enumerate() {
            if !matches!(op.code, 0x21 | 0x22) {
                continue;
            }
            let a = op.arg as usize;
            if a < params {
                continue;
            }
            for b in params..n {
                if edges[i].iter().any(|&next| live[next].bit(b as u64)) {
                    connect(a, b);
                }
            }
        }
        let mut order: Vec<_> = (params..n).filter(|&i| used[i] != 0).collect();
        order.sort_unstable_by_key(|&i| (std::cmp::Reverse(used[i]), std::cmp::Reverse(conflicts[i].len()), i));
        let mut colors: Vec<(u8, Vec<usize>, usize)> = vec![];
        for i in order {
            if let Some(color) = colors.iter_mut().find(|(ty, members, _)| {
                *ty == body.locals[i] && members.iter().all(|j| !conflicts[i].contains(j))
            }) {
                color.1.push(i);
                color.2 += used[i];
            } else {
                colors.push((body.locals[i], vec![i], used[i]));
            }
        }
        // Keep types contiguous for compact declaration runs; place hot groups first.
        let mut types: Vec<_> = colors.iter().map(|c| c.0).collect();
        types.sort_unstable();
        types.dedup();
        types.sort_unstable_by_key(|ty| {
            (
                std::cmp::Reverse(colors.iter().filter(|c| c.0 == *ty).map(|c| c.2).sum::<usize>()),
                *ty,
            )
        });
        colors.sort_unstable_by_key(|c| (types.iter().position(|t| *t == c.0).unwrap(), std::cmp::Reverse(c.2)));
        let mut map: Vec<usize> = (0..n).collect();
        let prefix = Sequence::declarations(&colors.iter().map(|c| c.0).collect::<Vec<_>>());
        for (index, color) in colors.iter().enumerate() {
            for &i in &color.1 {
                map[i] = params + index;
            }
        }
        let old_prefix = body.ops[0].range.start;
        let old_size = body.bytes.len();
        let mut new_size = old_size - old_prefix + prefix.len();
        for op in &body.ops {
            if let Some(i) = op.local() {
                new_size = new_size - leb_size(i) + leb_size(map[i]);
            }
        }
        // Include the function-body length prefix in the exact comparison.
        if new_size + leb_size(new_size) >= old_size + leb_size(old_size) {
            continue;
        }
        edits.push((0..old_prefix, prefix));
        for op in &body.ops {
            if let Some(i) = op.local() {
                if map[i] != i {
                    let mut bytes = Sequence::default();
                    indexed(&mut bytes, op.code, map[i]);
                    edits.push((op.range.clone(), bytes));
                }
            }
        }
        functions += 1;
        removed += n - params - colors.len();
        saved += old_size + leb_size(old_size) - new_size - leb_size(new_size);
    }
    Ok((
        rewrite.apply(m)?,
        json!({"functions": functions, "removed_slots": removed, "saved_bytes": saved}),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reuses_dead_slots_but_preserves_entry_values() {
        let input = wat::parse_str(
            r#"(module
          (func (export "f") (param i32) (result i32) (local i32 i32 i32 i32) (local i64)
            local.get 1 local.get 2 i32.add drop
            local.get 0 local.set 3 local.get 3 drop
            local.get 0 local.set 4 local.get 4))"#,
        )
        .unwrap();
        let m = Module::parse(&input).unwrap();
        let (output, report) = compact(&m).unwrap();
        let output = output.encode();
        wasmparser::Validator::new().validate_all(&output).unwrap();
        assert!(output.len() < input.len());
        assert!(report["removed_slots"].as_u64().unwrap() >= 2);
        if let Ok(directory) = std::env::var("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            std::fs::create_dir_all(&directory).unwrap();
            std::fs::write(std::path::Path::new(&directory).join("local-slots-input.wasm"), &input).unwrap();
            std::fs::write(
                std::path::Path::new(&directory).join("local-slots-output.wasm"),
                &output,
            )
            .unwrap();
        }
        let out = Module::parse(&output).unwrap();
        assert_ne!(out.bodies[0].ops[0].arg, out.bodies[0].ops[1].arg);
    }
}
