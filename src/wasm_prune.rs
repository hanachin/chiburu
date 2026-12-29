//! Close the emitted Wasm call graph before resolving function and global indices.
use std::collections::{HashMap, HashSet};
use wast::{
    core::{DataKind, ExportKind, Expression, FuncKind, GlobalKind, Instruction, ModuleField},
    token::Index,
};

#[derive(Clone, Default, serde::Serialize)]
pub(crate) struct Report {
    pub(crate) removed_functions: usize,
    pub(crate) removed_globals: usize,
    pub(crate) removed_debug_bytes: usize,
}

fn push_name<'a>(index: Index<'a>, pending: &mut Vec<&'a str>) -> Option<()> {
    let Index::Id(id) = index else { return None };
    pending.push(id.name());
    Some(())
}

fn references<'a>(
    expression: &Expression<'a>,
    functions: &mut Vec<&'a str>,
    globals: &mut Vec<&'a str>,
    positions: Option<&[u32]>,
) -> Option<()> {
    for instruction in crate::wasm_commands::selected(&expression.instrs, positions) {
        match instruction {
            Instruction::call(index) | Instruction::return_call(index) | Instruction::ref_func(index) =>
                push_name(*index, functions)?,
            Instruction::global_get(index) | Instruction::global_set(index) =>
                push_name(*index, globals)?,
            _ => (),
        }
    }
    Some(())
}

/// Identify unused declarations by stable field offset. Preserve all declarations
/// when positional references, tables or custom metadata can observe renumbering.
pub(crate) fn unused(
    fields: &[ModuleField<'_>], records: Option<&crate::wasm_commands::Records>,
) -> Option<(HashSet<usize>, usize)> {
    let mut functions = HashMap::new();
    let mut globals = HashMap::new();
    let mut roots = vec![];
    let mut global_roots = vec![];
    for field in fields {
        match field {
            ModuleField::Func(function) => {
                let FuncKind::Inline { expression, .. } = &function.kind else { continue };
                let (mut calls, mut reads) = (vec![], vec![]);
                let sites = records.map(|map| map[&function.span.offset()].references.as_slice());
                references(expression, &mut calls, &mut reads, sites)?;
                let Some(id) = function.id else {
                    roots.extend(calls);
                    global_roots.extend(reads);
                    continue;
                };
                if !function.exports.names.is_empty() {
                    roots.push(id.name());
                }
                if functions.insert(id.name(), (function.span.offset(), calls, reads)).is_some() {
                    return None;
                }
            }
            ModuleField::Global(global) => {
                if let GlobalKind::Inline(expression) = &global.kind {
                    let (mut calls, mut reads) = (vec![], vec![]);
                    references(expression, &mut calls, &mut reads, None)?;
                    // Preserve evaluation of all initializers. Standard emitted
                    // globals have one constant and no reference or trap.
                    roots.extend(calls);
                    global_roots.extend(reads);
                    if let Some(id) = global.id {
                        if global.exports.names.is_empty() && matches!(expression.instrs.as_ref(),
                            [Instruction::i32_const(_) | Instruction::i64_const(_)
                            | Instruction::f32_const(_) | Instruction::f64_const(_)])
                        {
                            if globals.insert(id.name(), global.span.offset()).is_some() {
                                return None;
                            }
                        }
                    }
                }
            }
            ModuleField::Data(data) => {
                if let DataKind::Active { offset, .. } = &data.kind {
                    references(offset, &mut roots, &mut global_roots, None)?;
                }
            }
            ModuleField::Start(index) => push_name(*index, &mut roots)?,
            ModuleField::Export(export) => match export.kind {
                ExportKind::Func => push_name(export.item, &mut roots)?,
                ExportKind::Global => push_name(export.item, &mut global_roots)?,
                _ => (),
            },
            ModuleField::Table(_) | ModuleField::Elem(_) | ModuleField::Custom(_) => return None,
            _ => (),
        }
    }
    let mut live = HashSet::new();
    while let Some(name) = roots.pop() {
        if !live.insert(name) {
            continue;
        }
        if let Some((_, calls, reads)) = functions.get(name) {
            roots.extend(calls);
            global_roots.extend(reads);
        }
    }
    let used_globals: HashSet<_> = global_roots.into_iter().collect();
    let mut drop: HashSet<_> = functions.into_iter().filter(|(name, _)| !live.contains(name))
        .map(|(_, (offset, _, _))| offset).collect();
    let count = drop.len();
    drop.extend(globals.into_iter().filter(|(name, _)| !used_globals.contains(name)).map(|(_, offset)| offset));
    Some((drop, count))
}

#[cfg(test)]
fn length(bytes: &[u8], start: usize) -> Result<(usize, usize), String> {
    let mut value = 0u32;
    for (index, &byte) in bytes.get(start..).ok_or("invalid Wasm section offset")?.iter().take(5).enumerate() {
        if index == 4 && byte > 15 {
            break;
        }
        value |= u32::from(byte & 127) << (7 * index);
        if byte < 128 {
            return Ok((value as usize, start + index + 1));
        }
    }
    Err("invalid Wasm section length".into())
}

#[cfg(test)]
pub(crate) fn strip_debug_names(mut wasm: Vec<u8>) -> Result<(Vec<u8>, usize), String> {
    let mut cursor = 8;
    let original = wasm.len();
    while cursor < wasm.len() {
        let (size, begin) = length(&wasm, cursor + 1)?;
        let end = begin.checked_add(size).filter(|&end| end <= wasm.len()).ok_or("truncated Wasm section")?;
        if wasm[cursor] == 0 {
            let (name_size, name) = length(&wasm[..end], begin)?;
            if name_size == 4 && wasm[..end].get(name..name + 4) == Some(b"name") {
                wasm.drain(cursor..end);
                continue;
            }
        }
        cursor = end;
    }
    let saved = original - wasm.len();
    Ok((wasm, saved))
}
