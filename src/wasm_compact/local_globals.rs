//! Give private, activation-local Wasm values an actual local slot.
use super::sequence::{indexed, signed_constant, Sequence};
use super::{
    binary::{push_leb, push_vec, type_id, Body, Module, Result, Rewrite},
    locals::successors,
    validate,
};
use crate::wasm_temporaries::request_scope;
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use wasmparser::{
    BinaryReader, DataKind, DataSectionReader, ExportSectionReader, ExternalKind, GlobalSectionReader, Operator,
};

#[derive(Default)]
struct Access {
    writers: Vec<usize>,
    readers: Vec<usize>,
    writes: usize,
}

struct Placement {
    slots: Vec<Option<usize>>,
    unread: Vec<bool>,
    locals: Vec<Vec<u8>>,
    parameters: Vec<Vec<usize>>,
    results: Vec<Vec<usize>>,
    discard: Vec<BTreeSet<usize>>,
}

fn reachable(calls: &[Vec<usize>], roots: &[usize], blocked: Option<usize>) -> Vec<bool> {
    let mut seen = vec![false; calls.len()];
    let mut pending = roots.to_vec();
    while let Some(id) = pending.pop() {
        if Some(id) != blocked && !std::mem::replace(&mut seen[id], true) {
            pending.extend(&calls[id]);
        }
    }
    seen
}

// The release entry sets a private flag before its first call. The branch
// taken on reentry cannot observe the slots or call a function that can.
fn one_shot_entry(module: &Module<'_>, id: usize, access: &[Access], exported: &[bool]) -> Option<usize> {
    let body = module.bodies.get(id.checked_sub(module.imports)?)?;
    let ops = &body.ops;
    // WAT lowering rejects an already-used instance in the first arm.
    // Binaryen may invert the test and put the request in the first arm.
    let (branch, accepts_then) = match ops.as_slice() {
        [get, branch, ..] if get.code == 0x23 && branch.code == 0x04 => (1, false),
        [get, eqz, branch, ..] if [get.code, eqz.code, branch.code] == [0x23, 0x45, 0x04] => (2, true),
        _ => return None,
    };
    let flag = ops[0].arg as usize;
    if exported[flag] || access[flag].writes != 1 {
        return None;
    }
    let edges = successors(body);
    let &[then_branch, else_branch] = edges[branch].as_slice() else {
        return None;
    };
    let (accepted, denied) = if accepts_then {
        (then_branch, else_branch)
    } else {
        (else_branch, then_branch)
    };
    let marker = ops[accepted..].iter().position(|op| op.code != 0x02)? + accepted;
    let [value, store, ..] = &ops[marker..] else {
        return None;
    };
    if (value.code, value.arg, store.code, store.arg) != (0x41, 1, 0x24, flag as i64) {
        return None;
    }
    let mut pending = vec![denied];
    let mut seen = vec![false; ops.len()];
    while let Some(pos) = pending.pop() {
        if std::mem::replace(&mut seen[pos], true) {
            continue;
        }
        if matches!(ops[pos].code, 0x10 | 0x23 | 0x24) {
            return None;
        }
        pending.extend(&edges[pos]);
    }
    Some(id)
}

fn called_once(module: &Module<'_>, root: Option<usize>, callers: &[Vec<usize>], unguarded: &[bool]) -> Vec<bool> {
    let mut once = vec![false; callers.len()];
    let Some(root) = root else { return once };
    once[root] = true;
    let mut pending = vec![root];
    while let Some(id) = pending.pop() {
        let body = &module.bodies[id - module.imports];
        let mut sites = BTreeMap::<usize, Vec<usize>>::new();
        for (site, op) in body.ops.iter().enumerate() {
            if op.code != 0x10 {
                continue;
            }
            let child = op.arg as usize;
            if child < module.imports
                || once[child]
                || unguarded[child]
                || callers[child].iter().any(|&caller| caller != id)
            {
                continue;
            }
            sites.entry(child).or_default().push(site);
        }
        if sites.is_empty() {
            continue;
        }
        let acyclic = !body.ops.iter().any(|op| op.code == 0x03);
        let mut edges = None;
        for (child, sites) in sites {
            if acyclic && sites.len() == 1 {
                once[child] = true;
                pending.push(child);
                continue;
            }
            let edges = edges.get_or_insert_with(|| successors(body));
            // The same site in a loop and a distinct reachable site are
            // both evidence that this activation might call twice.
            let after: Vec<_> = sites.iter().flat_map(|&site| edges[site].iter().copied()).collect();
            let after = reachable(edges, &after, None);
            if sites.iter().all(|&site| !after[site]) {
                once[child] = true;
                pending.push(child);
            }
        }
    }
    once
}

