//! Coalesce large functions without storing a liveness bit set per instruction.
use super::binary::{Body, Module, Result, Rewrite};
use super::locals::successors;
use super::sequence::{indexed, Sequence};
use serde_json::{json, Value};
use std::cmp::Reverse;
use std::collections::{BTreeMap, BinaryHeap, VecDeque};

// The smaller-function pass already handles up to 2,048 locals. Large bodies
// need bounded working memory even when numeric locals only take a few Wasm bytes.
const LARGE: usize = 2048;
const MAX_LIVE_WORDS: usize = 16 * 1024 * 1024;

struct Block {
    start: usize,
    end: usize,
    next: Vec<usize>,
    previous: Vec<usize>,
}

fn blocks(body: &Body<'_>) -> Vec<Block> {
    let edges = successors(body);
    let mut starts = vec![false; edges.len() + 1];
    starts[0] = true;
    starts[edges.len()] = true;
    for (i, next) in edges.iter().enumerate() {
        if next.as_slice() != [i + 1] {
            starts[i + 1] = true;
            for &target in next {
                starts[target] = true;
            }
        }
    }
    let starts: Vec<_> = starts
        .iter()
        .enumerate()
        .filter_map(|(i, &start)| start.then_some(i))
        .collect();
    let mut block_at = vec![0; edges.len()];
    let mut blocks: Vec<_> = starts
        .windows(2)
        .enumerate()
        .map(|(i, bounds)| {
            let (start, end) = (bounds[0], bounds[1]);
            block_at[start..end].fill(i);
            Block {
                start,
                end,
                next: Vec::new(),
                previous: Vec::new(),
            }
        })
        .collect();
    for i in 0..blocks.len() {
        let next: Vec<_> = edges[blocks[i].end - 1]
            .iter()
            .map(|&target| block_at[target])
            .collect();
        for &target in &next {
            blocks[target].previous.push(i);
        }
        blocks[i].next = next;
    }
    blocks
}

fn live_out(rows: &[u64], blocks: &[usize], into: &mut [u64]) {
    let width = into.len();
    into.fill(0);
    for &block in blocks {
        for (out, &word) in into.iter_mut().zip(&rows[block * width..(block + 1) * width]) {
            *out |= word;
        }
    }
}

fn record(row: &[u64], position: usize, params: usize, intervals: &mut [Interval]) {
    for (i, &bits) in row.iter().enumerate() {
        let mut bits = bits;
        while bits != 0 {
            let local = 64 * i + bits.trailing_zeros() as usize;
            if local >= params {
                intervals[local].include(position);
            }
            bits &= bits - 1;
        }
    }
}

#[derive(Clone)]
struct Interval {
    start: usize,
    end: usize,
}

impl Interval {
    fn include(&mut self, position: usize) {
        self.start = self.start.min(position);
        self.end = self.end.max(position);
    }
}

fn assign(body: &Body<'_>, params: usize) -> Option<(Vec<usize>, Vec<u8>)> {
    let blocks = blocks(body);
    let width = body.locals.len().div_ceil(64);
    let words = blocks.len().checked_mul(width)?;
    if words > MAX_LIVE_WORDS {
        return None;
    }
    let mut rows = vec![0; words];
    let mut seen = vec![true; blocks.len()];
    let mut work: VecDeque<_> = (0..blocks.len()).rev().collect();
    let mut live = vec![0; width];
    while let Some(i) = work.pop_front() {
        seen[i] = false;
        let block = &blocks[i];
        live_out(&rows, &block.next, &mut live);
        for op in body.ops[block.start..block.end].iter().rev() {
            let Some(local) = op.local().filter(|&local| local >= params) else {
                continue;
            };
            let bit = 1u64 << (local % 64);
            let word = &mut live[local / 64];
            if op.code == 0x20 {
                *word |= bit;
            } else {
                *word &= !bit;
            }
        }
        let entry = &mut rows[i * width..(i + 1) * width];
        if entry != live.as_slice() {
            entry.copy_from_slice(&live);
            for &prev in &block.previous {
                if !std::mem::replace(&mut seen[prev], true) {
                    work.push_back(prev);
                }
            }
        }
    }

    // Include writes even if their value is dead. Include both ends of each
    // block, so values carried by a back edge span the instructions that could
    // overwrite them. A read of an implicit zero makes that slot live at entry.
    let mut intervals = vec![
        Interval {
            start: usize::MAX,
            end: 0
        };
        body.locals.len()
    ];
    for (i, block) in blocks.iter().enumerate() {
        record(&rows[i * width..(i + 1) * width], block.start, params, &mut intervals);
        live_out(&rows, &block.next, &mut live);
        record(&live, block.end - 1, params, &mut intervals);
    }
    for (i, op) in body.ops.iter().enumerate() {
        if let Some(local) = op.local().filter(|&local| local >= params) {
            intervals[local].include(i);
        }
    }

    let mut order: Vec<_> = (params..body.locals.len())
        .filter(|&i| intervals[i].start != usize::MAX)
        .collect();
    order.sort_unstable_by_key(|&i| (body.locals[i], intervals[i].start, i));
    let mut map: Vec<_> = (0..body.locals.len()).collect();
    let mut types = vec![];
    let mut active: BTreeMap<u8, BinaryHeap<Reverse<(usize, usize)>>> = BTreeMap::new();
    let mut free: BTreeMap<u8, BinaryHeap<Reverse<usize>>> = BTreeMap::new();
    for i in order {
        let ty = body.locals[i];
        let used = active.entry(ty).or_default();
        let available = free.entry(ty).or_default();
        while let Some(&Reverse((end, slot))) = used.peek() {
            if end >= intervals[i].start {
                break;
            }
            used.pop();
            available.push(Reverse(slot));
        }
        let slot = available.pop().map_or_else(
            || {
                let slot = params + types.len();
                types.push(ty);
                slot
            },
            |Reverse(slot)| slot,
        );
        map[i] = slot;
        used.push(Reverse((intervals[i].end, slot)));
    }
    Some((map, types))
}

