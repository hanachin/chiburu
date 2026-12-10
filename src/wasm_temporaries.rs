//! Replace private temporary globals with locals and statically supplied arguments.
//! A writer owns the slot if every read is reached through that activation and
//! every path to a read has assigned the value in that activation.
use serde::Serialize;
use std::collections::{HashMap, HashSet};
use wast::{
    core::{DataKind, ExportKind, FuncKind, GlobalKind, Instruction as I, Local, ModuleField, ValType},
    token::{Id, Index},
};

mod control;
mod flow;
mod initialization;
mod memo;
mod request_paths;
mod saved_results;
mod status_paths;

use control::{control, Control};
use initialization::AccessIndex;

#[derive(Default, Serialize)]
pub(crate) struct Report {
    local_slots: usize,
    passed_slots: usize,
    returned_slots: usize,
    activation_local_slots: usize,
    added_parameters: usize,
    forwarded_arguments: usize,
    inlined_getters: usize,
    inlined_calls: usize,
    read_before_assignment: usize,
    zero_initialized_slots: usize,
    memo_results_localized: usize,
    memo_guards_removed: usize,
    memo_redundant_guards_removed: usize,
    memo_shared_path_guards_removed: usize,
    memo_adjacent_calls_reused: usize,
    flow_slots: usize,
    flow_arguments: usize,
    flow_results: usize,
    unread_slots_removed: usize,
    unused_locals_omitted: usize,
}

struct Slot<'a> {
    name: Id<'a>,
    field: usize,
    owner: Option<usize>,
    writes: usize,
    shared_writer: bool,
    reads: Vec<usize>,
}

#[derive(Default)]
struct Function<'a> {
    field: usize,
    exported: bool,
    explicit_type: bool,
    arity: usize,
    declared: Vec<&'a str>,
    calls: Vec<usize>,
    callers: Vec<usize>,
    getter: Option<usize>,
}

struct Graph<'a> {
    slots: Vec<Slot<'a>>,
    slot_ids: HashMap<&'a str, usize>,
    functions: Vec<Function<'a>>,
    function_ids: HashMap<&'a str, usize>,
}