fn reader_scope(
    writer: usize,
    readers: &[usize],
    callers: &[Vec<usize>],
    called: &[bool],
    exports: &[usize],
) -> Option<Vec<usize>> {
    let mut scope = BTreeSet::new();
    let mut pending = readers.to_vec();
    // Every path into a reader must pass through the writer. Intermediate
    // callees receive the same argument even if they only forward it.
    while let Some(id) = pending.pop() {
        if id == writer || !scope.insert(id) {
            continue;
        }
        if !called[id] || exports.contains(&id) || callers[id].is_empty() {
            return None;
        }
        pending.extend(&callers[id]);
    }
    Some(scope.into_iter().collect())
}

// Match the cache stores left by the memo emitter after inlining. A memo
// either tests its value for zero or records a separate "computed" flag.
fn memo_slots(module: &Module<'_>) -> BTreeSet<usize> {
    let mut slots = BTreeSet::new();
    for body in &module.bodies {
        for ops in body.ops.windows(3) {
            if [ops[0].code, ops[1].code, ops[2].code] == [0x24, 0x0b, 0x23] && ops[0].arg == ops[2].arg {
                slots.insert(ops[0].arg as usize);
            }
        }
        for ops in body.ops.windows(5) {
            if [ops[0].code, ops[1].code, ops[2].code, ops[3].code, ops[4].code] == [0x24, 0x41, 0x24, 0x0b, 0x23]
                && ops[1].arg == 1
                && ops[0].arg == ops[4].arg
                && ops[0].arg != ops[2].arg
            {
                slots.extend([ops[0].arg as usize, ops[2].arg as usize]);
            }
        }
    }
    slots
}

// The temporary may be restored from a dedicated local or from a value
// carried below a parameterless, resultless block on the operand stack.
fn saves(body: &Body<'_>) -> BTreeMap<usize, (std::ops::Range<usize>, std::ops::Range<usize>)> {
    let mut uses = vec![Vec::new(); body.locals.len()];
    for (pos, op) in body.ops.iter().enumerate() {
        if let Some(local) = op.local() {
            uses[local].push(pos);
        }
    }
    let mut pairs = BTreeMap::new();
    for sites in uses {
        let [set, get] = sites.as_slice() else { continue };
        if *set == 0 {
            continue;
        }
        let ops = &body.ops;
        let (load, save, restore) = (&ops[set - 1], &ops[*set], &ops[*get]);
        let Some(store) = ops.get(get + 1) else { continue };
        if (load.code, save.code, restore.code, store.code) == (0x23, 0x21, 0x20, 0x24) && load.arg == store.arg {
            pairs.insert(load.arg as usize, (set - 1..set + 1, *get..get + 2));
        }
    }
    let ops = &body.ops;
    if ops[0].code == 0x23 {
        let mut start = 1;
        while ops
            .get(start..start + 2)
            .is_some_and(|pair| (pair[0].code, pair[1].code) == (0x23, 0x21))
        {
            start += 2;
        }
        if ops.get(start).is_some_and(|op| (op.code, op.arg) == (0x02, -64)) {
            let mut depth = 1;
            for (pos, op) in ops.iter().enumerate().skip(start + 1) {
                match op.code {
                    0x02..=0x04 => depth += 1,
                    0x0b => depth -= 1,
                    _ => (),
                }
                if depth == 0 {
                    if ops
                        .get(pos + 1)
                        .is_some_and(|op| (op.code, op.arg) == (0x24, ops[0].arg))
                    {
                        pairs.insert(ops[0].arg as usize, (0..1, pos + 1..pos + 2));
                    }
                    break;
                }
            }
        }
    }
    pairs
}

