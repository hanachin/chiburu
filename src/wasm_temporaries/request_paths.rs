//! Prove request-wide call and assignment properties through private callees.
use super::{body, control::with_normal_exits, flow, Control, Graph, I, Index, ModuleField};

const UNSEEN: u8 = 1;
const READ: u8 = 2;
const WRITTEN_AFTER_READ: u8 = 4;
const FAILED: u8 = 8;
const UNCHANGED: [u8; 3] = [UNSEEN, READ, WRITTEN_AFTER_READ];

#[derive(Clone, Copy)]
enum Event {
    None,
    Call(u32),
    Write(u32),
}

struct Function {
    edges: Control,
    events: Vec<Event>,
}

pub(super) struct RequestPaths {
    // Functions outside the closed request order have no rank.
    rank: Vec<Option<usize>>,
    visited: Vec<bool>,
    relevant: Vec<usize>,
    summaries: Vec<[u8; 3]>,
    root: usize,
    functions: Vec<Option<Function>>,
    writers: Vec<Vec<usize>>,
    once: Vec<Option<bool>>,
}

#[derive(Clone, Copy)]
enum Query {
    Once(usize),
    Stable { reader: usize, slot: usize },
}

impl Query {
    fn reader(self) -> usize {
        match self {
            Self::Once(reader) | Self::Stable { reader, .. } => reader,
        }
    }
}