fn constant(value: &[I<'_>]) -> bool {
    matches!(value, [I::i32_const(_) | I::i64_const(_) | I::f32_const(_) | I::f64_const(_)])
}

impl<'a> Graph<'a> {
    fn new(fields: &[ModuleField<'a>]) -> Option<Self> {
        let mut graph = Self {
            slots: Vec::new(),
            slot_ids: HashMap::new(),
            functions: Vec::new(),
            function_ids: HashMap::new(),
        };
        let mut public_globals = HashSet::new();
        let mut public_functions = HashSet::new();
        for field in fields {
            match field {
                ModuleField::Export(export) => {
                    let Index::Id(id) = export.item else { return None };
                    match export.kind {
                        ExportKind::Global => { public_globals.insert(id.name()); }
                        ExportKind::Func => { public_functions.insert(id.name()); }
                        _ => (),
                    }
                }
                ModuleField::Table(_) | ModuleField::Elem(_) | ModuleField::Start(_)
                | ModuleField::Custom(_) | ModuleField::Tag(_) | ModuleField::Rec(_) => return None,
                ModuleField::Data(data) => {
                    if let DataKind::Active { offset, .. } = &data.kind {
                        if !constant(&offset.instrs) {
                            return None;
                        }
                    }
                }
                _ => (),
            }
        }
        for (field, definition) in fields.iter().enumerate() {
            match definition {
                ModuleField::Global(global) => {
                    let GlobalKind::Inline(init) = &global.kind else { continue };
                    if !constant(&init.instrs) {
                        return None;
                    }
                    let Some(name) = global.id else { continue };
                    if global.ty.mutable && !global.ty.shared && global.ty.ty == ValType::I32
                        && matches!(init.instrs.as_ref(), [I::i32_const(0)])
                        && global.exports.names.is_empty() && !public_globals.contains(name.name())
                    {
                        if graph.slot_ids.insert(name.name(), graph.slots.len()).is_some() {
                            return None;
                        }
                        graph.slots.push(Slot {
                            name, field, owner: None, writes: 0, shared_writer: false, reads: Vec::new(),
                        });
                    }
                }
                ModuleField::Func(function) => {
                    let FuncKind::Inline { locals, .. } = &function.kind else { continue };
                    let id = graph.functions.len();
                    if let Some(name) = function.id {
                        if graph.function_ids.insert(name.name(), id).is_some() {
                            return None;
                        }
                    }
                    let params = function.ty.inline.as_ref().map(|ty| ty.params.as_ref()).unwrap_or_default();
                    graph.functions.push(Function {
                        field,
                        exported: !function.exports.names.is_empty()
                            || function.id.is_some_and(|id| public_functions.contains(id.name())),
                        explicit_type: function.ty.index.is_some(),
                        arity: params.len(),
                        declared: params.iter().filter_map(|&(id, _, _)| id.map(|id| id.name()))
                            .chain(locals.iter().filter_map(|local| local.id.map(|id| id.name())))
                            .collect(),
                        ..Function::default()
                    });
                }
                _ => (),
            }
        }
        for id in 0..graph.functions.len() {
            let ModuleField::Func(function) = &fields[graph.functions[id].field] else { unreachable!() };
            let FuncKind::Inline { expression, locals } = &function.kind else { unreachable!() };
            for op in &expression.instrs {
                match op {
                    I::global_get(index) | I::global_set(index) => {
                        let Index::Id(name) = index else { return None };
                        if let Some(&slot) = graph.slot_ids.get(name.name()) {
                            let slot = &mut graph.slots[slot];
                            if matches!(op, I::global_get(_)) {
                                slot.reads.push(id);
                            } else {
                                slot.writes += 1;
                                slot.shared_writer |= slot.owner.replace(id).is_some_and(|owner| owner != id);
                            }
                        }
                    }
                    I::call(index) | I::return_call(index) => {
                        let Index::Id(name) = index else { return None };
                        if let Some(&target) = graph.function_ids.get(name.name()) {
                            graph.functions[id].calls.push(target);
                            graph.functions[target].callers.push(id);
                        }
                    }
                    I::call_indirect(_) | I::return_call_indirect(_) | I::ref_func(_)
                    | I::call_ref(_) | I::return_call_ref(_) | I::try_(_) | I::try_table(_)
                    | I::throw(_) | I::throw_ref | I::delegate(_) | I::rethrow(_)
                    | I::br_on_null(_) | I::br_on_non_null(_) | I::br_on_cast(_)
                    | I::br_on_cast_fail(_) => return None,
                    _ => (),
                }
            }
            let info = &mut graph.functions[id];
            if locals.is_empty() && !info.exported && !info.explicit_type
                && function.ty.inline.as_ref().is_some_and(|ty| ty.results.as_ref() == [ValType::I32])
            {
                if let [I::global_get(Index::Id(name))] = expression.instrs.as_ref() {
                    info.getter = graph.slot_ids.get(name.name()).copied();
                }
            }
        }
        Some(graph)
    }
}

fn recursive(functions: &[Function<'_>]) -> Vec<bool> {
    let count = functions.len();
    let mut seen = vec![false; count];
    let mut order = Vec::with_capacity(count);
    for root in 0..count {
        if std::mem::replace(&mut seen[root], true) {
            continue;
        }
        let mut work = vec![(root, 0)];
        while let Some((id, index)) = work.last_mut() {
            if let Some(&target) = functions[*id].calls.get(*index) {
                *index += 1;
                if !std::mem::replace(&mut seen[target], true) {
                    work.push((target, 0));
                }
            } else {
                order.push(*id);
                work.pop();
            }
        }
    }
    seen.fill(false);
    let mut cyclic = vec![false; count];
    for root in order.into_iter().rev() {
        if std::mem::replace(&mut seen[root], true) {
            continue;
        }
        let mut component = vec![root];
        let mut cursor = 0;
        while let Some(&id) = component.get(cursor) {
            cursor += 1;
            for &caller in &functions[id].callers {
                if !std::mem::replace(&mut seen[caller], true) {
                    component.push(caller);
                }
            }
        }
        if component.len() > 1 || functions[root].calls.contains(&root) {
            for id in component {
                cyclic[id] = true;
            }
        }
    }
    cyclic
}

#[derive(Default)]
struct Transfers {
    locals: Vec<usize>,
    params: Vec<usize>,
    results: Vec<usize>,
    removed_instructions: HashSet<usize>,
}

struct Context {
    receivers: HashSet<usize>,
    getters: HashSet<usize>,
}

impl Context {
    fn reads_at(&self, function: usize) -> bool {
        self.receivers.contains(&function) || self.getters.contains(&function)
    }
}

fn context(graph: &Graph<'_>, slot: usize, owner: usize, blocked: Option<usize>) -> Option<Context> {
    context_from_readers(graph, slot, owner, blocked, graph.slots[slot].reads.clone())
}

fn context_from_readers(
    graph: &Graph<'_>, slot: usize, owner: usize, blocked: Option<usize>, mut pending: Vec<usize>,
) -> Option<Context> {
    let value = &graph.slots[slot];
    let mut receivers = HashSet::new();
    let mut getters = HashSet::new();
    // Follow the private call chain back to the activation that owns the value.
    // Later sharing and argument passes can reduce the cost of passing it.
    while let Some(id) = pending.pop() {
        if id == owner {
            continue;
        }
        if blocked == Some(id) {
            return None;
        }
        let function = &graph.functions[id];
        if function.exported || function.explicit_type {
            return None;
        }
        if function.getter == Some(slot) {
            if !getters.insert(id) {
                continue;
            }
        } else {
            if !receivers.insert(id) {
                continue;
            }
            if function.declared.contains(&value.name.name()) {
                return None;
            }
        }
        pending.extend(function.callers.iter().copied());
    }
    Some(Context { receivers, getters })
}

fn initialized(
    ops: &[I<'_>], edges: &Control, index: &AccessIndex, slot: usize, graph: &Graph<'_>,
    context: &Context, producer: Option<usize>, saved_read: Option<usize>,
) -> bool {
    if index.initialized(slot, context, producer, saved_read) {
        return true;
    }
    let name = graph.slots[slot].name.name();
    let iteration_value = name.strip_prefix("each").and_then(|event| event.strip_suffix("_value"))
        .is_some_and(|event| !event.is_empty() && event.bytes().all(|c| c.is_ascii_digit()));
    if !iteration_value {
        return false;
    }
    let assignment = |pos: usize| match &ops[pos] {
        I::global_set(Index::Id(id)) if id.name() == name => Some(true),
        I::global_get(Index::Id(id)) if id.name() == name && saved_read != Some(pos) => Some(false),
        I::call(Index::Id(id)) | I::return_call(Index::Id(id)) => graph.function_ids.get(id.name())
            .and_then(|callee| {
                if producer == Some(*callee) {
                    Some(true)
                } else if context.reads_at(*callee) {
                    Some(false)
                } else {
                    None
                }
            }),
        _ => None,
    };
    status_paths::initialized(ops, edges, "s", None, assignment)
}

// Extending a result signature needs a defined value at every normal exit.
// Branches to the function label have an implicit result, so retain those
// signatures (including conditional and table branches to that label).
fn produces(ops: &[I<'_>], edges: &Control, name: &str) -> bool {
    if ops.iter().enumerate().any(|(i, op)| {
        matches!(op, I::return_call(_)) ||
            (matches!(op, I::br(_) | I::br_if(_) | I::br_table(_)) && edges.targets(i).any(|target| target == ops.len()))
    }) {
        return false;
    }
    let mut seen = vec![false; ops.len()];
    let mut pending = vec![0];
    while let Some(pos) = pending.pop() {
        if pos == ops.len() {
            return false;
        }
        if std::mem::replace(&mut seen[pos], true) {
            continue;
        }
        match &ops[pos] {
            I::global_set(Index::Id(id)) if id.name() == name => continue,
            I::return_ => return false,
            _ => pending.extend(edges.targets(pos)),
        }
    }
    true
}

fn body<'a, 'b>(fields: &'b [ModuleField<'a>], function: &Function<'_>) -> &'b [I<'a>] {
    let ModuleField::Func(function) = &fields[function.field] else { unreachable!() };
    let FuncKind::Inline { expression, .. } = &function.kind else { unreachable!() };
    &expression.instrs
}

// Generated native bodies save every event slot before entering their
// control block and restore it on normal exit. A private slot can instead be
// carried in that Wasm activation, including when the function recurses.
fn activation_slots<'a>(
    ops: &[I<'a>], edges: &Control,
) -> HashMap<&'a str, [usize; 4]> {
    let saves = ops.chunks_exact(2).take_while(|pair|
        matches!(pair, [I::global_get(Index::Id(_)), I::local_set(Index::Id(_))])
    ).count();
    if saves == 0 {
        return HashMap::new();
    }
    let start = saves * 2;
    let Some(restore) = ops.len().checked_sub(start + 2) else { return HashMap::new() };
    if restore <= start
        || !matches!(&ops[start], I::block(block) if block.label.is_some_and(|label| label.name() == "native_done"))
        || !matches!(&ops[restore - 1], I::end(_))
        || !matches!(&ops[ops.len() - 2..], [I::local_get(_), I::local_get(_)])
        || ops[start..restore].iter().enumerate().any(|(index, op)| {
            matches!(op, I::return_ | I::return_call(_)) || edges.targets(start + index).any(|target| target > restore)
        })
    {
        return HashMap::new();
    }

    let mut local_uses = HashMap::new();
    for op in ops {
        match op {
            I::local_get(Index::Id(name)) | I::local_set(Index::Id(name)) | I::local_tee(Index::Id(name)) =>
                *local_uses.entry(name.name()).or_insert(0usize) += 1,
            // An indexed local could refer to a saved slot.
            I::local_get(Index::Num(_, _)) | I::local_set(Index::Num(_, _)) | I::local_tee(Index::Num(_, _)) =>
                return HashMap::new(),
            _ => (),
        }
    }
    let mut slots = HashMap::new();
    for save in (0..start).step_by(2) {
        let [I::global_get(Index::Id(global)), I::local_set(Index::Id(local))] = &ops[save..save + 2]
            else { unreachable!("checked prologue") };
        let after = restore + save;
        if !matches!(&ops[after..after + 2], [I::local_get(Index::Id(before)), I::global_set(Index::Id(target))]
            if before.name() == local.name() && target.name() == global.name())
            || slots.contains_key(global.name())
        {
            return HashMap::new();
        }
        if local_uses[local.name()] == 2 {
            slots.insert(global.name(), [save, save + 1, after, after + 1]);
        }
    }
    slots
}

fn request_activations(
    fields: &[ModuleField<'_>], graph: &Graph<'_>, cyclic: &[bool],
) -> (Vec<bool>, Vec<bool>, Option<usize>) {
    let mut owned = vec![false; graph.functions.len()];
    let mut once = owned.clone();
    let root = graph.functions.iter().position(|function| {
        matches!(&fields[function.field], ModuleField::Func(function) if function.exports.names.contains(&"wit_call"))
    });
    let Some(root) = root else { return (owned, once, None) };
    // An accepted request marks this private guard before doing work or
    // invoking any import. A host reentry cannot start a second request.
    let ops = body(fields, &graph.functions[root]);
    let [I::global_get(Index::Id(guard)), I::if_(_), I::i32_const(1), I::i32_const(0), I::i32_const(0),
        I::return_, I::end(_), I::i32_const(1), I::global_set(Index::Id(mark)), ..] = ops
    else { return (owned, once, None) };
    let Some(&guard_id) = graph.slot_ids.get(guard.name()) else { return (owned, once, None) };
    let slot = &graph.slots[guard_id];
    if guard.name() != mark.name() || slot.owner != Some(root) || slot.shared_writer || slot.writes != 1 {
        return (owned, once, None);
    }
    let mut remaining: Vec<_> = graph.functions.iter().map(|function| function.callers.len()).collect();
    owned[root] = true;
    once[root] = true;
    let mut pending = vec![root];
    while let Some(caller) = pending.pop() {
        let ops = body(fields, &graph.functions[caller]);
        let exclusive = once[caller].then(|| memo::exclusive_calls(ops, graph));
        for &child in &graph.functions[caller].calls {
            let function = &graph.functions[child];
            if function.exported || cyclic[child] {
                continue;
            }
            remaining[child] -= 1;
            if remaining[child] == 0 {
                owned[child] = true;
                once[child] = exclusive.as_ref().is_some_and(|calls| calls.contains(&child))
                    && function.callers.iter().all(|&parent| parent == caller);
                pending.push(child);
            }
        }
    }
    (owned, once, Some(guard_id))
}

pub(crate) fn localize(fields: &mut Vec<ModuleField<'_>>) -> Report {
    transport(fields, false)
}

pub(crate) fn localize_application(fields: &mut Vec<ModuleField<'_>>) -> Report {
    transport(fields, true)
}

fn transport(fields: &mut Vec<ModuleField<'_>>, generated: bool) -> Report {
    let mut report = Report::default();
    let Some(mut graph) = Graph::new(fields) else { return report };
    for first_pass in [true, false] {
        let cyclic = recursive(&graph.functions);
        let (owned, called_once, _) = request_activations(fields, &graph, &cyclic);
        let (local, removed, redundant, shared_paths) = memo::localize(fields, &graph, &owned, &called_once);
        report.memo_results_localized += local;
        report.memo_guards_removed += removed;
        report.memo_redundant_guards_removed += redundant;
        report.memo_shared_path_guards_removed += shared_paths;
        if removed != 0 {
            let Some(updated) = Graph::new(fields) else { return report };
            graph = updated;
        }
        if !first_pass { break; }
        // Reuse the result only for calls that still have a cache. After
        // removing consecutive calls, some thunks may run just once.
        report.memo_adjacent_calls_reused = memo::reuse_adjacent_calls(fields, &graph, &owned);
        if report.memo_adjacent_calls_reused == 0 { break; }
        let Some(updated) = Graph::new(fields) else { return report };
        graph = updated;
    }
    let mut cyclic = recursive(&graph.functions);
    let (mut request_owned, mut called_once, mut request_guard) = request_activations(fields, &graph, &cyclic);
    let shared_memos = memo::localize_across_calls(fields, &graph, &request_owned, &called_once);
    if shared_memos != 0 {
        report.memo_guards_removed += shared_memos;
        report.memo_results_localized += shared_memos;
        let Some(updated) = Graph::new(fields) else { return report };
        graph = updated;
        cyclic = recursive(&graph.functions);
        (request_owned, called_once, request_guard) = request_activations(fields, &graph, &cyclic);
    }
    let mut by_owner = vec![Vec::new(); graph.functions.len()];
    for (id, slot) in graph.slots.iter().enumerate() {
        if Some(id) == request_guard || slot.shared_writer || slot.reads.is_empty() {
            continue;
        }
        if let Some(owner) = slot.owner {
            let function = &graph.functions[owner];
            if !function.declared.contains(&slot.name.name()) {
                by_owner[owner].push(id);
            }
        }
    }
    let mut plans: Vec<_> = graph.functions.iter().map(|_| Transfers::default()).collect();
    let mut getter = vec![None; graph.functions.len()];
    let mut promoted = vec![false; graph.slots.len()];
    let mut removed = vec![false; fields.len()];
    let unread: Vec<_> = graph.slots.iter().enumerate().map(|(id, slot)| {
        let discard = generated && Some(id) != request_guard && slot.reads.is_empty();
        if discard {
            removed[slot.field] = true;
            report.unread_slots_removed += 1;
        }
        discard
    }).collect();
    for (owner, slots) in by_owner.into_iter().enumerate() {
        if slots.is_empty() {
            continue;
        }
        let origin = &graph.functions[owner];
        let ops = body(fields, origin);
        let Some(edges) = control(ops) else { continue };
        let activation_slots = activation_slots(ops, &edges);
        let caller = match origin.callers.as_slice() {
            &[caller] if !origin.explicit_type && !origin.exported && !cyclic[caller]
                && !body(fields, &graph.functions[caller]).iter().any(|op| {
                    matches!(op, I::return_call(Index::Id(name)) if graph.function_ids.get(name.name()) == Some(&owner))
                }) => Some(caller),
            _ => None,
        };
        let index = std::cell::OnceCell::new();
        let mut caller_analysis = None;
        for slot in slots {
            let value = &graph.slots[slot];
            let name = value.name.name();
            let saved = activation_slots.get(name);
            if cyclic[owner] && saved.is_none() {
                continue;
            }
            let mut accepted = None;
            if let Some(context) = context(&graph, slot, owner, None) {
                let index = index.get_or_init(|| AccessIndex::new(ops, &edges, &graph));
                if initialized(ops, &edges, index, slot, &graph, &context, None, saved.map(|ops| ops[0])) {
                    accepted = Some((owner, context));
                } else if called_once[owner] || request_owned[owner] && saved.is_some() {
                    // Every call sees the zero initializer: a sole request
                    // activation has no prior writer, and a nonrecursive
                    // save/restore activation always restores that zero.
                    accepted = Some((owner, context));
                    report.zero_initialized_slots += 1;
                } else {
                    report.read_before_assignment += 1;
                }
            }
            if accepted.is_none() && saved.is_none() {
                if let Some(caller) = caller.filter(|&caller| {
                    !graph.functions[caller].declared.contains(&name)
                        && !value.reads.contains(&owner)
                }) {
                    if let Some(context) = context(&graph, slot, caller, Some(owner)) {
                        let caller_ops = body(fields, &graph.functions[caller]);
                        if produces(ops, &edges, name)
                            && caller_analysis.get_or_insert_with(|| {
                                let edges = control(caller_ops)?;
                                let index = AccessIndex::new(caller_ops, &edges, &graph);
                                Some((edges, index))
                            }).as_ref().is_some_and(|(edges, index)| {
                                initialized(caller_ops, edges, index, slot, &graph, &context, Some(owner), None)
                            })
                        {
                            accepted = Some((caller, context));
                            plans[owner].results.push(slot);
                            report.returned_slots += 1;
                        }
                    }
                }
            }
            let Some((scope, context)) = accepted else { continue };
            plans[owner].locals.push(slot);
            if let Some(&saved) = saved {
                plans[owner].removed_instructions.extend(saved);
                report.activation_local_slots += 1;
            }
            if scope != owner {
                plans[scope].locals.push(slot);
            }
            promoted[slot] = true;
            removed[graph.slots[slot].field] = true;
            report.local_slots += 1;
            report.passed_slots += usize::from(!context.receivers.is_empty() || !context.getters.is_empty());
            report.added_parameters += context.receivers.len();
            report.inlined_getters += context.getters.len();
            for receiver in context.receivers {
                plans[receiver].params.push(slot);
            }
            for reader in context.getters {
                getter[reader] = Some(slot);
                removed[graph.functions[reader].field] = true;
            }
        }
    }
    saved_results::transport(fields, &graph, request_guard, &mut plans, &mut getter, &mut promoted, &mut removed, &mut report);
    flow::transport(fields, &graph, &cyclic, &request_owned, generated, &mut plans, &mut promoted, &mut removed, &mut report);
    if report.local_slots == 0 && report.unread_slots_removed == 0 {
        return report;
    }

    for (id, info) in graph.functions.iter().enumerate() {
        if getter[id].is_some() || (plans[id].locals.is_empty() && plans[id].params.is_empty()
            && plans[id].removed_instructions.is_empty()
            && !(report.unread_slots_removed != 0 && body(fields, info).iter().any(|op| {
                matches!(op, I::global_set(Index::Id(name))
                    if graph.slot_ids.get(name.name()).is_some_and(|&slot| unread[slot]))
            }))) {
            continue;
        }
        let ModuleField::Func(function) = &mut fields[info.field] else { unreachable!() };
        let FuncKind::Inline { locals, expression } = &mut function.kind else { unreachable!() };
        let plan = &plans[id];
        if !plan.params.is_empty() || !plan.results.is_empty() {
            let ty = function.ty.inline.get_or_insert_with(|| wast::core::FunctionType {
                params: Box::new([]), results: Box::new([]),
            });
            if !plan.params.is_empty() {
                let mut params = std::mem::take(&mut ty.params).into_vec();
                params.extend(plan.params.iter().map(|&slot| (Some(graph.slots[slot].name), None, ValType::I32)));
                ty.params = params.into_boxed_slice();
            }
            if !plan.results.is_empty() {
                let mut results = std::mem::take(&mut ty.results).into_vec();
                results.extend(plan.results.iter().map(|_| ValType::I32));
                ty.results = results.into_boxed_slice();
            }
        }
        let result_values = || plan.results.iter().map(|&slot| I::local_get(Index::Id(graph.slots[slot].name)));

        let instructions = std::mem::take(&mut expression.instrs).into_vec();
        let mut body = Vec::with_capacity(instructions.len());
        for (position, mut instruction) in instructions.into_iter().enumerate() {
            if plan.removed_instructions.contains(&position) {
                continue;
            }
            match &mut instruction {
                I::global_get(Index::Id(name)) | I::global_set(Index::Id(name)) => {
                    if let Some(&slot) = graph.slot_ids.get(name.name()) {
                        if unread[slot] {
                            // Preserve evaluation of the value, including calls and traps.
                            instruction = I::drop;
                        } else if promoted[slot] {
                            let name = Index::Id(*name);
                            instruction = if matches!(instruction, I::global_get(_)) {
                                I::local_get(name)
                            } else {
                                I::local_set(name)
                            };
                        }
                    }
                }
                I::local_get(Index::Num(local, _)) | I::local_set(Index::Num(local, _))
                | I::local_tee(Index::Num(local, _)) if *local as usize >= info.arity => {
                    *local += plan.params.len() as u32;
                }
                I::call(Index::Id(name)) | I::return_call(Index::Id(name)) => {
                    if let Some(&target) = graph.function_ids.get(name.name()) {
                        if let Some(slot) = getter[target] {
                            let mut args = graph.functions[target].arity;
                            while args > 0 && matches!(body.last(),
                                Some(I::local_get(_) | I::i32_const(_) | I::i64_const(_) | I::f32_const(_) | I::f64_const(_))) {
                                args -= 1;
                                body.pop();
                            }
                            body.extend((0..args).map(|_| I::drop));
                            body.push(I::local_get(Index::Id(graph.slots[slot].name)));
                            if matches!(instruction, I::return_call(_)) {
                                body.push(I::return_);
                            }
                            report.inlined_calls += 1;
                            continue;
                        }
                        for &slot in &plans[target].params {
                            body.push(I::local_get(Index::Id(graph.slots[slot].name)));
                            report.forwarded_arguments += 1;
                        }
                        body.push(instruction);
                        body.extend(plans[target].results.iter().rev()
                            .map(|&slot| I::local_set(Index::Id(graph.slots[slot].name))));
                        continue;
                    }
                }
                I::return_ => body.extend(result_values()),
                _ => (),
            }
            body.push(instruction);
        }
        body.extend(result_values());
        if !plan.locals.is_empty() {
            // Only append slots referenced by the emitted instructions.
            // The flow plan also includes functions that neither use a slot
            // themselves nor pass it across a call.
            let references: HashSet<_> = body.iter().filter_map(|op| match op {
                I::local_get(Index::Id(id)) | I::local_set(Index::Id(id))
                | I::local_tee(Index::Id(id)) => Some(id.name()),
                _ => None,
            }).collect();
            let mut declared = std::mem::take(locals).into_vec();
            for &slot in &plan.locals {
                let id = graph.slots[slot].name;
                if references.contains(id.name()) {
                    declared.push(Local { id: Some(id), name: None, ty: ValType::I32 });
                } else {
                    report.unused_locals_omitted += 1;
                }
            }
            *locals = declared.into_boxed_slice();
        }
        expression.instrs = body.into_boxed_slice();
    }
    let mut disposition = removed.into_iter();
    fields.retain(|_| !disposition.next().unwrap());
    report
}

#[cfg(test)]
mod tests {
    use super::*;
    use wast::{core::ModuleKind, parser, Wat};

    #[test]
    fn preserves_request_guard_and_slots_read_across_calls() {
        let source = r#"(module
            (global $used (mut i32) (i32.const 0))
            (global $first (mut i32) (i32.const 0))
            (global $prior (mut i32) (i32.const 0))
            (func $read_then_store (result i32)
                (global.get $prior)
                (global.set $prior (i32.const 7)))
            (func (export "wit_call") (result i32 i32 i32)
                (if (global.get $used)
                    (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
                (global.set $used (i32.const 1))
                (global.get $first)
                (global.set $first (i32.const 17))
                (call $read_then_store)
                (call $read_then_store)))"#;
        let buffer = parser::ParseBuffer::new(source).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { panic!("expected core Wasm module") };
        let ModuleKind::Text(fields) = &mut module.kind else { panic!("expected a text module") };
        let report = localize(fields);
        assert_eq!(report.zero_initialized_slots, 1);
        let remaining: Vec<_> = fields.iter().filter_map(|field| {
            match field {
                ModuleField::Global(global) => global.id.map(|name| name.name()),
                _ => None,
            }
        }).collect();
        assert_eq!(remaining, ["used", "prior"]);
        let output = wat.encode().unwrap();
        wasmparser::Validator::new().validate_all(&output).unwrap();
        if let Some(dir) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let dir = std::path::PathBuf::from(dir);
            std::fs::write(dir.join("guarded-original.wasm"), ::wat::parse_str(source).unwrap()).unwrap();
            std::fs::write(dir.join("guarded-locals.wasm"), output).unwrap();
        }
    }

    #[test]
    fn localizes_iteration_results_only_on_exits_that_assign_them() {
        for (read_exit, localized) in [(2, 1), (1, 0)] {
            let source = format!(r#"(module
                (global $each7_value (mut i32) (i32.const 0))
                (func (export "run") (param $stop i32) (result i32)
                    (local $s i32)
                    (local.set $s (i32.const 1))
                    (block $done
                        (br_if $done (i32.eqz (local.get $stop)))
                        (global.set $each7_value (i32.const 7))
                        (local.set $s (i32.const 2)))
                    (if (result i32) (i32.eq (local.get $s) (i32.const {read_exit}))
                        (then (global.get $each7_value))
                        (else (i32.const 0)))))"#);
            let buffer = parser::ParseBuffer::new(&source).unwrap();
            let mut wat = parser::parse::<Wat>(&buffer).unwrap();
            let Wat::Module(module) = &mut wat else { panic!("expected core Wasm module") };
            let ModuleKind::Text(fields) = &mut module.kind else { panic!("expected a text module") };
            assert_eq!(localize(fields).local_slots, localized);
            wasmparser::Validator::new().validate_all(&wat.encode().unwrap()).unwrap();
        }
    }

    #[test]
    fn returns_definitely_written_values_to_the_callers_locals() {
        let source = r#"(module
            (global $first (mut i32) (i32.const 0))
            (global $second (mut i32) (i32.const 0))
            (global $partial (mut i32) (i32.const 0))
            (func $produce (param i32) (result i32)
                (global.set $first (i32.const 3))
                (if (local.get 0)
                    (then (global.set $second (i32.const 5))
                          (global.set $partial (i32.const 50))
                          (return (i32.const 7))))
                (global.set $second (i32.const 9))
                (i32.const 11))
            (func (export "wit_call") (param i32) (result i32 i32 i32 i32)
                (call $produce (local.get 0))
                (global.get $first) (global.get $second) (global.get $partial)))"#;
        let buffer = parser::ParseBuffer::new(source).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { panic!("expected core Wasm module") };
        let ModuleKind::Text(fields) = &mut module.kind else { panic!("expected a text module") };
        let report = localize(fields);
        assert_eq!(report.local_slots, 2);
        assert_eq!(report.returned_slots, 2);
        let output = wat.encode().unwrap();
        wasmparser::Validator::new().validate_all(&output).unwrap();
        if let Some(dir) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let dir = std::path::PathBuf::from(dir);
            std::fs::write(dir.join("returned-original.wasm"), ::wat::parse_str(source).unwrap()).unwrap();
            std::fs::write(dir.join("returned-transport.wasm"), output).unwrap();
        }
    }

    #[test]
    fn localizes_saved_recursive_slots_only_after_assignment() {
        let source = r#"(module
            (global $temporary (mut i32) (i32.const 0))
            (global $inherited (mut i32) (i32.const 0))
            (func $read (result i32) (global.get $temporary))
            (func $visit (param $depth i32) (result i32 i32)
                (local $saved_temporary i32) (local $saved_inherited i32)
                (local $sum i32) (local $parent i32)
                (local.set $saved_temporary (global.get $temporary))
                (local.set $saved_inherited (global.get $inherited))
                (block $native_done
                    (local.set $parent (global.get $inherited))
                    (global.set $inherited (local.get $depth))
                    (br_if $native_done (i32.eqz (local.get $depth)))
                    (global.set $temporary (local.get $depth))
                    (call $visit (i32.sub (local.get $depth) (i32.const 1)))
                    (drop)
                    (local.set $sum (i32.add (call $read))))
                (global.set $temporary (local.get $saved_temporary))
                (global.set $inherited (local.get $saved_inherited))
                (local.get $sum) (local.get $parent))
            (func (export "visit") (param i32) (result i32 i32)
                (call $visit (local.get 0))))"#;
        let buffer = parser::ParseBuffer::new(source).unwrap();
        let mut module = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(parsed) = &mut module else { panic!("expected core Wasm module") };
        let ModuleKind::Text(fields) = &mut parsed.kind else { panic!("expected a text module") };
        let report = localize(fields);
        assert_eq!(report.activation_local_slots, 1);
        assert!(fields.iter().any(|field| matches!(field, ModuleField::Global(global)
            if global.id.is_some_and(|id| id.name() == "inherited"))));
        assert!(!fields.iter().any(|field| matches!(field, ModuleField::Global(global)
            if global.id.is_some_and(|id| id.name() == "temporary"))));
        let output = module.encode().unwrap();
        wasmparser::Validator::new().validate_all(&output).unwrap();
        if let Some(dir) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let dir = std::path::PathBuf::from(dir);
            std::fs::write(dir.join("activation-original.wasm"), ::wat::parse_str(source).unwrap()).unwrap();
            std::fs::write(dir.join("activation-local.wasm"), output).unwrap();
        }
    }

    #[test]
    fn passes_a_snapshot_through_a_long_private_call_chain() {
        let mut helpers = "(func $leaf (result i32) (i32.add (global.get $snapshot) (i32.const 1)))".to_owned();
        let mut callee = "$leaf".to_owned();
        for index in 0..18 {
            let name = format!("$forward{index}");
            helpers.push_str(&format!("(func {name} (result i32) (call {callee}))"));
            callee = name;
        }
        let source = format!(r#"(module
            (memory 1)
            (global $snapshot (mut i32) (i32.const 0))
            {helpers}
            (func (export "run") (param $value i32) (result i32 i32)
                (i32.store (i32.const 0) (local.get $value))
                (global.set $snapshot (i32.load (i32.const 0)))
                (i32.store (i32.const 0) (i32.const 17))
                (call {callee}) (i32.load (i32.const 0))))"#);
        let buffer = parser::ParseBuffer::new(&source).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { panic!("expected core Wasm module") };
        let ModuleKind::Text(fields) = &mut module.kind else { panic!("expected a text module") };
        let report = localize(fields);
        assert_eq!(report.passed_slots, 1);
        assert_eq!(report.forwarded_arguments, 19);
        assert!(!fields.iter().any(|field| matches!(field, ModuleField::Global(_))));
        let output = wat.encode().unwrap();
        wasmparser::Validator::new().validate_all(&output).unwrap();
        if let Some(dir) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let dir = std::path::PathBuf::from(dir);
            std::fs::write(dir.join("snapshot-transport.wasm"), output).unwrap();
        }
    }

    #[test]
    fn passes_join_values_and_preserves_unassigned_and_recursive_slots() {
        let source = r#"(module
            (global $value (mut i32) (i32.const 0))
            (global $local (mut i32) (i32.const 0))
            (global $previous (mut i32) (i32.const 0))
            (global $recursive (mut i32) (i32.const 0))
            (global $visible (export "visible") (mut i32) (i32.const 0))
            (func $get (param i32) (result i32) (global.get $value))
            (func $add (param i32) (result i32) (local i32)
                (local.set 1 (i32.add (local.get 0) (i32.const 4)))
                (i32.add (local.get 1) (i32.add (call $get (local.get 1)) (global.get $value))))
            (func $reenter (param i32) (result i32)
                (global.set $recursive (local.get 0))
                (if (local.get 0) (then (drop (call $reenter (i32.const 0)))))
                (global.get $recursive))
            (func (export "wit_call") (param i32) (result i32 i32 i32 i32)
                (if (local.get 0)
                    (then (global.set $value (i32.const 11))
                          (global.set $previous (i32.const 90)))
                    (else (global.set $value (i32.const 22))))
                (global.set $local (i32.const 8))
                (global.set $visible (i32.const 4))
                (call $add (i32.const 3))
                (global.get $local)
                (global.get $previous)
                (call $reenter (i32.const 2))))"#;
        let buffer = parser::ParseBuffer::new(source).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { panic!("expected core Wasm module") };
        let ModuleKind::Text(fields) = &mut module.kind else { panic!("expected a text module") };
        let report = localize(fields);
        assert_eq!(report.local_slots, 2);
        assert_eq!(report.passed_slots, 1);
        assert_eq!(report.added_parameters, 1);
        assert_eq!(report.forwarded_arguments, 1);
        assert_eq!(report.inlined_getters, 1);
        assert_eq!(report.read_before_assignment, 1);
        let output = wat.encode().unwrap();
        wasmparser::Validator::new().validate_all(&output).unwrap();
        if let Some(dir) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let dir = std::path::PathBuf::from(dir);
            std::fs::write(dir.join("temporaries-original.wasm"), ::wat::parse_str(source).unwrap()).unwrap();
            std::fs::write(dir.join("temporaries-transport.wasm"), output).unwrap();
        }
    }
}
