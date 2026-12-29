//! Prove request-wide call and assignment properties through private callees.
use super::{body, flow, Control, Graph, I, Index, ModuleField};
mod reuse;
pub(crate) use reuse::Proofs;

// Each lane is a four-bit set of possible states for one proof. Combining
// lanes lets a single traversal follow the same paths for independent slots.
// Masks are repeated so no transition can carry into the next proof.
const LANES: usize = 16;
const UNSEEN: u64 = 0x1111_1111_1111_1111;
const READ: u64 = UNSEEN << 1;
const WRITTEN_AFTER_READ: u64 = UNSEEN << 2;
const FAILED: u64 = UNSEEN << 3;
const UNCHANGED: [u64; 3] = [UNSEEN, READ, WRITTEN_AFTER_READ];

fn lane(index: usize) -> u64 { 0xf << (4 * index) }

#[derive(Clone, Copy)]
enum Event {
    None,
    Call(u32),
    Write(u32),
}

struct Function {
    edges: std::rc::Rc<Control>,
    events: Vec<Event>,
}

pub(super) struct RequestPaths {
    // Functions outside the closed request order have no rank.
    rank: Vec<Option<usize>>,
    order: Vec<usize>,
    visited: Vec<u64>,
    reads: Vec<u64>,
    writes: Vec<u64>,
    relevant: Vec<usize>,
    summaries: Vec<[u64; 3]>,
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
    fn new(ops: &[I<'_>], graph: &Graph<'_>, id: usize) -> Option<Self> {
        let edges = graph.functions[id].edges(ops)?;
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
        &self, initial: u64, writes: &[u64], summaries: &[[u64; 3]],
    ) -> u64 {
        let end = self.events.len();
        let mut seen = vec![0; end + 1];
        let mut pending = vec![(0, initial)];
        let mut outcomes = initial & FAILED;
        while let Some((pos, states)) = pending.pop() {
            let states = states & !seen[pos] & !((outcomes & FAILED) >> 3).wrapping_mul(15);
            if states == 0 { continue; }
            seen[pos] |= states;
            if pos == end {
                outcomes |= states;
                continue;
            }
            let states = match self.events[pos] {
                Event::Call(callee) => {
                    let exits = summaries[callee as usize];
                    if exits == UNCHANGED { states } else {
                        // Broadcast each input bit to the four bits of its lane.
                        ((states & UNSEEN) * 15 & exits[0])
                            | (((states & READ) >> 1) * 15 & exits[1])
                            | (((states & WRITTEN_AFTER_READ) >> 2) * 15 & exits[2])
                    }
                }
                Event::Write(slot) => {
                    let dirty = writes[slot as usize] & states & READ;
                    (states ^ dirty) | (dirty << 1)
                }
                Event::None => states,
            };
            // A violation counts even on a path that never returns.
            outcomes |= states & FAILED;
            let states = states & !FAILED;
            if states != 0 {
                pending.extend(self.edges.targets(pos).map(|next| (next, states)));
            }
        }
        outcomes
    }
}

// For activation counts we need only the existence of a read and of a
// second read. Keep one bit per query, instead of computing the three
// transfer rows needed for arbitrary reads and writes. A non-returning
// branch can witness a violation but cannot carry a read to its caller.
#[derive(Clone, Copy, Default)]
struct Visits {
    returns: u64,
    read: u64,
    carried: u64,
    twice: u64,
}

#[derive(Default)]
struct Work {
    seen: Vec<(u64, u64)>,
    pending: Vec<(usize, u64, u64)>,
}

impl Function {
    fn visits(&self, active: u64, read: u64, calls: &[Visits], work: &mut Work) -> Visits {
        let end = self.events.len();
        work.seen.clear();
        work.seen.resize(end + 1, (0, 0));
        work.pending.push((0, active, read & active));
        let mut result = Visits { returns: !active, read: read & active, ..Default::default() };
        while let Some((pos, paths, carried)) = work.pending.pop() {
            let (seen, known) = &mut work.seen[pos];
            let mut carried = carried & !*known;
            let mut paths = (paths & !*seen) | carried;
            if paths == 0 { continue; }
            *known |= carried;
            *seen |= paths;
            if pos == end {
                result.returns |= paths;
                result.carried |= carried;
                continue;
            }
            if let Event::Call(id) = self.events[pos] {
                let next = calls[id as usize];
                result.twice |= (paths & next.twice) | (carried & next.read);
                result.read |= paths & next.read;
                carried = (carried & next.returns) | (paths & next.carried);
                paths &= next.returns;
            }
            if paths != 0 {
                work.pending.extend(self.edges.targets(pos).map(|next| (next, paths, carried)));
            }
        }
        result
    }
}

impl RequestPaths {
    pub(super) fn new(
        fields: &[ModuleField<'_>], graph: &Graph<'_>, owned: &[bool], called_once: &[bool],
    ) -> Option<Self> {
        let root = graph.functions.iter().enumerate().position(|(id, f)| owned[id] && f.exported)?;
        let mut rank = vec![None; owned.len()];
        let order = flow::order(graph, owned, root);
        for (position, &id) in order.iter().enumerate() {
            rank[id] = Some(position);
        }
        let mut functions: Vec<_> = (0..owned.len()).map(|_| None).collect();
        let mut writers = vec![Vec::new(); graph.slots.len()];
        // Use the graph's complete writer index, including writers outside
        // the closed request. Such a writer invalidates only its own queries.
        for &(slot, writer) in &graph.earlier_writers {
            writers[slot].push(writer);
        }
        for (slot, info) in graph.slots.iter().enumerate() {
            writers[slot].extend(info.owner);
        }
        for (id, info) in graph.functions.iter().enumerate() {
            if owned[id] {
                functions[id] = Some(Function::new(body(fields, info), graph, id)?);
            }
        }
        let once = called_once.iter().map(|&known| known.then_some(true)).collect();
        Some(Self {
            rank, order, root, functions, writers, once, visited: vec![0; owned.len()],
            reads: vec![0; owned.len()], writes: vec![0; graph.slots.len()],
            relevant: Vec::new(), summaries: vec![UNCHANGED; owned.len()],
        })
    }

    pub(super) fn prepare_once(&mut self, graph: &Graph<'_>, mut ids: Vec<usize>) {
        ids.sort_unstable();
        ids.dedup();
        ids.retain(|&id| self.once[id].is_none());
        if ids.is_empty() { return; }
        let identity = Visits { returns: !0, ..Default::default() };
        let mut calls = vec![identity; graph.functions.len()];
        let mut work = Work::default();
        // order admits a callee only after *all* its callers. Walk it
        // backwards once for a batch: when we visit a function we know
        // both the full set of active lanes and all callee summaries.
        // Unranked readers (cycles or callers outside the region) fail.
        for batch in ids.chunks(u64::BITS as usize) {
            self.clear_batch();
            for (i, &id) in batch.iter().enumerate() {
                if self.rank[id].is_some() {
                    self.reads[id] = 1 << i;
                    self.visited[id] = 1 << i;
                }
            }
            for &id in self.order.iter().rev() {
                let active = self.visited[id];
                if active == 0 { continue; }
                self.relevant.push(id);
                calls[id] = self.functions[id].as_ref().unwrap().visits(active, self.reads[id], &calls, &mut work);
                if id != self.root {
                    for &caller in &graph.functions[id].callers {
                        self.visited[caller] |= active;
                    }
                }
            }
            let valid = self.visited[self.root];
            let passed = valid & !calls[self.root].twice;
            for &id in &self.relevant { calls[id] = identity; }
            for (i, &id) in batch.iter().enumerate() {
                self.once[id] = Some(passed & (1 << i) != 0);
            }
        }
    }

    pub(super) fn at_most_once(&mut self, graph: &Graph<'_>, function: usize) -> bool {
        if let Some(proven) = self.once[function] { return proven; }
        let proven = self.proves(graph, Query::Once(function));
        self.once[function] = Some(proven);
        proven
    }

    pub(super) fn stable_reads(&mut self, graph: &Graph<'_>, queries: &[(usize, usize)], redundant: &mut [bool]) {
        for batch in queries.chunks(LANES) {
            let passed = self.batch(graph, batch.iter().map(|&(reader, slot)| Query::Stable { reader, slot }));
            for (i, &(reader, _)) in batch.iter().enumerate() {
                redundant[reader] = passed & lane(i) != 0;
            }
        }
    }

    #[cfg(test)]
    fn stable_read(&mut self, graph: &Graph<'_>, reader: usize, slot: usize) -> bool {
        self.proves(graph, Query::Stable { reader, slot })
    }

    fn proves(&mut self, graph: &Graph<'_>, query: Query) -> bool {
        self.batch(graph, [query]) & 1 != 0
    }

    // Mark all ancestors of the reader and any writers already in pending.
    // A caller outside the analyzed region invalidates just this query.
    fn mark_callers(&mut self, graph: &Graph<'_>, reader: usize, mask: u64, pending: &mut Vec<usize>) -> u64 {
        self.reads[reader] |= mask;
        pending.push(reader);
        while let Some(id) = pending.pop() {
            if self.visited[id] & mask != 0 { continue; }
            if self.visited[id] == 0 { self.relevant.push(id); }
            self.visited[id] |= mask;
            if self.rank[id].is_none() {
                pending.clear();
                return 0;
            }
            if id != self.root { pending.extend(&graph.functions[id].callers); }
        }
        mask
    }

    fn clear_batch(&mut self) {
        for id in self.relevant.drain(..) {
            self.visited[id] = 0;
            self.reads[id] = 0;
            self.summaries[id] = UNCHANGED;
        }
    }

    fn batch(&mut self, graph: &Graph<'_>, queries: impl IntoIterator<Item = Query>) -> u64 {
        self.clear_batch();
        let mut pending = Vec::new();
        let mut written = Vec::new();
        let mut valid = 0;
        let mut once = 0;
        for (i, query) in queries.into_iter().enumerate() {
            let mask = lane(i);
            let reader = query.reader();
            match query {
                Query::Once(_) => once |= mask,
                Query::Stable { slot, .. } => {
                    self.writes[slot] |= mask;
                    written.push(slot);
                    pending.extend(&self.writers[slot]);
                }
            }
            valid |= self.mark_callers(graph, reader, mask, &mut pending);
        }
        valid &= self.visited[self.root];
        self.relevant.sort_unstable_by_key(|&id| std::cmp::Reverse(self.rank[id]));
        for &id in &self.relevant {
            let active = self.visited[id] & valid;
            if active == 0 { continue; }
            let function = self.functions[id].as_ref().unwrap();
            let read = self.reads[id];
            let on_read = [READ, (READ & !once) | (FAILED & once), FAILED];
            // A function outside a lane's caller closure must act as identity
            // for that lane, even if it cannot return normally.
            self.summaries[id] = std::array::from_fn(|i| {
                let entry = ((UNCHANGED[i] & !read) | (on_read[i] & read)) & active;
                (UNCHANGED[i] & !active) | function.outcomes(entry, &self.writes, &self.summaries)
            });
        }
        for slot in written { self.writes[slot] = 0; }
        valid & UNSEEN & !(self.summaries[self.root][0] >> 3)
    }
}

/// Two mutually exclusive callers of a shared continuation can still
/// execute its body at most once per request. Prove that at join points
/// before allocating caches, then propagate the proof through the callees
/// that only this activation can reach.
pub(super) fn shared_activations(
    fields: &[ModuleField<'_>], graph: &Graph<'_>, owned: &[bool], once: &mut [bool], proofs: Option<&mut Proofs>,
) {
    let mut joins: Vec<_> = graph.functions.iter().enumerate().filter_map(|(id, f)| {
        (owned[id] && !once[id] && f.callers.iter().any(|&p| p != f.callers[0])).then_some(id)
    }).collect();
    if joins.is_empty() { return; }
    let Some(mut paths) = RequestPaths::new(fields, graph, owned, once) else { return };
    // Only calls are observable for activation counts. In particular,
    // an inserted scalar calculation does not invalidate a path proof.
    for function in paths.functions.iter_mut().flatten() {
        if function.events.len() > 2 {
            let edges = function.edges.project(&mut function.events, |e| matches!(e, Event::Call(_)));
            function.edges = std::rc::Rc::new(edges);
        }
    }
    if let Some(proofs) = proofs {
        proofs.prepare(&mut paths, graph, &joins);
    } else {
        paths.prepare_once(graph, joins.clone());
    }
    joins.retain(|&id| paths.at_most_once(graph, id));
    for &id in &joins { once[id] = true; }
    while let Some(id) = joins.pop() {
        let f = &graph.functions[id];
        for &child in f.exclusive(body(fields, f), graph) {
            if owned[child] && !once[child] && graph.functions[child].callers.iter().all(|&p| p == id) {
                once[child] = true;
                joins.push(child);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wast::{core::ModuleKind, parser, Wat};

    #[test]
    fn whole_batches_match_individual_proofs_on_shared_and_nonreturning_paths() {
        use std::fmt::Write;
        let mut source = String::from("(module (global $used (mut i32) (i32.const 0))");
        for i in 0..130 {
            write!(source, " (func $f{i})").unwrap();
        }
        source.push_str(" (func $stop (call $f63) unreachable)
            (func $request (export \"wit_call\") (param $x i32) (result i32 i32 i32)
             (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
             (global.set $used (i32.const 1))
             (if (local.get $x) (then (call $stop)) (else (call $f64)))
             (call $f63) (call $f64)
             (loop $repeat (call $f127) (br_if $repeat (local.get $x)))");
        for i in 0..130 {
            if matches!(i, 63 | 64 | 127) { continue; }
            write!(source, " (call $f{i})").unwrap();
            if i % 3 == 0 { write!(source, " (call $f{i})").unwrap(); }
        }
        source.push_str(" (i32.const 0) (i32.const 0) (i32.const 0)))");
        let buf = parser::ParseBuffer::new(&source).unwrap();
        let Wat::Module(module) = parser::parse::<Wat>(&buf).unwrap() else { unreachable!() };
        let ModuleKind::Text(fields) = &module.kind else { unreachable!() };
        let graph = Graph::new(fields).unwrap();
        let cyclic = super::super::recursive(&graph.functions);
        let (owned, _, _) = super::super::request_activations(fields, &graph, &cyclic);
        let mut paths = RequestPaths::new(fields, &graph, &owned, &vec![false; owned.len()]).unwrap();
        paths.prepare_once(&graph, (0..130).rev().collect());
        for id in 0..130 {
            let expected = paths.proves(&graph, Query::Once(id));
            assert_eq!(paths.once[id], Some(expected), "function {id}");
        }
        assert!(paths.at_most_once(&graph, 63));
        assert!(!paths.at_most_once(&graph, 64));
        assert!(!paths.at_most_once(&graph, 127));
    }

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
        let cases = [
            (Query::Once(once), true),
            (Query::Stable { reader: read, slot: graph.slot_ids["changing"] }, false),
            (Query::Once(read), false),
            (Query::Stable { reader: read, slot: graph.slot_ids["external"] }, false),
            (Query::Once(change), true),
            (Query::Stable { reader: read, slot: graph.slot_ids["input"] }, true),
        ];
        // Rotate successes and failures through every lane, including the
        // top four bits. Several queries share the same reader and writers.
        for offset in 0..cases.len() {
            let batch: [_; LANES] = std::array::from_fn(|i| cases[(i + offset) % cases.len()]);
            let passed = paths.batch(&graph, batch.iter().map(|&(query, _)| query));
            for (i, (_, expected)) in batch.into_iter().enumerate() {
                assert_eq!(passed & lane(i) != 0, expected, "lane {i}, offset {offset}");
            }
        }
        for _ in 0..2 {
            assert!(!paths.proves(&graph, Query::Once(read)));
            assert!(!paths.stable_read(&graph, read, graph.slot_ids["external"]));
            assert!(paths.proves(&graph, Query::Once(change)));
            assert!(paths.stable_read(&graph, read, graph.slot_ids["input"]));
        }
    }
}
