//! Keep only the named locals referenced by the emitted instructions.
use crate::wasm_temporaries::placement;
use serde::Serialize;
use std::collections::{HashMap, HashSet};
use wast::{
    core::{FuncKind, Instruction, ModuleField, ModuleKind},
    token::Index,
    Wat,
};

#[derive(Clone, Default, Serialize)]
pub struct Report {
    #[serde(skip_serializing_if = "Option::is_none")]
    expression_placement: Option<placement::Report>,
    local_declarations_before: usize,
    local_declarations_after: usize,
    encoding_bytes_saved: usize,
    temporary_transport: crate::wasm_temporaries::Report,
    pub(crate) module_compaction: crate::wasm_prune::Report,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    function_local_counts: Vec<Function>,
    #[serde(skip_serializing_if = "Option::is_none")]
    retained_functions: Option<Vec<String>>,
}

#[derive(Clone, Serialize)]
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

#[derive(Clone)]
pub(crate) struct Assembly {
    pub wasm: Vec<u8>,
    pub locals: Report,
    pub compaction: std::rc::Rc<crate::wasm_compact::generated::Report>,
    pub release_plan: crate::wasm_compact::ReleasePlan,
}

pub(crate) fn assemble(
    plan: placement::Plan<'_>,
    details: bool,
    release_global_markers: bool,
) -> Result<Assembly, String> {
    assemble_after(plan, details, release_global_markers, None, None)
}

pub(crate) fn assemble_after(
    plan: placement::Plan<'_>,
    details: bool,
    release_global_markers: bool,
    previous: Option<&crate::wasm_compact::ReleasePlan>,
    proofs: Option<&mut [crate::wasm_temporaries::Proofs; 2]>,
) -> Result<Assembly, String> {
    let placement::Plan {
        mut module,
        records,
        expressions,
    } = plan;
    let report = prepare(&mut module, details, true, true, Some(records), &expressions, proofs)?;
    let Wat::Module(module) = &mut module else {
        unreachable!()
    };
    let (plan, compaction) = crate::wasm_compact::generated::optimize_ast(module, release_global_markers, previous)?;
    Ok(Assembly {
        wasm: plan.encode()?,
        locals: report,
        compaction: compaction.into(),
        release_plan: plan,
    })
}

fn prepare<'a>(
    wat: &mut Wat<'a>,
    details: bool,
    compact: bool,
    release_global_markers: bool,
    records: Option<crate::wasm_commands::Records>,
    expressions: &'a [placement::Pending],
    mut proofs: Option<&mut [crate::wasm_temporaries::Proofs; 2]>,
) -> Result<Report, String> {
    let Wat::Module(module) = wat else {
        return Err("expected emitted Wasm module".into());
    };
    let ModuleKind::Text(fields) = &mut module.kind else {
        return Err("expected emitted text module".into());
    };
    let mut report = Report::default();
    if compact {
        if let Some((unused, functions)) = crate::wasm_prune::unused(fields, records.as_ref()) {
            report.module_compaction.removed_functions = functions;
            report.module_compaction.removed_globals = unused.len() - functions;
            fields.retain(|field| match field {
                ModuleField::Func(function) => !unused.contains(&function.span.offset()),
                ModuleField::Global(global) => !unused.contains(&global.span.offset()),
                _ => true,
            });
        }
    }
    if details {
        report.retained_functions = Some(
            fields
                .iter()
                .filter_map(|field| match field {
                    ModuleField::Func(f) if matches!(f.kind, FuncKind::Inline { .. }) => {
                        f.id.map(|id| id.name().to_owned())
                    }
                    _ => None,
                })
                .collect(),
        );
    }
    for field in fields.iter_mut() {
        let ModuleField::Func(function) = field else { continue };
        let FuncKind::Inline { locals, expression } = &mut function.kind else {
            continue;
        };
        let before = locals.len();
        let mut saved = 0;
        if before > 0 {
            let mut declared = HashSet::new();
            let parameters = function.ty.inline.as_ref().into_iter().flat_map(|ty| &ty.params);
            for id in parameters
                .filter_map(|(id, _, _)| *id)
                .chain(locals.iter().filter_map(|local| local.id))
            {
                if !declared.insert(id.name()) {
                    return Err(format!("duplicate emitted local ${}", id.name()));
                }
            }
            let mut counts = HashMap::new();
            let mut numeric = false;
            let positions = records
                .as_ref()
                .map(|map| map[&function.span.offset()].locals.as_slice());
            for instruction in crate::wasm_commands::selected(&expression.instrs, positions) {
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
                    Some(id) if !counts.contains_key(id.name()) => false,
                    _ => true,
                });
                if function.ty.index.is_none()
                    && declarations.iter().all(|local| {
                        use wast::core::ValType;
                        local.id.is_some()
                            && match local.ty {
                                ValType::I32 | ValType::I64 | ValType::F32 | ValType::F64 | ValType::V128 => true,
                                ValType::Ref(ty) => {
                                    ty == wast::core::RefType::func() || ty == wast::core::RefType::r#extern()
                                }
                            }
                    })
                {
                    let base = function.ty.inline.as_ref().map_or(0, |ty| ty.params.len());
                    let before = local_cost(&declarations, &counts, base);
                    let mut ordered = declarations.clone();
                    ordered.sort_by_key(|local| std::cmp::Reverse(counts[local.id.unwrap().name()]));
                    let after = local_cost(&ordered, &counts, base);
                    if after < before {
                        saved = before - after;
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
                function: function
                    .id
                    .map_or_else(|| format!("@{}", function.span.offset()), |id| id.name().to_owned()),
                before,
                after: locals.len(),
                encoding_bytes_saved: saved,
            });
        }
    }
    if compact {
        let (placement, placed) = placement::place(fields, expressions, records, proofs.as_mut().map(|p| &mut p[0]))?;
        report.expression_placement = Some(placement);
        report.temporary_transport = crate::wasm_temporaries::transport(fields, true, placed, proofs.map(|p| &mut p[1]))?;
    }
    if release_global_markers {
        crate::wasm_compact::release_globals::mark(fields)?;
    }
    Ok(report)
}