impl Function {
    fn new(ops: &[I<'_>], graph: &Graph<'_>) -> Option<Self> {
        let edges = with_normal_exits(ops)?;
        u32::try_from(graph.functions.len()).ok()?;
        u32::try_from(graph.slots.len()).ok()?;
        let events = ops.iter().map(|op| {
            match op {
                I::call(Index::Id(name)) | I::return_call(Index::Id(name)) =>
                    graph.function_ids.get(name.name()).map_or(Event::None, |&id| Event::Call(id as u32)),
                I::global_set(Index::Id(name)) =>
                    graph.slot_ids.get(name.name()).map_or(Event::None, |&slot| Event::Write(slot as u32)),
                _ => Event::None,
            }
        }).collect();
        Some(Self { edges, events })
    }

    fn outcomes(
        &self, initial: u8, write: Option<usize>, summaries: &[[u8; 3]],
    ) -> u8 {
        let end = self.events.len();
        let mut seen = vec![0; end + 1];
        let mut pending = vec![(0, initial)];
        let mut outcomes = 0;
        while let Some((pos, states)) = pending.pop() {
            let states = states & !seen[pos];
            if states == 0 { continue; }
            seen[pos] |= states;
            if pos == end {
                outcomes |= states;
                continue;
            }
            let states = match self.events[pos] {
                Event::Call(callee) => UNCHANGED.iter().zip(summaries[callee as usize]).fold(
                    0, |after, (&entry, exit)| if states & entry != 0 { after | exit } else { after },
                ),
                Event::Write(slot) if write == Some(slot as usize) && states & READ != 0 =>
                    (states & !READ) | WRITTEN_AFTER_READ,
                _ => states,
            };
            // Record violations even when the remaining path never returns.
            if states & FAILED != 0 { return FAILED; }
            if states != 0 {
                pending.extend(self.edges.targets(pos).map(|next| (next, states)));
            }
        }
        outcomes
    }
}

impl RequestPaths {
    pub(super) fn new(
        fields: &[ModuleField<'_>], graph: &Graph<'_>, owned: &[bool], called_once: &[bool],
    ) -> Option<Self> {
        let root = graph.functions.iter().enumerate().position(|(id, f)| owned[id] && f.exported)?;
        let mut rank = vec![None; owned.len()];
        for (position, id) in flow::order(graph, owned, root).into_iter().enumerate() {
            rank[id] = Some(position);
        }
        let mut functions: Vec<_> = (0..owned.len()).map(|_| None).collect();
        let mut writers = vec![Vec::new(); graph.slots.len()];
        for (id, info) in graph.functions.iter().enumerate() {
            let ops = body(fields, info);
            // Track all writers, including functions outside the closed request.
            for op in ops {
                if let I::global_set(Index::Id(name)) = op {
                    if let Some(&slot) = graph.slot_ids.get(name.name()) {
                        if writers[slot].last() != Some(&id) {
                            writers[slot].push(id);
                        }
                    }
                }
            }
            if owned[id] {
                functions[id] = Some(Function::new(ops, graph)?);
            }
        }
        let once = called_once.iter().map(|&known| known.then_some(true)).collect();
        Some(Self {
            rank, root, functions, writers, once, visited: vec![false; owned.len()],
            relevant: Vec::new(), summaries: vec![UNCHANGED; owned.len()],
        })
    }

    pub(super) fn at_most_once(&mut self, graph: &Graph<'_>, function: usize) -> bool {
        if let Some(proven) = self.once[function] { return proven; }
        let proven = self.proves(graph, Query::Once(function));
        self.once[function] = Some(proven);
        proven
    }

    pub(super) fn stable_read(&mut self, graph: &Graph<'_>, reader: usize, slot: usize) -> bool {
        self.proves(graph, Query::Stable { reader, slot })
    }

    fn proves(&mut self, graph: &Graph<'_>, query: Query) -> bool {
        let reader = query.reader();
        let (write, writers, on_read) = match query {
            Query::Once(_) => (None, &[][..], [READ, FAILED, FAILED]),
            Query::Stable { slot, .. } =>
                (Some(slot), self.writers[slot].as_slice(), [READ, READ, FAILED]),
        };
        // Retire only the previous query's entries, including any left by an early exit.
        // All other callees retain the identity transfer in summaries.
        for id in self.relevant.drain(..) {
            self.visited[id] = false;
            self.summaries[id] = UNCHANGED;
        }
        let mut pending = Vec::from(writers);
        pending.push(reader);
        while let Some(id) = pending.pop() {
            if self.rank[id].is_none() { return false; }
            if !std::mem::replace(&mut self.visited[id], true) {
                self.relevant.push(id);
                if id != self.root {
                    pending.extend(&graph.functions[id].callers);
                }
            }
        }
        if !self.visited[self.root] { return false; }
        // Evaluate only this query's caller closure, callees before callers.
        self.relevant.sort_unstable_by_key(|&id| std::cmp::Reverse(self.rank[id]));
        for &id in &self.relevant {
            let function = self.functions[id].as_ref().unwrap();
            let entries = if id == reader { on_read } else { UNCHANGED };
            self.summaries[id] = entries.map(|state| {
                if state == FAILED { FAILED } else { function.outcomes(state, write, &self.summaries) }
            });
        }
        self.summaries[self.root][0] & FAILED == 0
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wast::{core::ModuleKind, parser, Wat};

    #[test]
    fn checks_mutually_exclusive_calls_and_writes_across_functions() {
        let source = r#"(module
          (global $used (mut i32) (i32.const 0))
          (global $input (mut i32) (i32.const 0))
          (global $changing (mut i32) (i32.const 0))
          (global $external (mut i32) (i32.const 0))
          (func $once)
          (func $read)
          (func (export "change") (global.set $external (i32.const 3)))
          (func $change (global.set $changing (i32.const 2)))
          (func $left
            (global.set $input (i32.const 10))
            (call $once) (call $read) (call $change))
          (func $right
            (global.set $input (i32.const 11))
            (call $once) (call $read))
          (func $request (export "wit_call") (param $mode i32) (result i32 i32 i32)
            (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
            (global.set $used (i32.const 1))
            (if (local.get $mode) (then (call $left)) (else (call $right)))
            (call $read) (i32.const 0) (i32.const 0) (i32.const 0)))"#;
        let buffer = parser::ParseBuffer::new(source).unwrap();
        let wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &wat else { unreachable!() };
        let ModuleKind::Text(fields) = &module.kind else { unreachable!() };
        let graph = Graph::new(fields).unwrap();
        let cyclic = super::super::recursive(&graph.functions);
        let (owned, called_once, _) = super::super::request_activations(fields, &graph, &cyclic);
        let mut paths = RequestPaths::new(fields, &graph, &owned, &called_once).unwrap();
        let once = graph.function_ids["once"];
        let read = graph.function_ids["read"];
        assert!(!called_once[once]);
        assert!(paths.at_most_once(&graph, once));
        assert!(!paths.at_most_once(&graph, read));
        assert!(paths.stable_read(&graph, read, graph.slot_ids["input"]));
        assert!(!paths.stable_read(&graph, read, graph.slot_ids["changing"]));
        assert!(!paths.stable_read(&graph, read, graph.slot_ids["external"]));
        // A failing reader and an out-of-region writer must not poison later queries.
        let change = graph.function_ids["change"];
        for _ in 0..2 {
            assert!(!paths.proves(&graph, Query::Once(read)));
            assert!(!paths.stable_read(&graph, read, graph.slot_ids["external"]));
            assert!(paths.proves(&graph, Query::Once(change)));
            assert!(paths.stable_read(&graph, read, graph.slot_ids["input"]));
        }
    }
}