fn definitely_written(
    body: &Body<'_>,
    edges: &[Vec<usize>],
    global: usize,
    saved: Option<(usize, usize)>,
    readers: &[usize],
) -> bool {
    let mut seen = vec![false; body.ops.len()];
    let mut pending = vec![0];
    if let Some((_, restore)) = saved {
        // A restore can make the caller's old value visible again. Every
        // ordinary read after it must follow another ordinary definition.
        pending.extend(&edges[restore]);
    }
    while let Some(pos) = pending.pop() {
        if std::mem::replace(&mut seen[pos], true) {
            continue;
        }
        let op = &body.ops[pos];
        if op.code == 0x10 && readers.contains(&(op.arg as usize)) {
            return false;
        }
        if op.arg as usize == global && !saved.is_some_and(|(load, store)| pos == load || pos == store) {
            match op.code {
                0x23 => return false,
                0x24 => continue,
                _ => (),
            }
        }
        pending.extend(&edges[pos]);
    }
    true
}

// The dedicated save captures the initializer before work begins, and the
// top-level restore is reached on every normal exit. A trapped request can
// leave the old global modified, so only use this proof behind a one-shot entry.
fn restores_initial_zero(body: &Body<'_>, global: usize, save: usize, restore: usize, readers: &[usize]) -> bool {
    let ops = &body.ops;
    if ops[..save].iter().any(|op| !matches!(op.code, 0x02 | 0x21 | 0x23))
        || ops[restore + 1..].iter().any(|op| match op.code {
            0x23 | 0x24 => op.arg as usize == global,
            0x10 => readers.contains(&(op.arg as usize)),
            _ => false,
        })
    {
        return false;
    }
    let mut depth = 0;
    for op in &ops[..restore] {
        if op.code == 0x0f || op.branches().contains(&depth) {
            return false;
        }
        match op.code {
            0x02..=0x04 => depth += 1,
            0x0b => depth -= 1,
            _ => (),
        }
    }
    depth == 0
}

fn literal_offsets(module: &Module<'_>) -> Result<bool> {
    let Some(data) = module.section(11) else {
        return Ok(true);
    };
    let reader = parse(DataSectionReader::new(BinaryReader::new(data, 0)))?;
    for segment in reader {
        if let DataKind::Active { offset_expr, .. } = parse(segment)?.kind {
            let mut ops = offset_expr.get_operators_reader();
            if !matches!(parse(ops.read())?, Operator::I32Const { .. })
                || !matches!(parse(ops.read())?, Operator::End)
                || !ops.eof()
            {
                return Ok(false);
            }
        }
    }
    Ok(true)
}

fn parse<T>(result: wasmparser::Result<T>) -> Result<T> {
    result.map_err(|error| error.to_string())
}

