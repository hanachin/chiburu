//! A cache may outlive a call but cannot outlive the guarded request.
//! Pass its current value down to all accesses, and return updates only on
//! the paths to writers. Work on the existing graph, before rewriting calls.
use super::{Graph, Report, Transfers};
use std::collections::{BTreeSet, HashMap, VecDeque};

pub(crate) struct Scope {
    pub owner: usize,
    pub parameters: BTreeSet<usize>,
    pub results: BTreeSet<usize>,
}

/// Walk back to the nearest once-only activation dominating all accesses.
/// A closed cycle of callers is insufficient evidence of dominance: every
/// member must also be reachable from the entry. An alternate export or
/// another root on any path makes the candidate unsafe.
pub(crate) fn find<'a>(
    writers: &[usize], readers: &[usize], once: &[bool], reachable: &[bool],
    callers: impl Fn(usize) -> &'a [usize], private: impl Fn(usize) -> bool,
) -> Option<Scope> {
    let mut pending = VecDeque::from([*writers.first()?]);
    let mut seen = BTreeSet::new();
    while let Some(owner) = pending.pop_front() {
        if !seen.insert(owner) || !reachable[owner] { continue; }
        if once[owner] {
            let mut scope = Scope { owner, parameters: BTreeSet::new(), results: BTreeSet::new() };
            let mut cover = |sites: &[usize], writing: bool| {
                let mut todo = sites.to_vec();
                while let Some(id) = todo.pop() {
                    if id == owner || !scope.parameters.insert(id) { continue; }
                    if !reachable[id] || !private(id) || callers(id).is_empty() { return false; }
                    if writing { scope.results.insert(id); }
                    todo.extend(callers(id));
                }
                true
            };
            // Visit writers first: their entire caller closure returns the value.
            if cover(writers, true) && cover(readers, false) { return Some(scope); }
        }
        if private(owner) { pending.extend(callers(owner)); }
    }
    None
}