#[cfg(test)]
pub(crate) fn fixture(text: &str, compact: bool, markers: bool) -> Result<(Vec<u8>, Report), String> {
    let buffer = wast::parser::ParseBuffer::new(text).map_err(|e| e.to_string())?;
    let module = wast::parser::parse::<Wat>(&buffer).map_err(|e| e.to_string())?;
    let mut wat = module;
    let mut report = prepare(&mut wat, true, compact, markers, None, &[], None)?;
    let wasm = wat.encode().map_err(|error| error.to_string())?;
    drop(wat);

    let wasm = if compact {
        let (wasm, saved) = crate::wasm_prune::strip_debug_names(wasm)?;
        report.module_compaction.removed_debug_bytes = saved;
        wasm
    } else {
        wasm
    };
    Ok((wasm, report))
}

#[cfg(test)]
mod tests {
    use super::fixture;

    #[test]
    fn trims_only_unreferenced_named_declarations() {
        let source = r#"(module (memory 1) (data (i32.const 0) "(local $dead i32)")
            (func $f (param $arg i32) (result i32)
                (local (; comment ;) $dead i32) (local $keep i32)
                (local.set $keep (local.get $arg)) (local.get $keep))
            (func $g (local $dead i32) (drop (local.get $dead))))"#;
        let (wasm, report) = fixture(source.as_ref(), false, false).unwrap();
        assert_eq!(report.local_declarations_before, 3);
        assert_eq!(report.local_declarations_after, 2);
        let expected = source.replace("(local (; comment ;) $dead i32)", "");
        assert_eq!(wasm, wat::parse_str(expected).unwrap());
    }

    #[test]
    fn numeric_indices_keep_their_original_positions() {
        let source = "(module (func (result i32) (local $first i32) (local $second i32) (local.get 1)))";
        let (wasm, report) = fixture(source.as_ref(), false, false).unwrap();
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
        let (wasm, report) = fixture(source.as_ref(), false, false).unwrap();
        assert_eq!(report.encoding_bytes_saved, 21);
        let expected = source
            .replace("(local $n129 i32)", "")
            .replace("(local $n0 i32)", "(local $n129 i32)(local $n0 i32)");
        assert_eq!(wasm, wat::parse_str(expected).unwrap());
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
        let (wasm, report) = fixture(source.as_ref(), true, false).unwrap();
        assert_eq!(report.module_compaction.removed_functions, 1);
        assert_eq!(report.module_compaction.removed_globals, 1);
        assert!(report.module_compaction.removed_debug_bytes > 0);
        let text = source
            .replace("(global $unused i32 (i32.const 99))", "")
            .replace("(func $dead (local $l i32))", "");
        let (reassembled, _) = crate::wasm_prune::strip_debug_names(wat::parse_str(text).unwrap()).unwrap();
        assert_eq!(wasm, reassembled);
        let numeric = r#"(module (func $keep) (func (export "root") (call 0)))"#;
        let (_, report) = fixture(numeric, true, false).unwrap();
        assert_eq!(report.module_compaction.removed_functions, 0);
    }

    #[test]
    fn invalid_named_declarations_and_uses_are_rejected() {
        for source in [
            "(module (func (local $dup i32) (local $dup i32)))",
            "(module (func (drop (local.get $missing))))",
        ] {
            assert!(fixture(source, false, false).is_err());
        }
    }
}
