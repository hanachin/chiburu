//! Replace a saved Host slot with a private helper result and an activation local.
use super::{activation_slots, body, context, control, status_paths, Control, Graph, I, Index, ModuleField, Report, Transfers, ValType};
use std::collections::BTreeSet;

fn host_helper(slot: &str) -> Option<&str> {
    let (helper, _) = slot.split_once('_')?;
    let event = helper.strip_prefix('h')?;
    (!event.is_empty() && event.bytes().all(|byte| byte.is_ascii_digit())).then_some(helper)
}

// Find the statuses returned on paths that leave the slot untouched.
// Only follow normal, explicit returns or a constant fallthrough status.
fn unwritten_statuses(ops: &[I<'_>], name: &str) -> Option<Vec<i32>> {
    let edges = control(ops)?;
    if ops.is_empty() || ops.iter().enumerate().any(|(i, op)| {
        matches!(op, I::return_call(_)) ||
            (matches!(op, I::br(_) | I::br_if(_) | I::br_table(_)) && edges.targets(i).any(|next| next == ops.len()))
    }) {
        return None;
    }
    let predecessors = edges.predecessors();
    let mut statuses = BTreeSet::new();
    let mut seen = vec![false; ops.len()];
    let mut pending = vec![0];
    while let Some(pos) = pending.pop() {
        if std::mem::replace(&mut seen[pos], true) { continue; }
        if matches!(&ops[pos], I::global_set(Index::Id(id)) if id.name() == name) { continue; }
        if matches!(ops[pos], I::return_) {
            if pos == 0 || !predecessors.targets(pos).eq(std::iter::once(pos - 1)) { return None; }
            let I::i32_const(value) = ops[pos - 1] else { return None; };
            statuses.insert(value);
            continue;
        }
        for next in edges.targets(pos) {
            if next == ops.len() {
                let I::i32_const(value) = ops[pos] else { return None; };
                statuses.insert(value);
            } else {
                pending.push(next);
            }
        }
    }
    Some(statuses.into_iter().collect())
}

fn repeats(edges: &Control, call: usize) -> bool {
    let mut seen = vec![false; edges.len()];
    let mut pending = edges.targets(call).collect::<Vec<_>>();
    while let Some(pos) = pending.pop() {
        if pos == call { return true; }
        if pos < edges.len() && !std::mem::replace(&mut seen[pos], true) {
            pending.extend(edges.targets(pos));
        }
    }
    false
}

pub(super) fn transport(
    fields: &[ModuleField<'_>], graph: &Graph<'_>, request_guard: Option<usize>, plans: &mut [Transfers],
    getters: &mut [Option<usize>], promoted: &mut [bool], removed: &mut [bool], report: &mut Report,
) {
    let Some(entry) = request_guard.and_then(|guard| graph.slots[guard].owner) else { return; };
    let mut unguarded = vec![false; graph.functions.len()];
    let mut pending: Vec<_> = graph.functions.iter().enumerate().filter_map(|(id, function)|
        (function.exported && id != entry).then_some(id)).collect();
    while let Some(id) = pending.pop() {
        if id != entry && !std::mem::replace(&mut unguarded[id], true) {
            pending.extend(&graph.functions[id].calls);
        }
    }
    for (owner, function) in graph.functions.iter().enumerate() {
        if unguarded[owner] || function.exported { continue; }
        let ops = body(fields, function);
        if !ops.chunks_exact(2).map_while(|pair| match pair {
            [I::global_get(Index::Id(id)), I::local_set(Index::Id(_))] => Some(id.name()),
            _ => None,
        }).any(|name| host_helper(name).is_some()) { continue; }
        let Some(edges) = control(ops) else { continue; };
        let mut saves: Vec<_> = activation_slots(ops, &edges).into_iter().collect();
        saves.sort_unstable_by_key(|(_, locations)| locations[0]);
        for (name, locations) in saves {
            let Some((&slot, &writer)) = graph.slot_ids.get(name).zip(host_helper(name)
                .and_then(|helper| graph.function_ids.get(helper))) else { continue; };
            let value = &graph.slots[slot];
            let helper = &graph.functions[writer];
            if promoted[slot] || writer == owner || helper.exported || helper.explicit_type
                || helper.callers.as_slice() != [owner] || helper.declared.contains(&name)
            { continue; }
            let writer_ops = body(fields, helper);
            let writes = writer_ops.iter().filter(|op| matches!(op, I::global_set(Index::Id(id)) if id.name() == name)).count();
            if writes == 0 || value.writes != writes + 1 { continue; } // The only other write is the restore.
            let Some(context) = context(graph, slot, owner, Some(writer)) else { continue; };
            let observed = value.reads.len() > 1; // The save itself is also recorded as a read.
            if observed {
                if function.declared.contains(&name) { continue; }
                let ModuleField::Func(definition) = &fields[helper.field] else { unreachable!() };
                if definition.ty.inline.as_ref().is_none_or(|ty| ty.results.as_ref() != [ValType::I32]) { continue; }
                let Some(call) = ops.iter().position(|op| matches!(op, I::call(Index::Id(id))
                    if graph.function_ids.get(id.name()) == Some(&writer))) else { continue; };
                let Some(I::local_set(Index::Id(status))) = ops.get(call + 1) else { continue; };
                if repeats(&edges, call) { continue; }
                let Some(statuses) = unwritten_statuses(writer_ops, name) else { continue; };
                let read = |pos| match &ops[pos] {
                    I::global_get(Index::Id(id)) if id.name() == name && pos != locations[0] => Some(false),
                    I::call(Index::Id(id)) | I::return_call(Index::Id(id)) if graph.function_ids.get(id.name())
                        .is_some_and(|&callee| context.reads_at(callee)) => Some(false),
                    _ => None,
                };
                if !status_paths::initialized(ops, &edges, status.name(), Some((call + 1, &statuses)), read) {
                    continue;
                }
                plans[owner].locals.push(slot);
                plans[writer].results.push(slot);
                report.returned_slots += 1;
            }
            plans[writer].locals.push(slot);
            plans[owner].removed_instructions.extend(locations);
            promoted[slot] = true;
            removed[value.field] = true;
            report.local_slots += 1;
            report.activation_local_slots += 1;
            report.passed_slots += usize::from(!context.receivers.is_empty() || !context.getters.is_empty());
            report.added_parameters += context.receivers.len();
            report.inlined_getters += context.getters.len();
            for receiver in context.receivers {
                plans[receiver].params.push(slot);
            }
            for reader in context.getters {
                getters[reader] = Some(slot);
                removed[graph.functions[reader].field] = true;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use wast::{core::ModuleKind, parser, Wat};

    #[test]
    fn returns_host_values_only_when_the_activation_writes_before_reading() {
        for (read_status, localized) in [(1, 1), (0, 0)] {
            let source = format!(r#"(module
                (global $used (mut i32) (i32.const 0))
                (global $h7_error (mut i32) (i32.const 0))
                (func $h7 (param $depth i32) (result i32)
                    (if (local.get $depth) (then
                        (global.set $h7_error (local.get $depth))
                        (return (i32.const 1))))
                    (i32.const 0))
                (func $native (param $depth i32) (result i32 i32)
                    (local $saved i32) (local $s i32) (local $status i32) (local $value i32)
                    (local.set $saved (global.get $h7_error))
                    (block $native_done
                        (local.set $s (call $h7 (local.get $depth)))
                        (if (local.get $depth) (then
                            (call $native (i32.sub (local.get $depth) (i32.const 1)))
                            (drop) (drop)))
                        (if (i32.eq (local.get $s) (i32.const {read_status}))
                            (then (local.set $value (global.get $h7_error)))))
                    (global.set $h7_error (local.get $saved))
                    (local.get $status) (local.get $value))
                (func (export "wit_call") (param $depth i32) (result i32 i32 i32)
                    (if (global.get $used)
                        (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
                    (global.set $used (i32.const 1))
                    (call $native (local.get $depth)) (i32.const 0)))"#);
            let buffer = parser::ParseBuffer::new(&source).unwrap();
            let mut wat = parser::parse::<Wat>(&buffer).unwrap();
            let Wat::Module(module) = &mut wat else { panic!("expected core Wasm module") };
            let ModuleKind::Text(fields) = &mut module.kind else { panic!("expected a text module") };
            let report = super::super::localize(fields);
            assert_eq!(report.activation_local_slots, localized);
            assert_eq!(report.returned_slots, localized);
            wasmparser::Validator::new().validate_all(&wat.encode().unwrap()).unwrap();
        }
    }
}