pub(super) fn transport(
    graph: &Graph<'_>, guard: usize, once: &[bool], plans: &mut [Transfers],
    promoted: &mut [bool], removed: &mut [bool], report: &mut Report,
) {
    let Some(root) = graph.slots[guard].owner else { return };
    let mut reachable = vec![false; graph.functions.len()];
    let mut pending = vec![root];
    while let Some(id) = pending.pop() {
        if !std::mem::replace(&mut reachable[id], true) {
            pending.extend(&graph.functions[id].calls);
        }
    }
    let mut shared = HashMap::<usize, Vec<usize>>::new();
    for &(slot, writer) in &graph.earlier_writers {
        shared.entry(slot).or_default().push(writer);
    }
    for (slot, value) in graph.slots.iter().enumerate() {
        if promoted[slot] || slot == guard || value.reads.is_empty()
            || crate::wasm_compact::release_globals::is_runtime_role(value.name.name())
        {
            continue;
        }
        let Some(writer) = value.owner else { continue };
        let mut writers = shared.remove(&slot).unwrap_or_default();
        writers.push(writer);
        let Some(scope) = find(&writers, &value.reads, once, &reachable,
            |id| &graph.functions[id].callers,
            |id| !graph.functions[id].exported && !graph.functions[id].explicit_type,
        ) else { continue };
        let owner = scope.owner;
        if scope.parameters.iter().chain([&owner]).any(|&id| {
            let f = &graph.functions[id];
            f.declared.contains(&value.name.name()) || f.tail_call
        }) { continue; }
        plans[owner].locals.push(slot);
        report.added_parameters += scope.parameters.len();
        report.returned_slots += usize::from(!scope.results.is_empty());
        report.request_slots += 1;
        report.local_slots += 1;
        for id in scope.parameters { plans[id].params.push(slot); }
        for id in scope.results { plans[id].request_results.push(slot); }
        promoted[slot] = true;
        removed[value.field] = true;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wast::{core::ModuleKind, parser, Wat};

    #[test]
    fn a_shared_successor_can_own_its_writers_without_threading_state_through_both_callers() {
        let source = r#"(module
            (global $used (mut i32) (i32.const 0))
            (global $slot (mut i32) (i32.const 0))
            (func $a (global.set $slot (i32.const 4)))
            (func $b (global.set $slot (i32.add (global.get $slot) (i32.const 1))))
            (func $shared (result i32) (call $a) (call $b) (global.get $slot))
            (func $left (result i32) (call $shared))
            (func $right (result i32) (call $shared))
            (func (export "wit_call") (param i32) (result i32 i32 i32)
                (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
                (global.set $used (i32.const 1))
                (if (result i32) (local.get 0) (then (call $left)) (else (call $right)))
                (i32.const 0) (i32.const 0)))"#;
        let buffer = parser::ParseBuffer::new(source).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { unreachable!() };
        let ModuleKind::Text(fields) = &mut module.kind else { unreachable!() };
        let report = super::super::localize_application(fields, None);
        assert_eq!((report.request_slots, report.added_parameters, report.forwarded_arguments), (1, 2, 2));
        wasmparser::Validator::new().validate_all(&wat.encode().unwrap()).unwrap();
    }

    #[test]
    fn request_state_crosses_branches_returns_and_repeated_calls() {
        // The call can read its own previous write, including at a loop
        // backedge. A per-call zero-initialized local would lose this state.
        let source = r#"(module
            (global $heap (mut i32) (i32.const 1024))
            (global $used (mut i32) (i32.const 0))
            (global $slot (mut i32) (i32.const 0))
            (func $step (param i32) (result i32 i32) (local i32)
                (local.set 1 (global.get $slot))
                (global.set $slot (local.get 0))
                (if (i32.eqz (local.get 1))
                    (then (br 1 (local.get 1) (i32.const 7))))
                (if (local.get 0)
                    (then (return (local.get 1) (i32.const 8))))
                (local.get 1) (i32.const 9))
            (func $run (param i32) (result i32 i32)
                (call $step (i32.const 42)) drop drop
                (call $step (local.get 0)))
            (func (export "wit_call") (param i32) (result i32 i32 i32)
                (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
                (global.set $used (i32.const 1))
                (global.get $heap) (call $run (local.get 0))))"#;
        let buffer = parser::ParseBuffer::new(source).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { unreachable!() };
        let ModuleKind::Text(fields) = &mut module.kind else { unreachable!() };
        let report = super::super::localize_application(fields, None);
        assert_eq!(report.request_slots, 1);
        // Verify the AST before encoding: no post-encoding pass gets a chance
        // to rescue an unlocalized slot or a missed update to a signature.
        let graph = Graph::new(fields).unwrap();
        assert!(!graph.slot_ids.contains_key("slot"));
        assert_eq!(graph.functions[graph.function_ids["step"]].arity, 2);
        assert_eq!(graph.functions[graph.function_ids["run"]].arity, 1);
        let wasm = wat.encode().unwrap();
        wasmparser::Validator::new().validate_all(&wasm).unwrap();
        if let Some(dir) = std::env::var_os("CHIBURU_LOCAL_GLOBALS_TEST_OUTPUT") {
            std::fs::write(std::path::PathBuf::from(dir).join("request-ast.wasm"), wasm).unwrap();
        }
    }

    #[test]
    fn shares_only_the_writer_paths_and_rejects_an_alternate_export() {
        // 0 -> 1 -> {2,3,4}, 5 -> 4. Writers 2 and 3 need results; the
        // read-only function 4 only receives the value.
        let callers = [vec![], vec![0], vec![1], vec![1], vec![1, 5], vec![0]];
        let once = [true, true, false, false, false, false];
        let scope = |export| find(&[2, 3], &[4], &once, &[true; 6], |id| &callers[id], |id| id != export);
        let plan = scope(0).unwrap();
        assert_eq!(plan.owner, 0);
        assert_eq!(plan.parameters, BTreeSet::from([1, 2, 3, 4, 5]));
        assert_eq!(plan.results, BTreeSet::from([1, 2, 3]));
        assert!(scope(5).is_none());
    }
}
