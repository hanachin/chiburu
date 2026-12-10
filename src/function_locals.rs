//! Keep only the named locals referenced by the emitted instructions.
use serde::Serialize;
use std::collections::{HashMap, HashSet};
use wast::{
    core::{FuncKind, Instruction, ModuleField, ModuleKind},
    lexer::{Lexer, TokenKind},
    parser::{self, ParseBuffer},
    token::Index,
    Wat,
};

#[derive(Default, Serialize)]
pub struct Report {
    local_declarations_before: usize,
    local_declarations_after: usize,
    encoding_bytes_saved: usize,
    temporary_transport: crate::wasm_temporaries::Report,
    #[serde(skip_serializing_if = "Option::is_none")]
    remaining_temporary_transport: Option<serde_json::Value>,
    pub(crate) module_compaction: crate::wasm_prune::Report,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    function_local_counts: Vec<Function>,
}

#[derive(Serialize)]
struct Function {
    function: String,
    before: usize,
    after: usize,
    #[serde(skip_serializing_if = "is_zero")]
    encoding_bytes_saved: usize,
}

fn is_zero(value: &usize) -> bool {
    *value == 0
}

fn uleb(value: usize) -> usize {
    (usize::BITS - value.leading_zeros()).max(1).div_ceil(7) as usize
}