fn rewrite(
    module: &Module<'_>,
    globals: &[u8],
    exports: Option<ExportSectionReader<'_>>,
    placement: &Placement,
) -> Result<Vec<u8>> {
    let entries = parse(GlobalSectionReader::new(BinaryReader::new(globals, 0)))?;
    let mut offsets = Vec::new();
    for entry in entries.into_iter_with_offsets() {
        offsets.push(parse(entry)?.0 as usize);
    }
    offsets.push(globals.len());
    let mut indices = vec![0; placement.slots.len()];
    let mut count = 0;
    let mut definitions = Vec::new();
    for (id, entry) in offsets.windows(2).enumerate() {
        if placement.slots[id].is_none() && !placement.unread[id] {
            indices[id] = count;
            definitions.extend_from_slice(&globals[entry[0]..entry[1]]);
            count += 1;
        }
    }
    let mut section = Vec::new();
    push_leb(&mut section, count);
    section.extend(definitions);
    let mut sections = BTreeMap::from([(6, section)]);
    if let Some(exports) = exports {
        let mut section = Vec::new();
        push_leb(&mut section, exports.count() as usize);
        for export in exports {
            let export = parse(export)?;
            let index = export.index as usize;
            let (kind, index) = match export.kind {
                ExternalKind::Func => (0, index),
                ExternalKind::Memory => (2, index),
                ExternalKind::Global => (3, indices[index]),
                _ => return Err("unsupported export kind during global localization".into()),
            };
            push_vec(&mut section, export.name.as_bytes());
            super::binary::indexed(&mut section, kind, index);
        }
        sections.insert(7, section);
    }
    let mut edit = Rewrite::new(module);
    for (i, body) in module.bodies.iter().enumerate() {
        let extra = &placement.locals[i];
        let parameters = &placement.parameters[i];
        let results = &placement.results[i];
        let original = module.signature(i + module.imports);
        let arity = original.0.len();
        if !parameters.is_empty() || !results.is_empty() {
            let mut signature = original.clone();
            signature.0.extend(parameters.iter().map(|&slot| module.globals[slot]));
            signature.1.extend(results.iter().map(|&slot| module.globals[slot]));
            edit.ids[i] = type_id(&mut edit.types, signature);
        }
        let wrap = !results.is_empty();
        let changes = &mut edit.edits[i];
        if !extra.is_empty() || wrap {
            let mut types = body.locals[arity..].to_vec();
            types.extend(extra);
            let mut header = Sequence::declarations(&types);
            // Explicit returns and branches to the function label carry the
            // original tuple. Append transported slots once, after this block.
            if wrap {
                match original.1.as_slice() {
                    [] => signed_constant(&mut header, 2, -64),
                    [ty] => signed_constant(&mut header, 2, *ty as i64 - 128),
                    _ => signed_constant(
                        &mut header,
                        0x02,
                        type_id(&mut edit.types, (vec![], original.1.clone())) as i64,
                    ),
                }
            }
            changes.push((0..body.ops[0].range.start, header));
        }
        // The additional parameters precede all previously declared locals.
        let value_local = |slot: usize| {
            parameters
                .iter()
                .position(|&parameter| parameter == slot)
                .map_or_else(|| placement.slots[slot].unwrap() + parameters.len(), |p| arity + p)
        };
        let mut depth = 0;
        for (site, op) in body.ops.iter().enumerate() {
            if wrap {
                match op.code {
                    0x02..=0x04 => depth += 1,
                    0x0b if site + 1 < body.ops.len() => depth -= 1,
                    _ => (),
                }
            }
            if placement.discard[i].contains(&site) {
                changes.push((op.range.clone(), Sequence::default()));
                continue;
            }
            let mut replacement = Sequence::default();
            match op.code {
                0x23 | 0x24 => {
                    let id = op.arg as usize;
                    if placement.unread[id] {
                        debug_assert_eq!(op.code, 0x24);
                        replacement.push(0x1a); // Keep evaluation of the stored operand.
                    } else {
                        let (code, index) = match placement.slots[id] {
                            Some(_) => (op.code - 3, value_local(id)),
                            None if indices[id] == id => continue,
                            None => (op.code, indices[id]),
                        };
                        indexed(&mut replacement, code, index);
                    }
                }
                0x10 if op.arg as usize >= module.imports => {
                    let callee = op.arg as usize - module.imports;
                    let incoming = &placement.parameters[callee];
                    if incoming.is_empty() {
                        continue;
                    }
                    for &slot in incoming {
                        indexed(&mut replacement, 0x20, value_local(slot));
                    }
                    replacement.copy(op, body.bytes_for(op));
                    for &slot in placement.results[callee].iter().rev() {
                        indexed(&mut replacement, 0x21, value_local(slot));
                    }
                }
                0x20..=0x22 if !parameters.is_empty() && op.arg as usize >= arity => {
                    indexed(&mut replacement, op.code, op.arg as usize + parameters.len());
                }
                0x0f if wrap => indexed(&mut replacement, 0x0c, depth),
                0x0b if wrap && site + 1 == body.ops.len() => {
                    replacement.push(0x0b); // Close the block carrying the original results.
                    for &slot in results {
                        indexed(&mut replacement, 0x20, value_local(slot));
                    }
                    replacement.push(op.code);
                }
                _ => continue,
            }
            changes.push((op.range.clone(), replacement));
        }
    }
    edit.finish_with_sections(module, sections)
}

