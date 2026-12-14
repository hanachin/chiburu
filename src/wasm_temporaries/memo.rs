//! Remove redundant request memoization and keep local results in the request activation.
use super::{Edits, body, context_from_readers, control, Control, Graph, I, Index, Local, ModuleField, ValType};
use super::request_paths::RequestPaths;
use std::collections::{BTreeMap, HashMap, HashSet};
use wast::{core::FuncKind, token::Id};

struct Memo<'a> {
    callee: usize,
    value: Id<'a>,
    value_field: usize,
    flag_field: Option<usize>,
    trailer: usize,
}

fn memo<'a>(fields: &[ModuleField<'a>], graph: &Graph<'a>, callee: usize) -> Option<Memo<'a>> {
    let function = &graph.functions[callee];
    let ModuleField::Func(definition) = &fields[function.field] else { return None };
    if !definition.ty.inline.as_ref().is_some_and(|ty| ty.results.as_ref() == [ValType::I32]) {
        return None;
    }
    let ops = body(fields, function);
    let [I::global_get(Index::Id(flag)), I::i32_eqz, I::if_(guard), ..] = ops else { return None };
    let (value, separate_flag, trailer) = match ops {
        [.., I::global_set(Index::Id(value)), I::i32_const(1), I::global_set(Index::Id(mark)),
         I::end(_), I::global_get(Index::Id(read))]
            if flag.name() == mark.name() && value.name() == read.name() && flag.name() != value.name() =>
            (value, true, 5),
        [.., I::global_set(Index::Id(value)), I::end(_), I::global_get(Index::Id(read))]
            if flag.name() == value.name() && value.name() == read.name() =>
            (value, false, 3),
        _ => return None,
    };
    if guard.label.is_some() || function.arity != 0 || function.exported || function.explicit_type
    {
        return None;
    }
    // These globals may not be read or written by any other body. The payload
    // must also stay inside the guard apart from falling through to its store.
    let private_field = |name: &Id<'a>, reads: usize| {
        let &id = graph.slot_ids.get(name.name())?;
        let slot = &graph.slots[id];
        (slot.owner == Some(callee) && !slot.shared_writer && slot.writes == 1
            && slot.reads.len() == reads && slot.reads.iter().all(|&reader| reader == callee))
            .then_some(slot.field)
    };
    let value_field = private_field(value, if separate_flag { 1 } else { 2 })?;
    let flag_field = if separate_flag { Some(private_field(flag, 1)?) } else { None };
    let edges = control(ops)?;
    let end = ops.len() - trailer;
    if end < 4 || edges.targets(2).len() != 2 || !edges.targets(2).any(|target| target == ops.len() - 1)
        || ops[3..end].iter().enumerate().any(|(index, op)| {
            matches!(op, I::return_ | I::return_call(_))
                || edges.targets(3 + index).any(|target| !(3..=end).contains(&target))
        })
    {
        return None;
    }
    Some(Memo { callee, value: *value, value_field, flag_field, trailer })
}

