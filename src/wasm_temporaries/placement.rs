//! Delay creating expression caches until the request call graph is known.
//! Function bodies here have no parameters or locals. A body that needs
//! scratch locals lives in its own compute function.
use super::{body, recursive, request_activations, request_paths::shared_activations, Graph, Placed, I};
use std::collections::{HashMap, HashSet};
use wast::{
    core::{
        BlockType, Expression, FuncKind, FunctionType, Global, GlobalKind, GlobalType, InlineExport, ModuleField,
        TypeUse, ValType,
    },
    token::{Id, Index},
};

/// Assembly starts with the AST and its use sites. No function templates
/// or expression bodies need to be retained across this boundary.
pub(crate) struct Plan<'a> {
    pub module: wast::Wat<'a>,
    pub records: crate::wasm_commands::Records,
    pub expressions: std::rc::Rc<[Pending]>,
}

#[derive(PartialEq, Eq)]
pub(crate) struct Pending {
    name: String,
    value: String,
    done: Option<String>,
}
impl Pending {
    pub(crate) fn new(id: u32, non_nil: bool) -> Self {
        Self {
            name: format!("e{id}"),
            value: format!("v{id}"),
            done: (!non_nil).then(|| format!("d{id}")),
        }
    }
}

#[derive(Clone, Default, serde::Serialize)]
pub(crate) struct Report {
    candidates: usize,
    inlined: usize,
    uncached_functions: usize,
    cached_functions: usize,
    globals: usize,
}