fn local_cost(locals: &[wast::core::Local<'_>], counts: &HashMap<&str, usize>, base: usize) -> usize {
    let mut runs = 0;
    let mut size = 0;
    let mut last = None;
    let mut length = 0;
    for (index, local) in locals.iter().enumerate() {
        if last != Some(local.ty) {
            if length > 0 {
                size += uleb(length) + 1;
            }
            last = Some(local.ty);
            length = 0;
            runs += 1;
        }
        length += 1;
        size += counts.get(local.id.expect("named local").name()).copied().unwrap_or(0) * uleb(base + index);
    }
    if length > 0 {
        size += uleb(length) + 1;
    }
    size + uleb(runs)
}

pub(crate) fn assemble(text: String, details: bool, release_global_markers: bool) -> Result<(String, Vec<u8>, Report), String> {
    assemble_module(text, details, true, release_global_markers, false)
}

/// Finish lowering request slots before exposing a generated Wasm module.
pub(crate) fn assemble_application(
    text: String, details: bool, release_global_markers: bool,
) -> Result<(String, Vec<u8>, Report), String> {
    use crate::wasm_compact::{localize_release_globals, release_globals};
    let (text, wasm, mut report) = assemble_module(text, details, true, true, true)?;
    let (wasm, remaining) = localize_release_globals(&wasm)?;
    let wasm = if release_global_markers {
        release_globals::verify(&wasm)?;
        wasm
    } else {
        release_globals::seal(&wasm)?.0
    };
    report.remaining_temporary_transport = Some(remaining);
    Ok((text, wasm, report))
}

fn assemble_module(
    text: String, details: bool, compact: bool, release_global_markers: bool, generated: bool,
) -> Result<(String, Vec<u8>, Report), String> {
    let buffer = ParseBuffer::new(&text).map_err(|error| error.to_string())?;
    let mut wat = parser::parse::<Wat>(&buffer).map_err(|error| error.to_string())?;
    let Wat::Module(module) = &mut wat else {
        return Err("expected emitted Wasm module".into());
    };
    let ModuleKind::Text(fields) = &mut module.kind else {
        return Err("expected emitted text module".into());
    };
    let mut removed = HashSet::new();
    let mut reordered = HashMap::new();
    let mut report = Report::default();
    let mut removed_fields = HashSet::new();
    if compact {
        if let Some((unused, functions)) = crate::wasm_prune::unused(fields) {
            report.module_compaction.removed_functions = functions;
            report.module_compaction.removed_globals = unused.len() - functions;
            fields.retain(|field| match field {
                ModuleField::Func(function) => !unused.contains(&function.span.offset()),
                ModuleField::Global(global) => !unused.contains(&global.span.offset()),
                _ => true,
            });
            removed_fields = unused;
        }
    }
    for field in fields.iter_mut() {
        let ModuleField::Func(function) = field else { continue };
        let FuncKind::Inline { locals, expression } = &mut function.kind else { continue };
        let before = locals.len();
        let mut saved = 0;
        if before > 0 {
            let mut declared = HashSet::new();
            let parameters = function.ty.inline.as_ref().into_iter().flat_map(|ty| &ty.params);
            for id in parameters.filter_map(|(id, _, _)| *id).chain(locals.iter().filter_map(|local| local.id)) {
                if !declared.insert(id.name()) {
                    return Err(format!("duplicate emitted local ${}", id.name()));
                }
            }
            let mut counts = HashMap::new();
            let mut numeric = false;
            for instruction in &expression.instrs {
                match instruction {
                    Instruction::local_get(Index::Id(id))
                    | Instruction::local_set(Index::Id(id))
                    | Instruction::local_tee(Index::Id(id)) => {
                        *counts.entry(id.name()).or_insert(0) += 1;
                    }
                    Instruction::local_get(_) | Instruction::local_set(_) | Instruction::local_tee(_) => {
                        numeric = true;
                        break;
                    }
                    _ => {}
                }
            }
            // A positional reference can observe renumbering.
            if !numeric {
                let mut declarations = std::mem::take(locals).into_vec();
                declarations.retain(|local| match local.id {
                    Some(id) if !counts.contains_key(id.name()) => {
                        removed.insert(id.span().offset());
                        false
                    }
                    _ => true,
                });
                if function.ty.index.is_none() && declarations.iter().all(|local| {
                    use wast::core::ValType;
                    local.id.is_some() && match local.ty {
                        ValType::I32 | ValType::I64 | ValType::F32 | ValType::F64 | ValType::V128 => true,
                        ValType::Ref(ty) => ty == wast::core::RefType::func() || ty == wast::core::RefType::r#extern(),
                    }
                }) {
                    let base = function.ty.inline.as_ref().map_or(0, |ty| ty.params.len());
                    let before = local_cost(&declarations, &counts, base);
                    let mut ordered = declarations.clone();
                    ordered.sort_by_key(|local| std::cmp::Reverse(counts[local.id.unwrap().name()]));
                    let after = local_cost(&ordered, &counts, base);
                    if after < before {
                        saved = before - after;
                        let original = declarations.iter().map(|local| local.id.unwrap().span().offset());
                        let final_order = ordered.iter().map(|local| local.id.unwrap().span().offset());
                        reordered.extend(original.zip(final_order));
                        declarations = ordered;
                    }
                }
                *locals = declarations.into_boxed_slice();
            }
        }
        report.encoding_bytes_saved += saved;
        report.local_declarations_before += before;
        report.local_declarations_after += locals.len();
        if details && before > 0 {
            report.function_local_counts.push(Function {
                function: function.id.map_or_else(
                    || format!("@{}", function.span.offset()),
                    |id| id.name().to_owned(),
                ),
                before,
                after: locals.len(),
                encoding_bytes_saved: saved,
            });
        }
    }
    // The textual checkpoint describes the input of temporary transport.
    // Positions recorded by local pruning still refer to that checkpoint.
    if compact {
        report.temporary_transport = if generated {
            crate::wasm_temporaries::localize_application(fields)
        } else {
            crate::wasm_temporaries::localize(fields)
        };
    }
    if release_global_markers {
        crate::wasm_compact::release_globals::mark(fields)?;
    }
    let wasm = wat.encode().map_err(|error| error.to_string())?;
    drop(wat);
    drop(buffer);
    let output = edit_declarations(&text, removed, reordered, removed_fields)?;
    let wasm = if compact {
        let (wasm, saved) = crate::wasm_prune::strip_debug_names(wasm)?;
        report.module_compaction.removed_debug_bytes = saved;
        wasm
    } else {
        wasm
    };
    Ok((output.unwrap_or(text), wasm, report))
}

fn edit_declarations(
    text: &str, mut removed: HashSet<usize>, reordered: HashMap<usize, usize>,
    mut removed_fields: HashSet<usize>,
) -> Result<Option<String>, String> {
    if removed.is_empty() && reordered.is_empty() && removed_fields.is_empty() {
        return Ok(None);
    }
    use crate::emission_ir::next;
    let lexer = Lexer::new(text);
    let mut position = 0;
    let mut edits = Vec::new();
    let mut declarations = HashMap::new();
    let mut pending = removed.len() + reordered.len() + removed_fields.len();
    while let Some(open) = next(&lexer, &mut position)? {
        if open.kind != TokenKind::LParen {
            continue;
        }
        let mut after = position;
        let Some(keyword) = next(&lexer, &mut after)? else { break };
        let (replacement, declaration) = if removed_fields.remove(&keyword.offset) {
            (None, None)
        } else if keyword.src(text) == "local" {
            let Some(id) = next(&lexer, &mut after)? else { break };
            let remove = removed.remove(&id.offset);
            let replacement = reordered.get(&id.offset).copied();
            if !remove && replacement.is_none() {
                continue;
            }
            (replacement, Some(id.offset))
        } else {
            continue;
        };
        let mut depth = 1;
        while depth > 0 {
            match next(&lexer, &mut after)?.ok_or("unclosed emitted local declaration")?.kind {
                TokenKind::LParen => depth += 1,
                TokenKind::RParen => depth -= 1,
                _ => (),
            }
        }
        let span = open.offset..after;
        if let (Some(_), Some(offset)) = (replacement, declaration) {
            declarations.insert(offset, &text[span.clone()]);
        }
        edits.push((span, replacement));
        position = after;
        pending -= 1;
        if pending == 0 {
            break;
        }
    }
    if pending != 0 {
        return Err("missing emitted local declaration".into());
    }
    let mut output = String::with_capacity(text.len());
    let mut copied = 0;
    for (span, replacement) in edits {
        output.push_str(&text[copied..span.start]);
        if let Some(offset) = replacement {
            output.push_str(declarations[&offset]);
        }
        copied = span.end;
    }
    output.push_str(&text[copied..]);
    Ok(Some(output))
}

#[cfg(test)]
mod tests {
    use super::{assemble, assemble_module};

    fn unpruned(text: String, details: bool) -> Result<(String, Vec<u8>, super::Report), String> {
        assemble_module(text, details, false, false, false)
    }

    #[test]
    fn trims_only_unreferenced_named_declarations() {
        let source = r#"(module (memory 1) (data (i32.const 0) "(local $dead i32)")
            (func $f (param $arg i32) (result i32)
                (local (; comment ;) $dead i32) (local $keep i32)
                (local.set $keep (local.get $arg)) (local.get $keep))
            (func $g (local $dead i32) (drop (local.get $dead))))"#;
        let (text, wasm, report) = unpruned(source.into(), true).unwrap();
        assert_eq!(report.local_declarations_before, 3);
        assert_eq!(report.local_declarations_after, 2);
        assert!(text.contains(r#""(local $dead i32)""#));
        assert!(!text.contains("comment"));
        assert_eq!(wasm, wat::parse_str(&text).unwrap());
    }

    #[test]
    fn numeric_indices_keep_their_original_positions() {
        let source = "(module (func (result i32) (local $first i32) (local $second i32) (local.get 1)))";
        let (text, wasm, report) = unpruned(source.into(), false).unwrap();
        assert_eq!(text, source);
        assert_eq!(report.local_declarations_after, 2);
        assert_eq!(wasm, wat::parse_str(source).unwrap());
    }

    #[test]
    fn shorter_indices_reorder_declarations_and_reassemble() {
        use std::fmt::Write;
        let mut source = String::from("(module (func (param $first i32) (result i32)");
        for index in 0..130 {
            write!(source, "(local $n{index} i32)").unwrap();
        }
        for index in 0..130 {
            write!(source, "(local.set $n{index} (local.get $first))").unwrap();
        }
        for _ in 0..20 {
            source.push_str("(drop (local.get $n129))");
        }
        source.push_str("(local.get $n129)))");
        let (text, wasm, report) = unpruned(source.clone(), true).unwrap();
        assert_eq!(report.encoding_bytes_saved, 21);
        assert!(text.find("(local $n129").unwrap() < text.find("(local $n0").unwrap());
        assert_eq!(wasm, wat::parse_str(&text).unwrap());
    }

    #[test]
    fn pruning_preserves_named_roots_and_numeric_references() {
        let source = r#"(module
            (global $keep i32 (i32.const 42))
            (global $unused i32 (i32.const 99))
            (func $helper (result i32) (global.get $keep))
            (func $dead (local $l i32))
            (func $root (result i32) (call $helper))
            (export "root" (func $root)))"#;
        let (text, wasm, report) = assemble(source.into(), false, false).unwrap();
        assert_eq!(report.module_compaction.removed_functions, 1);
        assert_eq!(report.module_compaction.removed_globals, 1);
        assert!(report.module_compaction.removed_debug_bytes > 0);
        assert!(!text.contains("$unused") && !text.contains("$dead"));
        assert!(text.contains("$keep") && text.contains("$helper"));
        let (reassembled, _) = crate::wasm_prune::strip_debug_names(wat::parse_str(text).unwrap()).unwrap();
        assert_eq!(wasm, reassembled);
        let numeric = r#"(module (func $keep) (func (export "root") (call 0)))"#;
        let (text, _, report) = assemble(numeric.into(), false, false).unwrap();
        assert_eq!(text, numeric);
        assert_eq!(report.module_compaction.removed_functions, 0);
    }

    #[test]
    fn invalid_named_declarations_and_uses_are_rejected() {
        for source in [
            "(module (func (local $dup i32) (local $dup i32)))",
            "(module (func (drop (local.get $missing))))",
        ] {
            assert!(unpruned(source.into(), false).is_err());
        }
    }
}