pub(super) fn optimize(input: &[u8]) -> Result<(Vec<u8>, Value)> {
    super::validate(input)?;
    let module = match Module::parse(input) {
        Ok(module) => module,
        Err(reason) => {
            return Ok((
                input.to_vec(),
                json!({
                    "functions": [],
                    "input_bytes": input.len(),
                    "output_bytes": input.len(),
                    "request_execution_used": false,
                    "skipped": reason,
                }),
            ))
        }
    };
    let (result, report) = run(module)?;
    let output = result.encode();
    super::validate(&output)?;
    Ok((output, report))
}

pub(super) fn run(module: Module<'_>) -> Result<(Module<'_>, Value)> {
    let input = module.size();
    let mut rewrite = Rewrite::new(&module);
    let mut functions = vec![];
    let mut skipped = vec![];
    for (i, body) in module.bodies.iter().enumerate() {
        let index = module.imports + i;
        let params = module.signature(index).0.len();
        let before = body.locals.len() - params;
        if before <= LARGE {
            continue;
        }
        let Some((map, types)) = assign(body, params) else {
            skipped.push(index);
            continue;
        };
        if types.len() >= before {
            continue;
        }
        let edits = &mut rewrite.edits[i];
        let declarations = Sequence::declarations(&types);
        edits.push((0..body.ops[0].range.start, declarations));
        for op in &body.ops {
            if let Some(local) = op.local().filter(|&local| map[local] != local) {
                let mut bytes = Sequence::default();
                indexed(&mut bytes, op.code, map[local]);
                edits.push((op.range.clone(), bytes));
            }
        }
        functions.push(json!({"function_index":index,"parameters":params,
            "locals_before":before,"locals_after":types.len()}));
    }
    let result = if functions.is_empty() {
        module
    } else {
        rewrite.apply(&module)?
    };
    let report = json!({"functions":functions,"skipped_memory_budget":skipped,"input_bytes":input,"output_bytes":result.size(),"request_execution_used":false});
    Ok((result, report))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn coalesces_sequential_slots_without_clobbering_entry_zeros_or_loop_values() {
        let locals = " i32".repeat(LARGE + 1);
        let text = format!(
            r#"(module
          (func (export "f") (param i32) (result i32) (local{locals})
            i32.const 70 local.set 2
            local.get 1 drop
            local.get 0
            (if (then i32.const 6 local.set 3))
            local.get 3 drop
            i32.const 2 local.set 4
            (loop $again
              i32.const 10 local.set 5
              local.get 4 i32.const 1 i32.sub local.tee 4
              br_if $again)
            local.get 4 drop
            i32.const 30 local.set 6
            local.get 5 local.get 6 i32.add local.get 2 i32.add))"#
        );
        let input = wat::parse_str(text).unwrap();
        let original = Module::parse(&input).unwrap();
        let (map, types) = assign(&original.bodies[0], 1).unwrap();
        assert_ne!(map[1], map[2], "zero on entry");
        assert_ne!(map[2], map[3], "zero on the untaken path");
        assert_ne!(map[4], map[5], "value carried by back edge");
        assert_ne!(map[5], map[6], "simultaneously live values");
        assert!(types.len() < 6);
        let (output, report) = optimize(&input).unwrap();
        assert!(output.len() < input.len());
        assert_eq!(report["functions"].as_array().unwrap().len(), 1);
    }
}
