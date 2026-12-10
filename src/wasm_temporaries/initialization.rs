//! Index the reads and definitions used by definite-assignment queries on one function.
use super::{Context, Control, Graph, I, Index};
use std::collections::{HashMap, HashSet};

pub(super) struct AccessIndex {
    block_at: Vec<usize>,
    predecessors: Vec<Vec<usize>>,
    reads: HashMap<usize, Vec<usize>>,
    writes: HashMap<usize, Vec<usize>>,
    calls: HashMap<usize, Vec<usize>>,
}

impl AccessIndex {
    pub(super) fn new(ops: &[I<'_>], edges: &Control, graph: &Graph<'_>) -> Self {
        let mut starts = vec![false; ops.len() + 1];
        starts[0] = true;
        for pos in 0..ops.len() {
            if !edges.targets(pos).eq(std::iter::once(pos + 1)) {
                starts[pos + 1] = true;
                for next in edges.targets(pos) {
                    starts[next] = true;
                }
            }
        }
        let mut block_at = Vec::with_capacity(ops.len());
        let mut predecessors = Vec::new();
        let mut reads = HashMap::<_, Vec<_>>::new();
        let mut writes = HashMap::<_, Vec<_>>::new();
        let mut calls = HashMap::<_, Vec<_>>::new();
        for (pos, op) in ops.iter().enumerate() {
            if starts[pos] {
                predecessors.push(Vec::new());
            }
            block_at.push(predecessors.len() - 1);
            match op {
                I::global_get(Index::Id(name)) => {
                    if let Some(&id) = graph.slot_ids.get(name.name()) {
                        reads.entry(id).or_default().push(pos);
                    }
                }
                I::global_set(Index::Id(name)) => {
                    if let Some(&id) = graph.slot_ids.get(name.name()) {
                        writes.entry(id).or_default().push(pos);
                    }
                }
                I::call(Index::Id(name)) | I::return_call(Index::Id(name)) => {
                    if let Some(&id) = graph.function_ids.get(name.name()) {
                        calls.entry(id).or_default().push(pos);
                    }
                }
                _ => (),
            }
        }
        for pos in 0..ops.len() {
            if pos + 1 == ops.len() || starts[pos + 1] {
                for next in edges.targets(pos).filter(|&next| next < ops.len()) {
                    predecessors[block_at[next]].push(block_at[pos]);
                }
            }
        }
        Self { block_at, predecessors, reads, writes, calls }
    }

    pub(super) fn initialized(
        &self, slot: usize, context: &Context, producer: Option<usize>, saved_read: Option<usize>,
    ) -> bool {
        let mut first_write = HashMap::<usize, usize>::new();
        let producer_calls = producer.and_then(|id| self.calls.get(&id));
        for &pos in self.writes.get(&slot).into_iter().chain(producer_calls).flatten() {
            first_write.entry(self.block_at[pos]).and_modify(|first| *first = (*first).min(pos)).or_insert(pos);
        }
        let direct = self.reads.get(&slot).into_iter().flatten().copied().filter(|&pos| Some(pos) != saved_read);
        let indirect = context.receivers.iter().chain(&context.getters)
            .filter(|&&id| Some(id) != producer)
            .filter_map(|id| self.calls.get(id)).flatten().copied();
        // A read before its block's first definition needs a definition on every
        // incoming path. Search backwards; a predecessor containing a write kills that path.
        let mut pending = Vec::new();
        for pos in direct.chain(indirect) {
            let block = self.block_at[pos];
            if first_write.get(&block).is_none_or(|&first| pos < first) {
                pending.push(block);
            }
        }
        let mut seen = HashSet::new();
        while let Some(block) = pending.pop() {
            if block == 0 {
                return false;
            }
            if seen.insert(block) {
                pending.extend(self.predecessors[block].iter().filter(|prior| !first_write.contains_key(prior)));
            }
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::wasm_temporaries::{body, control};
    use wast::{core::ModuleKind, parser, Wat};

    #[test]
    fn matches_instruction_walk_at_branches_loops_and_unreachable_reads() {
        let wat = r#"(module
            (global $x (mut i32) (i32.const 0))
            (func $reader) (func $producer)
            (func $run (param $c i32)
                (global.get $x) drop
                (block $exit (loop $again
                    (if (local.get $c) (then (call $producer))
                        (else (global.set $x (i32.const 1))))
                    (call $reader) (global.get $x) drop
                    (br_if $again (local.get $c))
                    (br_table $exit $again (local.get $c))))
                (return) (call $reader) (global.get $x) drop))"#;
        let buffer = parser::ParseBuffer::new(wat).unwrap();
        let Wat::Module(module) = parser::parse::<Wat>(&buffer).unwrap() else { unreachable!() };
        let ModuleKind::Text(fields) = &module.kind else { unreachable!() };
        let graph = Graph::new(fields).unwrap();
        let ops = body(fields, &graph.functions[graph.function_ids["run"]]);
        let edges = control(ops).unwrap();
        let index = AccessIndex::new(ops, &edges, &graph);
        let slot = graph.slot_ids["x"];
        let reader = graph.function_ids["reader"];
        let producer = graph.function_ids["producer"];
        let context = Context { receivers: HashSet::from([producer]), getters: HashSet::from([reader]) };
        assert!(!index.initialized(slot, &context, Some(producer), None));
        assert!(index.initialized(slot, &context, Some(producer), Some(0)));
        assert!(!index.initialized(slot, &context, None, Some(0)));

        // Move one or two writes and a read to every instruction in this CFG.
        // The forward walk serves as an independent oracle for the block index.
        let context = Context { receivers: HashSet::new(), getters: HashSet::new() };
        let mut index = index;
        for read in 0..ops.len() {
            index.reads.insert(slot, vec![read]);
            for first in 0..ops.len() {
                for second in first..ops.len() {
                    if read == first || read == second { continue; }
                    index.writes.insert(slot, vec![first, second]);
                    let mut pending = vec![0];
                    let mut seen = vec![false; ops.len()];
                    while let Some(pos) = pending.pop() {
                        if pos < ops.len() && !std::mem::replace(&mut seen[pos], true)
                            && pos != first && pos != second {
                            pending.extend(edges.targets(pos));
                        }
                    }
                    assert_eq!(index.initialized(slot, &context, None, None), !seen[read],
                        "read at {read}, writes at {first} and {second}");
                }
            }
        }
    }
}