fn constant_for_zero_argument(fields: &[ModuleField<'_>], graph: &Graph<'_>, callee: usize) -> Option<i32> {
    let function = &graph.functions[callee];
    let ModuleField::Func(definition) = &fields[function.field] else { return None };
    let signature = definition.ty.inline.as_ref()?;
    let [(parameter, _, ValType::I32)] = signature.params.as_ref() else { return None };
    if function.explicit_type || signature.results.as_ref() != [ValType::I32] {
        return None;
    }
    // The zero path returns a constant before any calls, memory accesses,
    // or other effects. Read the constant from the function definition.
    let [I::local_get(input), I::i32_eqz, I::if_(_), I::i32_const(value), I::return_, I::end(_), ..] =
        body(fields, function) else { return None };
    match input {
        Index::Num(0, _) => Some(*value),
        Index::Id(input) if parameter.is_some_and(|id| id.name() == input.name()) => Some(*value),
        _ => None,
    }
}

// Whether a path reaches any of the calls before crossing the blocked site.
fn reaches_site(edges: &Control, from: impl IntoIterator<Item = usize>, sites: &[usize], blocked: Option<usize>) -> bool {
    let mut seen = vec![false; edges.len()];
    let mut pending: Vec<_> = from.into_iter().collect();
    while let Some(pos) = pending.pop() {
        if pos == edges.len() || blocked == Some(pos) || std::mem::replace(&mut seen[pos], true) {
            continue;
        }
        if sites.binary_search(&pos).is_ok() {
            return true;
        }
        pending.extend(edges.targets(pos));
    }
    false
}

fn call_sites(ops: &[I<'_>], graph: &Graph<'_>) -> HashMap<usize, Vec<usize>> {
    let mut sites = HashMap::<_, Vec<_>>::new();
    for (pos, op) in ops.iter().enumerate() {
        if let Some(callee) = called_function(op, graph) {
            sites.entry(callee).or_default().push(pos);
        }
    }
    sites
}

fn at_most_once(edges: &Control, sites: &[usize]) -> bool {
    sites.iter().all(|&pos| !reaches_site(edges, edges.targets(pos), sites, None))
}

fn called_function(op: &I<'_>, graph: &Graph<'_>) -> Option<usize> {
    match op {
        I::call(Index::Id(name)) | I::return_call(Index::Id(name)) => graph.function_ids.get(name.name()).copied(),
        _ => None,
    }
}

/// Find an activation where one call computes the value before all the other
/// calls. The other callers must be private and reached through that activation.
fn first_shared_call(
    fields: &[ModuleField<'_>], graph: &Graph<'_>, memo: &Memo<'_>, called_once: &[bool],
) -> Option<(usize, usize)> {
    let callers = &graph.functions[memo.callee].callers;
    let slot = graph.slot_ids[memo.value.name()];
    callers.iter().copied().filter(|&owner| called_once[owner]).find_map(|owner| {
        let function = &graph.functions[owner];
        if function.declared.contains(&memo.value.name()) {
            return None;
        }
        let context = context_from_readers(graph, slot, owner, Some(memo.callee), callers.clone())?;
        let ops = body(fields, function);
        let edges = control(ops)?;
        let first = ops.iter().position(|op| called_function(op, graph) == Some(memo.callee))?;
        let uses: Vec<_> = ops.iter().enumerate().filter_map(|(pos, op)| {
            let target = called_function(op, graph)?;
            (target == memo.callee || context.reads_at(target)).then_some(pos)
        }).collect();
        (matches!(ops[first], I::call(_))
            && at_most_once(&edges, &[first])
            && !reaches_site(&edges, [0], &uses, Some(first)))
            .then_some((owner, first))
    })
}

pub(super) fn localize_across_calls<'a>(
    fields: &mut Vec<ModuleField<'a>>, graph: &Graph<'a>, owned: &[bool], called_once: &[bool], edits: &mut Edits,
) -> usize {
    let mut plans = BTreeMap::new();
    let mut callers = HashSet::new();
    for (id, function) in graph.functions.iter().enumerate() {
        if !owned[id] || !function.callers.windows(2).any(|pair| pair[0] != pair[1])
            || !function.callers.iter().any(|&caller| called_once[caller])
        {
            continue;
        }
        // A value-only guard can retry a nil result. A separate flag makes
        // the first normal result authoritative even when its value is zero.
        let Some(memo) = memo(fields, graph, id).filter(|memo| memo.flag_field.is_some()) else { continue };
        let Some(first) = first_shared_call(fields, graph, &memo, called_once) else { continue };
        callers.extend(function.callers.iter().copied());
        plans.insert(id, (memo, first));
    }
    if plans.is_empty() {
        return 0;
    }
    // Express the single definition and its reads as a slot. The existing
    // transport pass immediately places it in the caller and passes it to
    // the private readers using their parameters.
    for caller in callers {
        edits.rewritten.push(caller);
        let ModuleField::Func(function) = &mut fields[graph.functions[caller].field] else { unreachable!() };
        let FuncKind::Inline { expression, .. } = &mut function.kind else { unreachable!() };
        let mut code = Vec::with_capacity(expression.instrs.len());
        for (pos, op) in std::mem::take(&mut expression.instrs).into_vec().into_iter().enumerate() {
            if let Some((memo, first)) = called_function(&op, graph).and_then(|callee| plans.get(&callee)) {
                let value = Index::Id(memo.value);
                if *first == (caller, pos) {
                    code.push(op);
                    code.push(I::global_set(value));
                    code.push(I::global_get(value));
                } else {
                    code.push(I::global_get(value));
                    if matches!(op, I::return_call(_)) {
                        code.push(I::return_);
                    }
                }
            } else {
                code.push(op);
            }
        }
        expression.instrs = code.into_boxed_slice();
    }
    let mut removed = vec![false; fields.len()];
    for (memo, (owner, _)) in plans.values() {
        edits.stripped.push(memo.callee);
        edits.moved.push((graph.slot_ids[memo.value.name()], *owner, graph.functions[memo.callee].callers.clone()));
        strip_guard(&mut fields[graph.functions[memo.callee].field], memo, None);
        removed[memo.flag_field.unwrap()] = true;
    }
    edits.removed = removed;
    plans.len()
}

pub(super) fn exclusive_calls(function: &super::Function<'_>, ops: &[I<'_>], graph: &Graph<'_>) -> HashSet<usize> {
    if function.calls.is_empty() { return HashSet::new(); }
    // reaches_site stops at the synthetic exit, including normal returns.
    let Some(edges) = function.edges(ops) else { return HashSet::new() };
    // A Wasm backedge can only target a loop. A unique site in a
    // loop-free function therefore needs no reachability walk.
    let acyclic = !ops.iter().any(|op| matches!(op, I::loop_(_)));
    call_sites(ops, graph).into_iter()
        .filter_map(|(callee, sites)| ((acyclic && sites.len() == 1)
            || at_most_once(&edges, &sites)).then_some(callee))
        .collect()
}

enum Replacement<'a> {
    Save(Id<'a>),
    Read(Id<'a>),
}

fn rewrite<'a>(
    field: &mut ModuleField<'a>, replacements: &HashMap<usize, Replacement<'a>>,
    locals_to_add: impl IntoIterator<Item = Id<'a>>,
) {
    let ModuleField::Func(function) = field else { unreachable!() };
    let FuncKind::Inline { expression, locals } = &mut function.kind else { unreachable!() };
    let mut code = Vec::new();
    for (pos, instruction) in std::mem::take(&mut expression.instrs).into_vec().into_iter().enumerate() {
        match replacements.get(&pos) {
            Some(Replacement::Save(value)) => code.extend([instruction, I::local_tee(Index::Id(*value))]),
            Some(Replacement::Read(value)) => code.push(I::local_get(Index::Id(*value))),
            None => code.push(instruction),
        }
    }
    expression.instrs = code.into_boxed_slice();
    let mut declared = std::mem::take(locals).into_vec();
    declared.extend(locals_to_add.into_iter().map(|id| Local { id: Some(id), name: None, ty: ValType::I32 }));
    *locals = declared.into_boxed_slice();
}

pub(super) fn reuse_adjacent_calls<'a>(
    fields: &mut [ModuleField<'a>], graph: &Graph<'a>, owned: &[bool], edits: &mut Edits,
) -> usize {
    let mut cached = HashMap::new();
    let mut reused = 0;
    for (id, owner) in graph.functions.iter().enumerate().filter(|(id, _)| owned[*id]) {
        let ops = body(fields, owner);
        let mut replacements = HashMap::new();
        let mut locals = BTreeMap::new();
        for (pos, pair) in ops.windows(2).enumerate() {
            let [I::call(Index::Id(first)), I::call(Index::Id(second))] = pair else { continue };
            if first.name() != second.name() { continue; }
            let Some(&callee) = graph.function_ids.get(first.name()) else { continue };
            let eligible = *cached.entry(callee).or_insert_with(|| {
                owned[callee] && memo(fields, graph, callee).is_some_and(|memo| memo.flag_field.is_some())
            });
            // The cache slot may later become a parameter or local of this
            // caller. Keep its name available by naming the scratch local
            // after the callee, which is unique in the function namespace.
            let value = *first;
            if !eligible || owner.declared.contains(&value.name()) || graph.slot_ids.contains_key(value.name()) {
                continue;
            }
            // There is no branch target between adjacent calls. On a normal
            // return, the first has initialized the private cache even for nil.
            replacements.entry(pos).or_insert(Replacement::Save(value));
            replacements.insert(pos + 1, Replacement::Read(value));
            locals.insert(callee, value);
            reused += 1;
        }
        if !replacements.is_empty() {
            edits.rewritten.push(id);
            rewrite(&mut fields[graph.functions[id].field], &replacements, locals.into_values());
        }
    }
    reused
}

fn strip_guard(field: &mut ModuleField<'_>, memo: &Memo<'_>, constant: Option<i32>) {
    let ModuleField::Func(function) = field else { unreachable!() };
    let FuncKind::Inline { expression, .. } = &mut function.kind else { unreachable!() };
    expression.instrs = if let Some(value) = constant {
        Box::new([I::i32_const(value)])
    } else {
        let mut ops = std::mem::take(&mut expression.instrs).into_vec();
        ops.truncate(ops.len() - memo.trailer);
        ops.drain(..3);
        ops.into_boxed_slice()
    };
}

pub(super) fn localize<'a>(
    fields: &mut Vec<ModuleField<'a>>, graph: &Graph<'a>, owned: &[bool], called_once: &[bool], edits: &mut Edits,
) -> (usize, usize, usize, usize) {
    let memos: Vec<_> = (0..graph.functions.len()).map(|callee| {
        owned[callee].then(|| memo(fields, graph, callee)).flatten()
    }).collect();
    let mut owners = BTreeMap::<usize, Vec<Memo<'a>>>::new();
    let mut redirected = Vec::new();
    let mut stripped = Vec::new();
    let mut shared_paths = 0;
    let mut paths = RequestPaths::new(fields, graph, owned, called_once);
    let mut redundant = vec![false; memos.len()];
    let mut reads = Vec::new();
    let mut constants = HashMap::new();
    for memo in memos.iter().flatten() {
        let ops = body(fields, &graph.functions[memo.callee]);
        redundant[memo.callee] = match &ops[3..ops.len() - memo.trailer] {
            [I::i32_const(0), I::call(Index::Id(name))] => graph.function_ids.get(name.name())
                .and_then(|&callee| constant_for_zero_argument(fields, graph, callee))
                .is_some_and(|value| {
                    constants.insert(memo.callee, value);
                    true
                }),
            // The inner memo already returns the same value after its first
            // success. Both functions belong to the closed request graph.
            [I::call(Index::Id(name))] => graph.function_ids.get(name.name())
                .is_some_and(|&inner| memos[inner].is_some()),
            [I::global_get(Index::Id(name))] => {
                if let Some(&slot) = graph.slot_ids.get(name.name()) {
                    reads.push((memo.callee, slot));
                }
                false
            }
            _ => false,
        };
    }
    if let Some(paths) = &mut paths { paths.stable_reads(graph, &reads, &mut redundant); }
    // The payload of a private memo with a separate flag runs at most once
    // in a request. A redirected memo loses that guarantee when its guard
    // is stripped, and a value-only guard may be expecting a nonzero value.
    let guarded: Vec<_> = memos.iter().enumerate().map(|(id, memo)| {
        !redundant[id] && memo.as_ref().is_some_and(|memo| memo.flag_field.is_some())
    }).collect();
    let mut queries = Vec::new();
    let mut candidates = Vec::new();
    for memo in memos.into_iter().flatten() {
        if redundant[memo.callee] {
            redirected.push(memo);
            continue;
        }
        let function = &graph.functions[memo.callee];
        let owner = function.callers.first().copied().filter(|&owner| {
            function.callers.iter().all(|&id| id == owner)
                && !graph.functions[owner].declared.contains(&memo.value.name())
        });
        if !owner.is_some_and(|id| called_once[id] || guarded[id]) {
            queries.extend(owner);
            queries.push(memo.callee);
        }
        candidates.push((memo, owner));
    }
    if let Some(paths) = &mut paths { paths.prepare_once(graph, queries); }
    for (memo, owner) in candidates {
        if let Some(owner) = owner.filter(|&id| called_once[id] || guarded[id]
            || paths.as_mut().is_some_and(|paths| paths.at_most_once(graph, id))) {
            owners.entry(owner).or_default().push(memo);
        } else if paths.as_mut().is_some_and(|paths| paths.at_most_once(graph, memo.callee)) {
            shared_paths += 1;
            stripped.push(memo);
        }
    }
    let mut local_count = 0;
    for (owner, memos) in owners {
        let ops = body(fields, &graph.functions[owner]);
        let Some(edges) = control(ops) else { continue };
        let mut sites = HashMap::<usize, Vec<usize>>::new();
        for (pos, op) in ops.iter().enumerate() {
            if let I::call(Index::Id(name)) = op {
                if let Some(&callee) = graph.function_ids.get(name.name()) {
                    sites.entry(callee).or_default().push(pos);
                }
            }
        }
        let mut replacements = HashMap::new();
        let mut locals_to_add = Vec::new();
        for memo in memos {
            let Some(calls) = sites.get(&memo.callee) else { continue };
            if calls.len() != graph.functions[memo.callee].callers.len() {
                continue;
            }
            let first = calls[0];
            // Multiple syntactic calls can be on mutually exclusive paths.
            let once = at_most_once(&edges, calls);
            if !once {
                if calls.len() == 1 || reaches_site(&edges, edges.targets(first), &calls[..1], None)
                    || reaches_site(&edges, [0], &calls[1..], Some(first))
                {
                    continue;
                }
                // The original first call dominates the others and runs at
                // most once. Keep its order relative to effects on that path.
                locals_to_add.push(memo.value);
                replacements.insert(first, Replacement::Save(memo.value));
                replacements.extend(calls[1..].iter().map(|&pos| (pos, Replacement::Read(memo.value))));
                local_count += 1;
            }
            stripped.push(memo);
        }
        if replacements.is_empty() {
            continue;
        }
        edits.rewritten.push(owner);
        rewrite(&mut fields[graph.functions[owner].field], &replacements, locals_to_add);
    }
    let redundant_count = redirected.len();
    stripped.extend(redirected);
    let mut removed = vec![false; fields.len()];
    for memo in &stripped {
        edits.stripped.push(memo.callee);
        if constants.contains_key(&memo.callee) { edits.rewritten.push(memo.callee); }
        // Trim after rewriting owners. A memo thunk can also own another memo.
        strip_guard(&mut fields[graph.functions[memo.callee].field], memo, constants.get(&memo.callee).copied());
        removed[memo.value_field] = true;
        if let Some(flag) = memo.flag_field {
            removed[flag] = true;
        }
    }
    edits.removed = removed;
    (local_count, stripped.len(), redundant_count, shared_paths)
}