fn slot(id: Id<'_>) -> ModuleField<'_> {
    ModuleField::Global(Global {
        span: id.span(),
        id: Some(id),
        name: None,
        exports: InlineExport { names: vec![] },
        ty: GlobalType {
            ty: ValType::I32,
            mutable: true,
            shared: false,
        },
        kind: GlobalKind::Inline(Expression::one(I::i32_const(0))),
    })
}

pub(crate) fn place<'a>(
    fields: &mut Vec<ModuleField<'a>>,
    pending: &'a [Pending],
    records: Option<crate::wasm_commands::Records>,
    proofs: Option<&mut super::Proofs>,
) -> Result<(Report, Option<Placed<'a>>), String> {
    let mut report = Report {
        candidates: pending.len(),
        ..Report::default()
    };
    if pending.is_empty() && records.is_none() {
        return Ok((report, None));
    }
    let mut graph =
        Graph::from_records(fields, records).ok_or("unsupported request call graph for expression placement")?;
    let mut cyclic = recursive(&graph.functions);
    let (mut owned, mut once, _) = request_activations(fields, &graph, &cyclic);
    shared_activations(fields, &graph, &owned, &mut once, proofs);
    let mut inline = HashMap::new();
    let mut leaves = HashMap::new();
    let mut callers = HashSet::new();
    let mut globals = Vec::new();
    for p in pending {
        let Some(&id) = graph.function_ids.get(p.name.as_str()) else {
            continue;
        }; // pruned
        let info = &graph.functions[id];
        if once[id] {
            // Only substitute leaf reads. The unique call is the original
            // evaluation point, even for a mutable global or a nil result.
            if info.callers.len() == 1 {
                if let [I::global_get(index)] = body(fields, info) {
                    let caller = &graph.functions[info.callers[0]];
                    if body(fields, caller)
                        .iter()
                        .any(|op| matches!(op, I::call(Index::Id(name)) if name.name() == p.name))
                    {
                        inline.insert(p.name.as_str(), *index);
                        leaves.insert(id, info.callers[0]);
                        callers.insert(info.callers[0]);
                        report.inlined += 1;
                        continue;
                    }
                }
            }
            report.uncached_functions += 1;
            continue;
        }
        let field = info.field;
        graph.functions[id].guard_changed();
        let start = fields.len() + globals.len();
        let ModuleField::Func(f) = &mut fields[field] else {
            unreachable!()
        };
        let FuncKind::Inline { expression, .. } = &mut f.kind else {
            unreachable!()
        };
        let value = Id::new(&p.value, f.span);
        let done = p.done.as_ref().map(|s| Id::new(s, f.span));
        graph.cache_slot(start, value, id, if done.is_some() { 1 } else { 2 })?;
        globals.push(slot(value));
        if let Some(flag) = done {
            graph.cache_slot(start + 1, flag, id, 1)?;
            globals.push(slot(flag));
        }
        let mut ops = Vec::with_capacity(expression.instrs.len() + 8);
        ops.extend([
            I::global_get(Index::Id(done.unwrap_or(value))),
            I::i32_eqz,
            I::if_(Box::new(BlockType {
                label: None,
                label_name: None,
                ty: TypeUse {
                    index: None,
                    inline: Some(FunctionType {
                        params: Box::new([]),
                        results: Box::new([]),
                    }),
                },
            })),
        ]);
        ops.extend(std::mem::take(&mut expression.instrs).into_vec());
        ops.push(I::global_set(Index::Id(value)));
        if let Some(flag) = done {
            ops.extend([I::i32_const(1), I::global_set(Index::Id(flag))]);
        }
        ops.extend([I::end(None), I::global_get(Index::Id(value))]);
        expression.instrs = ops.into_boxed_slice();
        report.cached_functions += 1;
    }
    for caller in callers {
        let field = &mut fields[graph.functions[caller].field];
        let ModuleField::Func(f) = field else { continue };
        let FuncKind::Inline { expression, .. } = &mut f.kind else {
            continue;
        };
        for op in expression.instrs.iter_mut() {
            if let I::call(Index::Id(name)) = op {
                if let Some(&index) = inline.get(name.name()) {
                    *op = I::global_get(index);
                }
            }
        }
        graph.update_getter(fields, caller);
    }
    // Only leaf getters disappear. The new guard wraps a whole payload,
    // so it creates no paths between calls and introduces no new calls.
    // Keep function indices aligned with Graph::new after pruning.
    let mut kept = 0;
    for id in 0..graph.functions.len() {
        if !leaves.contains_key(&id) {
            cyclic[kept] = cyclic[id];
            owned[kept] = owned[id];
            once[kept] = once[id];
            kept += 1;
        }
    }
    owned.truncate(kept);
    once.truncate(kept);
    cyclic.truncate(kept);
    report.globals = globals.len();
    fields.extend(globals);
    graph.inline_leaves(fields, &leaves);
    #[cfg(test)]
    graph.check(fields);
    Ok((
        report,
        Some(Placed {
            graph,
            cyclic,
            owned,
            once,
        }),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use wast::{
        core::ModuleKind,
        parser::{self, ParseBuffer},
        Wat,
    };

    fn compile(code: &str, expressions: &[(u32, bool, &str)]) -> Report {
        let pending: Vec<_> = expressions
            .iter()
            .map(|&(id, non_nil, _)| Pending::new(id, non_nil))
            .collect();
        let definitions: String = expressions
            .iter()
            .map(|(id, _, body)| format!("(func $e{id} (result i32) {body})"))
            .collect();
        let text = format!(
            r#"(module
            (global $used (mut i32) (i32.const 0))
            (global $input (mut i32) (i32.const 0))
            (func (export "wit_call") (param $x i32) (result i32 i32 i32)
                (if (global.get $used)
                    (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
                (global.set $used (i32.const 1))
                (i32.const 0) {code} (i32.const 0)) {definitions})"#
        );
        let buffer = ParseBuffer::new(&text).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { unreachable!() };
        let ModuleKind::Text(fields) = &mut module.kind else {
            unreachable!()
        };
        let (report, facts) = place(fields, &pending, None, None).unwrap();
        let graph = Graph::new(fields).unwrap();
        let (owned, mut once, _) = request_activations(fields, &graph, &recursive(&graph.functions));
        shared_activations(fields, &graph, &owned, &mut once, None);
        let facts = facts.unwrap();
        assert_eq!(facts.owned, owned);
        assert_eq!(facts.once, once);
        wasmparser::Validator::new()
            .validate_all(&wat.encode().unwrap())
            .unwrap();
        report
    }

    #[test]
    fn inline_at_unique_use_and_keep_exclusive_arms_uncached() {
        let report = compile(
            "(if (result i32) (local.get $x) (then (call $e2)) (else (call $e2)))",
            &[
                (1, false, "(global.get $input)"),
                (2, true, "(i32.add (call $e1) (i32.const 1))"),
            ],
        );
        assert_eq!((report.inlined, report.uncached_functions, report.globals), (1, 1, 0));
    }

    #[test]
    fn a_shared_continuation_does_not_require_caches_on_exclusive_paths() {
        let expressions = [
            (1, false, "(global.get $input)"),
            (2, false, "(call $e1)"),
            (3, false, "(call $e2)"),
            (4, false, "(call $e2)"),
        ];
        let exclusive = compile(
            "(if (result i32) (local.get $x) (then (call $e3)) (else (call $e4)))",
            &expressions,
        );
        assert_eq!((exclusive.inlined, exclusive.uncached_functions, exclusive.globals), (1, 3, 0));
        let both = compile("(i32.add (call $e3) (call $e4))", &expressions);
        assert_eq!((both.cached_functions, both.globals), (2, 4));
    }

    #[test]
    fn loop_with_single_call_site_keeps_nil_flag() {
        let report = compile(
            "(loop $again (drop (call $e1)) (br_if $again (local.get $x))) (i32.const 0)",
            &[(1, false, "(global.get $input)")],
        );
        assert_eq!((report.cached_functions, report.globals), (1, 2));
    }

    #[test]
    fn multiple_uses_keep_non_nil_cache_without_flag() {
        let report = compile("(i32.add (call $e1) (call $e1))", &[(1, true, "(i32.const 42)")]);
        assert_eq!((report.cached_functions, report.globals), (1, 1));
    }
}