pub(super) fn optimize(input: &[u8], release_markers: bool) -> Result<(Vec<u8>, Value)> {
    validate(input)?;
    let skipped = |reason| Ok((input.to_vec(), json!({"skipped": reason})));
    let module = match Module::parse(input) {
        Ok(module) => module,
        Err(reason) => return Ok((input.to_vec(), json!({"skipped": reason}))),
    };
    if module.imported_globals != 0 || [0, 4, 8, 9].iter().any(|&id| module.section(id).is_some()) || !literal_offsets(&module)? {
        return skipped("requires direct calls and literal data offsets");
    }
    let Some(globals) = module.section(6) else {
        return skipped("no globals");
    };
    let exports = module
        .section(7)
        .map(|bytes| parse(ExportSectionReader::new(BinaryReader::new(bytes, 0))))
        .transpose()?;
    let mut exported = vec![false; module.globals.len()];
    let mut publicly_exported = exported.clone();
    for export in exports.clone().into_iter().flatten() {
        let export = parse(export)?;
        if export.kind == ExternalKind::Global {
            let index = export.index as usize;
            exported[index] = true;
            publicly_exported[index] |=
                !release_markers || export.name != super::release_globals::REQUEST_GUARD_MARKER;
        }
    }

    let mut access: Vec<_> = (0..module.globals.len()).map(|_| Access::default()).collect();
    let mut calls = vec![vec![]; module.ids.len()];
    let mut callers = vec![vec![]; module.ids.len()];
    for (id, body) in (module.imports..).zip(&module.bodies) {
        for op in &body.ops {
            match op.code {
                0x10 => {
                    calls[id].push(op.arg as usize);
                    callers[op.arg as usize].push(id);
                }
                0x11 | 0xd2 => return skipped("requires direct calls"),
                0x23 => {
                    let a = &mut access[op.arg as usize];
                    if a.readers.last() != Some(&id) {
                        a.readers.push(id);
                    }
                }
                0x24 => {
                    let a = &mut access[op.arg as usize];
                    if a.writers.last() != Some(&id) {
                        a.writers.push(id);
                    }
                    a.writes += 1;
                }
                _ => (),
            }
        }
    }
    let guard = module
        .exports
        .iter()
        .find_map(|&id| one_shot_entry(&module, id, &access, &publicly_exported));
    let unguarded = reachable(&calls, &module.exports, guard);
    let guarded_flag = guard.map(|id| module.bodies[id - module.imports].ops[0].arg as usize);
    let once = called_once(&module, guard, &callers, &unguarded);
    let mut zeros = Vec::with_capacity(access.len());
    let mut unread = Vec::with_capacity(access.len());
    for (slot, entry) in parse(GlobalSectionReader::new(BinaryReader::new(globals, 0)))?
        .into_iter()
        .enumerate()
    {
        let global = parse(entry)?;
        unread.push(
            release_markers
                && global.ty.mutable
                && !global.ty.shared
                && !exported[slot]
                && access[slot].readers.is_empty(),
        );
        let mut ops = global.init_expr.get_operators_reader();
        let first = parse(ops.read())?;
        let second = parse(ops.read())?;
        zeros.push(
            matches!(first, Operator::I32Const { value: 0 } | Operator::I64Const { value: 0 })
                && matches!(second, Operator::End)
                && ops.eof(),
        );
        if matches!(first, Operator::GlobalGet { .. }) || matches!(second, Operator::GlobalGet { .. }) {
            return skipped("requires global initializers without global references");
        }
        while !ops.eof() {
            if matches!(parse(ops.read())?, Operator::GlobalGet { .. }) {
                return skipped("requires global initializers without global references");
            }
        }
    }
    let mut candidates = vec![vec![]; module.bodies.len()];
    for (id, a) in access.iter().enumerate() {
        if let [owner] = a.writers.as_slice() {
            if Some(id) != guarded_flag && !exported[id] && !a.readers.is_empty() {
                candidates[owner - module.imports].push(id);
            }
        }
    }

    let mut placement = Placement {
        slots: vec![None; access.len()],
        unread,
        locals: vec![vec![]; module.bodies.len()],
        parameters: vec![vec![]; module.bodies.len()],
        results: vec![vec![]; module.bodies.len()],
        discard: vec![BTreeSet::new(); module.bodies.len()],
    };
    let (mut saved_slots, mut once_slots, mut passed_slots, mut forwarded_slots) = (0, 0, 0, 0);
    for (i, globals) in candidates.iter().enumerate().filter(|(_, globals)| !globals.is_empty()) {
        let owner = i + module.imports;
        let called = reachable(&calls, &calls[owner], None);
        // Recursive and Host-reentrant calls can otherwise overwrite a
        // suspended activation's original global before its next read.
        if called[owner] || unguarded[owner] && called[..module.imports].contains(&true) {
            continue;
        }
        let body = &module.bodies[i];
        let edges = successors(body);
        let saves = saves(body);
        for &global in globals {
            let Some(readers) = reader_scope(owner, &access[global].readers, &callers, &called, &module.exports)
            else {
                continue;
            };
            if let Some((save, restore)) = saves.get(&global).filter(|(save, restore)| {
                let store = restore.end - 1;
                definitely_written(body, &edges, global, Some((save.start, store)), &readers)
                    || guard.is_some()
                        && !unguarded[owner]
                        && zeros[global]
                        && restores_initial_zero(body, global, save.start, store, &readers)
            }) {
                placement.discard[i].extend(save.clone());
                placement.discard[i].extend(restore.clone());
                saved_slots += 1;
            } else if !definitely_written(body, &edges, global, None, &readers) {
                if !once[owner] || !zeros[global] {
                    continue;
                }
                once_slots += 1;
            }
            passed_slots += usize::from(!readers.is_empty());
            forwarded_slots += usize::from(
                readers
                    .iter()
                    .any(|&id| callers[id].iter().any(|&caller| caller != owner)),
            );
            for reader in readers {
                placement.parameters[reader - module.imports].push(global);
            }
            placement.slots[global] = Some(body.locals.len() + placement.locals[i].len());
            placement.locals[i].push(module.globals[global]);
        }
    }
    let (mut request_slots_localized, mut memo_slots_localized) = (0, 0);
    if let Some(root) = guard {
        // Standalone binary inputs share the request-scope proof with AST
        // assembly. Never accept a recursive entry as a once-only owner.
        let mut live = reachable(&calls, &calls[root], None);
        let mut once = once;
        if live[root] {
            once[root] = false;
        }
        live[root] = true;
        // During a release the runtime globals have temporary exports.
        // Scope every remaining private slot with a zero initializer rather
        // than relying on the instruction shape produced by Binaryen.
        let memos = memo_slots(&module);
        for slot in 0..access.len() {
            let memo = memos.contains(&slot);
            if !release_markers && !memo {
                continue;
            }
            if Some(slot) == guarded_flag
                || exported[slot]
                || !zeros[slot]
                || placement.slots[slot].is_some()
                || access[slot].readers.is_empty()
            {
                continue;
            }
            let Some(scope) = request_scope::find(
                &access[slot].writers,
                &access[slot].readers,
                &once,
                &live,
                |id| &callers[id],
                |id| !unguarded[id] && !module.exports.contains(&id),
            ) else {
                continue;
            };
            let i = scope.owner - module.imports;
            placement.slots[slot] = Some(module.bodies[i].locals.len() + placement.locals[i].len());
            placement.locals[i].push(module.globals[slot]);
            for id in scope.parameters {
                placement.parameters[id - module.imports].push(slot);
            }
            for id in scope.results {
                placement.results[id - module.imports].push(slot);
            }
            request_slots_localized += 1;
            memo_slots_localized += usize::from(memo);
        }
    }
    let localized = placement.slots.iter().flatten().count();
    let unread = placement.unread.iter().filter(|&&flag| flag).count();
    if localized + unread == 0 {
        return skipped("no eligible globals");
    }
    let result = rewrite(&module, globals, exports, &placement)?;
    validate(&result)?;
    let report = json!({
        "input_bytes": input.len(), "output_bytes": result.len(),
        "globals_before": access.len(), "globals_after": access.len() - localized - unread,
        "localized_slots": localized,
        "unread_slots_removed": unread,
        "removed_save_restore": saved_slots, "localized_once": once_slots,
        "passed_slots": passed_slots,
        "forwarded_slots": forwarded_slots,
        "memo_slots_localized": memo_slots_localized,
        "request_slots_localized": request_slots_localized,
    });
    Ok((result, report))
}