#[cfg(test)]
mod tests {
    use wast::{core::ModuleKind, parser, Wat};

    #[test]
    fn passes_the_first_memo_result_only_when_it_dominates_later_calls() {
        let template = r#"(module
          (global $used (mut i32) (i32.const 0))
          (global $effects (export "effects") (mut i32) (i32.const 0))
          (global $value (mut i32) (i32.const 0))
          (global $ready (mut i32) (i32.const 0))
          (func $memo (result i32)
            (if (i32.eqz (global.get $ready))
              (then
                (global.set $effects (i32.add (global.get $effects) (i32.const 1)))
                (global.set $value (i32.const 0))
                (global.set $ready (i32.const 1))))
            (global.get $value))
          (func $reader (result i32) (call $memo))
          (func $split (param $prefix i32) (result i32) (local i32)
            (local.set 1 (call $reader))
            (i32.add (local.get $prefix) (local.get 1)))
          (func $request (export "wit_call") (param $mode i32) (result i32 i32 i32)
            (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
            (global.set $used (i32.const 1))
            FIRST_USE
            (i32.const 0) (call $split (local.get $mode)) (i32.const 0)))"#;
        for (first, localized) in [
            ("(drop (call $memo))", true),
            ("(if (local.get $mode) (then (drop (call $memo))))", false),
            ("(loop $again (drop (call $memo)) (br_if $again (local.get $mode)))", false),
        ] {
            let source = template.replace("FIRST_USE", first);
            let buffer = parser::ParseBuffer::new(&source).unwrap();
            let mut wat = parser::parse::<Wat>(&buffer).unwrap();
            let Wat::Module(module) = &mut wat else { unreachable!() };
            let ModuleKind::Text(fields) = &mut module.kind else { unreachable!() };
            let report = super::super::localize(fields);
            assert_eq!(report.memo_results_localized, usize::from(localized));
            let graph = super::Graph::new(fields).unwrap();
            for name in ["value", "ready"] {
                assert_eq!(graph.slot_ids.contains_key(name), !localized, "{name}: {first}");
            }
            let output = wat.encode().unwrap();
            wasmparser::Validator::new().validate_all(&output).unwrap();
            if localized {
                if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
                    let target = std::path::PathBuf::from(directory);
                    std::fs::write(target.join("shared-memo-input.wasm"), wat::parse_str(&source).unwrap()).unwrap();
                    std::fs::write(target.join("shared-memo-output.wasm"), output).unwrap();
                }
            }
        }
    }

    #[test]
    fn constant_zero_argument_replaces_a_shared_memo_only_without_effects() {
        let template = r#"(module
          (global $used (mut i32) (i32.const 0))
          (global $effects (export "effects") (mut i32) (i32.const 0))
          (global $value (mut i32) (i32.const 0))
          (global $ready (mut i32) (i32.const 0))
          (func $to_s (param $v i32) (result i32)
            EFFECT
            (if (i32.eqz (local.get $v)) (then (return (i32.const 40))))
            (i32.const 48))
          (func $empty (result i32)
            (if (i32.eqz (global.get $ready))
              (then (global.set $value (call $to_s (i32.const 0)))
                    (global.set $ready (i32.const 1))))
            (global.get $value))
          (func $left (result i32) (call $empty))
          (func $right (result i32) (call $empty))
          (func $request (export "wit_call") (result i32 i32 i32)
            (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
            (global.set $used (i32.const 1))
            (call $left) (call $right) (i32.const 0)))"#;
        for (effect, optimized) in [("", true), ("(global.set $effects (i32.const 1))", false)] {
            let source = template.replace("EFFECT", effect);
            let buffer = parser::ParseBuffer::new(&source).unwrap();
            let mut wat = parser::parse::<Wat>(&buffer).unwrap();
            let Wat::Module(module) = &mut wat else { unreachable!() };
            let ModuleKind::Text(fields) = &mut module.kind else { unreachable!() };
            let report = super::super::localize(fields);
            assert_eq!(report.memo_redundant_guards_removed, usize::from(optimized));
            let graph = super::Graph::new(fields).unwrap();
            let function = &graph.functions[graph.function_ids["empty"]];
            assert_eq!(matches!(super::body(fields, function), [super::I::i32_const(40)]), optimized);
            let output = wat.encode().unwrap();
            wasmparser::Validator::new().validate_all(&output).unwrap();
        }
    }

    #[test]
    fn adjacent_call_scratch_does_not_shadow_the_request_cache() {
        let source = r#"(module
            (global $used (mut i32) (i32.const 0))
            (global $v (mut i32) (i32.const 0))
            (global $done (mut i32) (i32.const 0))
            (func $e (result i32)
              (if (i32.eqz (global.get $done))
                (then (global.set $v (i32.const 42)) (global.set $done (i32.const 1))))
              (global.get $v))
            (func $other (result i32) (call $e))
            (func $run (param $flag i32) (result i32)
              (if (local.get $flag) (then (drop (call $other))))
              (i32.add (call $e) (call $e)))
            (func (export "wit_call") (param i32) (result i32 i32 i32)
              (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
              (global.set $used (i32.const 1))
              (call $run (local.get 0)) (i32.const 0) (i32.const 0)))"#;
        let buffer = parser::ParseBuffer::new(source).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { unreachable!() };
        let ModuleKind::Text(fields) = &mut module.kind else { unreachable!() };
        let report = super::super::localize_application(fields, None);
        assert_eq!(report.memo_adjacent_calls_reused, 1);
        let graph = super::Graph::new(fields).unwrap();
        assert!(!graph.slot_ids.contains_key("v"));
        assert!(!graph.slot_ids.contains_key("done"));
        wasmparser::Validator::new().validate_all(&wat.encode().unwrap()).unwrap();
    }

    #[test]
    fn keeps_one_cache_for_nested_computation_and_reuses_its_result_locally() {
        let source = r#"(module
          (global $used (mut i32) (i32.const 0))
          (global $input (mut i32) (i32.const 0))
          (global $lookups (export "lookups") (mut i32) (i32.const 0))
          (global $inner (mut i32) (i32.const 0))
          (global $inner_done (mut i32) (i32.const 0))
          (global $outer (mut i32) (i32.const 0))
          (global $outer_done (mut i32) (i32.const 0))
          (func $lookup (result i32)
            (if (i32.eqz (global.get $inner_done))
              (then (global.set $lookups (i32.add (global.get $lookups) (i32.const 1)))
                    (global.set $inner (global.get $input)) (global.set $inner_done (i32.const 1))))
            (global.get $inner))
          (func $convert (result i32)
            (if (i32.eqz (global.get $outer_done))
              (then (global.set $outer (i32.or (call $lookup) (i32.const 0)))
                    (global.set $outer_done (i32.const 1))))
            (global.get $outer))
          (func $dispatch (result i32) (i32.eq (call $convert) (call $convert)))
          (func $request (export "wit_call") (param $value i32) (result i32 i32 i32)
            (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
            (global.set $used (i32.const 1))
            (global.set $input (local.get $value))
            (call $dispatch) (call $convert) (i32.const 0)))"#;
        let buffer = parser::ParseBuffer::new(source).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { unreachable!() };
        let ModuleKind::Text(fields) = &mut module.kind else { unreachable!() };
        let report = super::super::localize(fields);
        assert_eq!(report.memo_guards_removed, 1);
        assert_eq!(report.memo_adjacent_calls_reused, 1);
        let output = wat.encode().unwrap();
        wasmparser::Validator::new().validate_all(&output).unwrap();
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let target = std::path::PathBuf::from(directory);
            std::fs::write(target.join("nested-memo-input.wasm"), wat::parse_str(source).unwrap()).unwrap();
            std::fs::write(target.join("nested-memo-output.wasm"), output).unwrap();
        }
    }

    #[test]
    fn separates_stable_reads_from_snapshots_and_proves_calls_after_a_loop() {
        let source = r#"(module
          (global $used (mut i32) (i32.const 0))
          (global $input (mut i32) (i32.const 0))
          (global $changed (mut i32) (i32.const 0))
          (global $effects (export "effects") (mut i32) (i32.const 0))
          (global $stable (mut i32) (i32.const 0))
          (global $stable_done (mut i32) (i32.const 0))
          (global $snapshot (mut i32) (i32.const 0))
          (global $snapshot_done (mut i32) (i32.const 0))
          (global $inner (mut i32) (i32.const 0))
          (global $inner_done (mut i32) (i32.const 0))
          (global $alias (mut i32) (i32.const 0))
          (global $alias_done (mut i32) (i32.const 0))
          (global $once (mut i32) (i32.const 0))
          (func $read (result i32)
            (if (i32.eqz (global.get $stable_done))
              (then (global.set $stable (global.get $input)) (global.set $stable_done (i32.const 1))))
            (global.get $stable))
          (func $save (result i32)
            (if (i32.eqz (global.get $snapshot_done))
              (then (global.set $snapshot (global.get $changed)) (global.set $snapshot_done (i32.const 1))))
            (global.get $snapshot))
          (func $make (result i32)
            (if (i32.eqz (global.get $inner_done))
              (then (global.set $effects (i32.add (global.get $effects) (i32.const 1)))
                    (global.set $inner (i32.const 19)) (global.set $inner_done (i32.const 1))))
            (global.get $inner))
          (func $forward (result i32)
            (if (i32.eqz (global.get $alias_done))
              (then (global.set $alias (call $make)) (global.set $alias_done (i32.const 1))))
            (global.get $alias))
          (func $calculate (result i32)
            (if (i32.eqz (global.get $once))
              (then (global.set $once (i32.const 23))))
            (global.get $once))
          (func $finish (result i32) (drop (call $calculate)) (call $calculate))
          (func $request (export "wit_call") (param $n i32) (result i32 i32 i32)
            (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
            (global.set $used (i32.const 1))
            (global.set $input (i32.const 17))
            (drop (call $save))
            (global.set $changed (i32.const 100))
            (loop $again
              (drop (call $read))
              (drop (call $forward))
              (br_if $again (local.tee $n (i32.shr_u (local.get $n) (i32.const 1)))))
            (i32.add (call $read) (call $forward))
            (call $save)
            (call $finish)))"#;
        let buffer = parser::ParseBuffer::new(source).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { unreachable!() };
        let ModuleKind::Text(fields) = &mut module.kind else { unreachable!() };
        let report = super::super::localize(fields);
        assert_eq!(report.memo_redundant_guards_removed, 2);
        assert_eq!(report.memo_results_localized, 2);
        let output = wat.encode().unwrap();
        wasmparser::Validator::new().validate_all(&output).unwrap();
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let target = std::path::PathBuf::from(directory);
            std::fs::write(target.join("memo-transport-input.wasm"), wat::parse_str(source).unwrap()).unwrap();
            std::fs::write(target.join("memo-transport-output.wasm"), output).unwrap();
        }
    }

    #[test]
    fn memo_localization_preserves_first_use_and_retains_a_loop_cache() {
        let source = r#"(module
            (global $used (mut i32) (i32.const 0))
            (global $v1 (mut i32) (i32.const 0))
            (global $d1 (mut i32) (i32.const 0))
            (global $v2 (mut i32) (i32.const 0))
            (global $d2 (mut i32) (i32.const 0))
            (global $v3 (mut i32) (i32.const 0))
            (global $d3 (mut i32) (i32.const 0))
            (func $e1 (result i32)
              (if (i32.eqz (global.get $d1))
                (then (global.set $v1 (i32.const 11)) (global.set $d1 (i32.const 1))))
              (global.get $v1))
            (func $e2 (result i32)
              (if (i32.eqz (global.get $d2))
                (then (global.set $v2 (i32.const 22)) (global.set $d2 (i32.const 1))))
              (global.get $v2))
            (func $e3 (result i32)
              (if (i32.eqz (global.get $d3))
                (then (global.set $v3 (i32.const 33)) (global.set $d3 (i32.const 1))))
              (global.get $v3))
            (func $request (export "wit_call") (param $x i32) (result i32 i32 i32)
              (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
              (global.set $used (i32.const 1))
              (drop (call $e1))
              (if (local.get $x) (then (drop (call $e2))) (else (drop (call $e2))))
              (loop $again (drop (call $e3))
                (br_if $again (local.tee $x (i32.shr_u (local.get $x) (i32.const 1)))))
              (i32.const 0) (call $e1) (i32.const 0)))"#;
        let buffer = parser::ParseBuffer::new(source).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { unreachable!() };
        let ModuleKind::Text(fields) = &mut module.kind else { unreachable!() };
        let report = super::super::localize(fields);
        assert_eq!(report.memo_results_localized, 1);
        assert_eq!(report.memo_guards_removed, 2);
        wasmparser::Validator::new().validate_all(&wat.encode().unwrap()).unwrap();
    }
}
