//! Carry a private call result through locals, parameters and result tuples.
use super::{body, Control, Graph, I, Index, ModuleField, Report, Transfers};
use std::collections::HashMap;

#[derive(Clone, Copy, Default)]
struct Effect {
    reads_input: bool,
    writes: bool,
    preserves_input: bool,
}

struct Flow {
    edges: std::rc::Rc<Control>,
    predecessors: Control,
    calls: Vec<Option<usize>>,
    can_extend_result: bool,
}

impl Flow {
    fn new(ops: &[I<'_>], graph: &Graph<'_>, id: usize) -> Option<Self> {
        let edges = graph.functions[id].edges(ops)?;
        let mut calls = vec![None; ops.len()];
        let mut can_extend_result = true;
        for (pos, op) in ops.iter().enumerate() {
            match op {
                I::call(Index::Id(name)) => calls[pos] = graph.function_ids.get(name.name()).copied(),
                I::return_call(_) => return None,
                I::br(_) | I::br_if(_) | I::br_table(_) if edges.targets(pos).any(|target| target == ops.len()) => {
                    can_extend_result = false;
                }
                _ => (),
            }
        }
        let predecessors = edges.predecessors();
        Some(Self { edges, predecessors, calls, can_extend_result })
    }

    fn effect(&self, accesses: &Accesses, effects: &[Effect]) -> Effect {
        let mut effect = Effect { writes: !accesses.writes.is_empty()
            || self.calls.iter().flatten().any(|&id| effects[id].writes), ..Effect::default() };
        let mut seen = vec![false; self.edges.len()];
        let mut pending = vec![0];
        while let Some(pos) = pending.pop() {
            if pos == self.edges.len() {
                effect.preserves_input = true;
                continue;
            }
            if std::mem::replace(&mut seen[pos], true) {
                continue;
            }
            let callee = self.calls[pos].map(|id| effects[id]);
            effect.reads_input |= accesses.reads.binary_search(&pos).is_ok()
                || callee.is_some_and(|callee| callee.reads_input);
            if accesses.writes.binary_search(&pos).is_err() && callee.is_none_or(|callee| callee.preserves_input) {
                pending.extend(self.edges.targets(pos));
            }
        }
        effect
    }

    fn live(&self, accesses: &Accesses, effects: &[Effect], returned: bool) -> Vec<bool> {
        let end = self.edges.len();
        let mut pending = accesses.reads.clone();
        pending.extend(self.calls.iter().enumerate().filter_map(|(pos, callee)| {
            callee.filter(|&callee| effects[callee].reads_input).map(|_| pos)
        }));
        if returned {
            pending.push(end);
        }
        let mut live = vec![false; end + 1];
        while let Some(pos) = pending.pop() {
            if std::mem::replace(&mut live[pos], true) {
                continue;
            }
            pending.extend(self.predecessors.targets(pos).filter(|&prior| {
                accesses.writes.binary_search(&prior).is_err()
                    && self.calls[prior].is_none_or(|callee| effects[callee].preserves_input)
            }));
        }
        live
    }

    // Wasm locals start at zero. A callee needs an incoming slot only if a
    // write can precede that particular call, including on an earlier loop
    // iteration. A write within the callee first affects its successor.
    fn propagate_writes(&self, accesses: &Accesses, effects: &[Effect], incoming: bool, at_entry: &mut [bool]) {
        if incoming {
            for &callee in self.calls.iter().flatten() {
                at_entry[callee] = true;
            }
            return;
        }
        let writers = accesses.writes.iter().copied().chain(self.calls.iter().enumerate()
            .filter_map(|(pos, callee)| callee.filter(|&callee| effects[callee].writes).map(|_| pos)));
        let mut pending: Vec<_> = writers.flat_map(|pos| self.edges.targets(pos)).collect();
        if pending.is_empty() { return; }
        let mut seen = vec![false; self.edges.len()];
        while let Some(pos) = pending.pop() {
            if pos == self.edges.len() || std::mem::replace(&mut seen[pos], true) { continue; }
            if let Some(callee) = self.calls[pos] {
                at_entry[callee] = true;
            }
            pending.extend(self.edges.targets(pos));
        }
    }
}

#[derive(Default)]
struct Accesses {
    reads: Vec<usize>,
    writes: Vec<usize>,
}

fn candidate(name: &str) -> bool {
    ["hr", "native_status", "handler", "h"].iter().any(|prefix| {
        name.strip_prefix(prefix).is_some_and(|rest| rest.starts_with(|c: char| c.is_ascii_digit()))
    })
}

pub(super) fn order(graph: &Graph<'_>, region: &[bool], root: usize) -> Vec<usize> {
    let mut remaining: Vec<_> = graph.functions.iter().map(|function| function.callers.len()).collect();
    order_with_counts(graph, region, root, &mut remaining)
}

fn order_with_counts(graph: &Graph<'_>, region: &[bool], root: usize, remaining: &mut [usize]) -> Vec<usize> {
    let mut order = vec![root];
    let mut at = 0;
    while let Some(&caller) = order.get(at) {
        for &callee in &graph.functions[caller].calls {
            if region[callee] && callee != root {
                remaining[callee] -= 1;
                if remaining[callee] == 0 {
                    order.push(callee);
                }
            }
        }
        at += 1;
    }
    order
}

struct SlotPlan {
    functions: Vec<(usize, bool, bool)>,
    args: usize,
    results: usize,
}

// A failed anchor can leave a partial region. Reset its members before
// trying another anchor, without scanning the entire application per slot.
struct Scratch {
    members: Vec<usize>,
    relevant: Vec<bool>,
    remaining: Vec<usize>,
    effects: Vec<Effect>,
    returned: Vec<bool>,
    written_at_entry: Vec<bool>,
}

const UNCHANGED: Effect = Effect { reads_input: false, writes: false, preserves_input: true };

impl Scratch {
    fn new(len: usize) -> Self {
        Self {
            members: Vec::new(), relevant: vec![false; len], remaining: vec![0; len],
            effects: vec![UNCHANGED; len], returned: vec![false; len], written_at_entry: vec![false; len],
        }
    }
}

fn plan(
    graph: &Graph<'_>, cyclic: &[bool], flows: &[Option<Flow>], root: usize, starts_zero: bool,
    accesses: &[HashMap<usize, Accesses>], slot: usize, scratch: &mut Scratch,
) -> Option<SlotPlan> {
    let value = &graph.slots[slot];
    let owner = value.owner?;
    if value.shared_writer || value.reads.iter().all(|&id| id == owner) {
        return None;
    }
    let Scratch { members, relevant, remaining, effects, returned, written_at_entry } = scratch;
    for id in members.drain(..) {
        relevant[id] = false;
        effects[id] = UNCHANGED;
        returned[id] = false;
    }
    let mut pending = value.reads.clone();
    pending.push(owner);
    while let Some(id) = pending.pop() {
        if std::mem::replace(&mut relevant[id], true) {
            continue;
        }
        members.push(id);
        remaining[id] = graph.functions[id].callers.len();
        // Propagation also touches callees outside the previous region.
        written_at_entry[id] = false;
        if cyclic[id] || flows[id].is_none() || graph.functions[id].declared.contains(&value.name.name()) {
            return None;
        }
        if id != root {
            let function = &graph.functions[id];
            if function.exported || function.callers.is_empty() { return None; }
            pending.extend(&function.callers);
        }
    }
    let region = order_with_counts(graph, relevant, root, remaining);
    if region.len() != members.len() {
        return None;
    }
    let empty = Accesses::default();
    for &id in region.iter().rev() {
        effects[id] = flows[id].as_ref()?.effect(accesses[id].get(&slot).unwrap_or(&empty), effects);
    }
    if !starts_zero && effects[root].reads_input {
        return None;
    }
    // The root owns a zero-initialized local. For a reusable activation
    // the reads_input check above proved its previous value unobservable.
    let mut functions = Vec::new();
    let mut args = 0;
    let mut results = 0;
    for id in region {
        let flow = flows[id].as_ref()?;
        let access = accesses[id].get(&slot).unwrap_or(&empty);
        let live = flow.live(access, effects, returned[id]);
        let incoming = written_at_entry[id];
        let param = id != root && live[0] && incoming;
        if incoming || effects[id].writes {
            flow.propagate_writes(access, effects, incoming, written_at_entry);
        }
        if param || returned[id] {
            let function = &graph.functions[id];
            if function.exported || function.explicit_type || returned[id] && !flow.can_extend_result
            {
                return None;
            }
            if param {
                args += function.callers.len();
            }
            if returned[id] {
                results += 1;
            }
        }
        for (pos, &callee) in flow.calls.iter().enumerate() {
            if let Some(callee) = callee {
                if effects[callee].writes && flow.edges.targets(pos).any(|next| live[next]) {
                    returned[callee] = true;
                }
            }
        }
        functions.push((id, param, returned[id]));
    }
    Some(SlotPlan { functions, args, results })
}

pub(super) fn transport(
    fields: &[ModuleField<'_>], graph: &Graph<'_>, cyclic: &[bool], owned: &[bool], generated: bool, transfers: &mut [Transfers],
    promoted: &mut [bool], removed: &mut [bool], report: &mut Report,
) {
    let Some(root) = graph.functions.iter().enumerate().position(|(id, function)| owned[id] && function.exported)
        else { return };
    let mut flows: Vec<_> = (0..graph.functions.len()).map(|_| None).collect();
    let mut accesses: Vec<HashMap<usize, Accesses>> = (0..graph.functions.len()).map(|_| HashMap::new()).collect();
    let eligible = |name| generated || candidate(name);
    // A transport proof only walks the writer, readers and their callers.
    // Unrelated functions need no per-instruction graph or access index.
    let mut needed = vec![false; graph.functions.len()];
    let mut pending = Vec::new();
    for (slot, value) in graph.slots.iter().enumerate() {
        if promoted[slot] || value.shared_writer || !eligible(value.name.name()) {
            continue;
        }
        if let Some(owner) = value.owner.filter(|owner| value.reads.iter().any(|reader| reader != owner)) {
            pending.push(owner);
            pending.extend(&value.reads);
        }
    }
    while let Some(id) = pending.pop() {
        if !std::mem::replace(&mut needed[id], true) {
            pending.extend(&graph.functions[id].callers);
        }
    }
    for id in (0..graph.functions.len()).filter(|&id| needed[id] && !cyclic[id]) {
        let ops = body(fields, &graph.functions[id]);
        flows[id] = Flow::new(ops, graph, id);
        for (pos, op) in ops.iter().enumerate() {
            if let I::global_get(Index::Id(name)) | I::global_set(Index::Id(name)) = op {
                if let Some(&slot) = graph.slot_ids.get(name.name()) {
                    if !promoted[slot] && eligible(name.name()) {
                        let access = accesses[id].entry(slot).or_default();
                        let target = if matches!(op, I::global_get(_)) { &mut access.reads } else { &mut access.writes };
                        target.push(pos);
                    }
                }
            }
        }
    }
    let mut scratch = Scratch::new(graph.functions.len());
    for (slot, value) in graph.slots.iter().enumerate() {
        if promoted[slot] || value.shared_writer || !eligible(value.name.name()) {
            continue;
        }
        let Some(owner) = value.owner else { continue; };
        let mut anchors = vec![owner];
        while let Some(&last) = anchors.last() {
            let callers = &graph.functions[last].callers;
            let Some(&parent) = callers.first() else { break; };
            if callers.iter().any(|&caller| caller != parent) || cyclic[parent] || anchors.contains(&parent) {
                break;
            }
            anchors.push(parent);
        }
        if owned[owner] && !anchors.contains(&root) {
            anchors.push(root);
        }
        let Some(plan) = anchors.into_iter().find_map(|anchor| {
            plan(graph, cyclic, &flows, anchor, anchor == root, &accesses, slot, &mut scratch)
        }) else { continue; };
        for (id, param, result) in plan.functions {
            let transfer = &mut transfers[id];
            if param { transfer.params.push(slot); } else { transfer.locals.push(slot); }
            if result { transfer.results.push(slot); }
        }
        promoted[slot] = true;
        removed[value.field] = true;
        report.local_slots += 1;
        report.returned_slots += usize::from(plan.results != 0);
        report.flow_slots += 1;
        report.flow_arguments += plan.args;
        report.flow_results += plan.results;
    }
}

#[cfg(test)]
mod tests {
    use wast::{core::ModuleKind, parser, Wat};

    #[test]
    fn a_single_entry_does_not_receive_initial_zeroes_for_future_host_results() {
        let mut helpers = String::new();
        let mut dispatch = String::new();
        for index in 0..1001 {
            helpers.push_str(&format!("(global $h{index}_0 (mut i32) (i32.const 0))
                (func $write{index} (param $take i32)
                  (if (local.get $take) (then (global.set $h{index}_0 (i32.const 1)))))"));
            dispatch.push_str(&format!("(call $write{index} (local.get $take))
                (local.set $sum (i32.add (local.get $sum) (global.get $h{index}_0)))"));
        }
        let source = format!(r#"(module
            (global $used (mut i32) (i32.const 0))
            {helpers}
            (func $dispatch (param $take i32) (result i32) (local $sum i32)
              {dispatch} (local.get $sum))
            (func $route (param i32) (result i32) (call $dispatch (local.get 0)))
            (func (export "wit_call") (param i32) (result i32 i32 i32)
              (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
              (global.set $used (i32.const 1))
              (i32.const 0) (call $route (local.get 0)) (i32.const 0)))"#);
        let buffer = parser::ParseBuffer::new(&source).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { unreachable!() };
        let ModuleKind::Text(fields) = &mut module.kind else { unreachable!() };
        let report = super::super::localize_application(fields, None);
        assert_eq!(report.flow_slots, 1001);
        for (name, expected_locals) in [("route", 0), ("dispatch", 1002)] {
            let function = fields.iter().find_map(|field| match field {
                wast::core::ModuleField::Func(f) if f.id.is_some_and(|id| id.name() == name) => Some(f),
                _ => None,
            }).unwrap();
            assert_eq!(function.ty.inline.as_ref().unwrap().params.len(), 1);
            let wast::core::FuncKind::Inline { locals, .. } = &function.kind else { unreachable!() };
            assert_eq!(locals.len(), expected_locals, "{name}");
        }
        let wasm = wat.encode().unwrap();
        wasmparser::Validator::new().validate_all(&wasm).unwrap();
        if let Some(dir) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            std::fs::write(std::path::PathBuf::from(dir).join("wide-initial-zeroes.wasm"), wasm).unwrap();
        }
    }

    #[test]
    fn a_write_on_a_loop_backedge_reaches_the_next_call() {
        let source = r#"(module
            (global $used (mut i32) (i32.const 0))
            (global $h3_0 (mut i32) (i32.const 0))
            (func $step (param $value i32) (result i32)
              (global.get $h3_0) (global.set $h3_0 (local.get $value)))
            (func $repeat (result i32) (local $i i32) (local $sum i32)
              (loop $next
                (local.set $i (i32.add (local.get $i) (i32.const 7)))
                (local.set $sum (i32.add (local.get $sum) (call $step (local.get $i))))
                (br_if $next (i32.lt_u (local.get $i) (i32.const 14))))
              (i32.add (local.get $sum) (global.get $h3_0)))
            (func (export "wit_call") (result i32 i32 i32)
              (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
              (global.set $used (i32.const 1)) (i32.const 0) (call $repeat) (i32.const 0)))"#;
        let buffer = parser::ParseBuffer::new(source).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { unreachable!() };
        let ModuleKind::Text(fields) = &mut module.kind else { unreachable!() };
        let report = super::super::localize_application(fields, None);
        assert_eq!(report.flow_arguments, 1);
        let wasm = wat.encode().unwrap();
        wasmparser::Validator::new().validate_all(&wasm).unwrap();
        if let Some(dir) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            std::fs::write(std::path::PathBuf::from(dir).join("loop-carried-host-result.wasm"), wasm).unwrap();
        }
    }

    #[test]
    fn carries_optional_result_through_shared_callers() {
        let reads = "(global.get $hr42)".repeat(8);
        let adds = "i32.add ".repeat(7);
        let source = format!(r#"(module
            (global $used (mut i32) (i32.const 0))
            (global $hr42 (mut i32) (i32.const 0))
            (func $maybe_write (param $take i32) (param $value i32) (result i32 i32)
              (if (local.get $take) (then (global.set $hr42 (local.get $value))))
              (i32.const 11) (i32.const 12))
            (func $read (result i32) {reads} {adds})
            (func (export "wit_call") (param $mode i32) (result i32 i32 i32)
              (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
              (global.set $used (i32.const 1))
              (call $maybe_write (i32.and (local.get $mode) (i32.const 2)) (i32.const 12)) drop drop
              (call $maybe_write (i32.and (local.get $mode) (i32.const 1)) (i32.const 28)) drop drop
              (i32.const 0) (call $read) (i32.const 0)))"#);
        let buffer = parser::ParseBuffer::new(&source).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { unreachable!() };
        let ModuleKind::Text(fields) = &mut module.kind else { unreachable!() };
        let report = super::super::localize(fields);
        assert_eq!(report.flow_slots, 1);
        assert_eq!(report.flow_arguments, 3);
        assert_eq!(report.flow_results, 1);
        let wasm = wat.encode().unwrap();
        wasmparser::Validator::new().validate_all(&wasm).unwrap();
        if let Some(dir) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            std::fs::write(std::path::PathBuf::from(dir).join("call-result-flow.wasm"), wasm).unwrap();
        }
    }
}
