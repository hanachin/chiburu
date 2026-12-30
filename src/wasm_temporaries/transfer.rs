//! The Wasm signature limit applies before Binaryen or GC lowering.
//! A caller fills this window immediately before a direct call. The callee
//! drains it into locals before its first instruction, and writes results
//! only on exit. No value in transit spans a nested call or suspension.
use super::{Graph, Transfers, I};
use wast::{
    core::{GlobalKind, MemArg, MemArgTarget, MemoryKind, ModuleField},
    token::{Index, Span},
};

const PARAMS: usize = 1000 - 2; // allow the state and host references
const RESULTS: usize = 1000;

#[derive(Default)]
pub(super) struct Window {
    base: i32,
    pub(super) words: usize,
}

impl Window {
    pub(super) fn reserve(fields: &mut [ModuleField<'_>], graph: &Graph<'_>, plans: &mut [Transfers]) -> Option<Self> {
        let mut words = 0;
        for (function, plan) in graph.functions.iter().zip(plans.iter_mut()) {
            let ModuleField::Func(f) = &fields[function.field] else { continue };
            let returns = f.ty.inline.as_ref().map_or(0, |ty| ty.results.len());
            let inputs = PARAMS.saturating_sub(function.arity);
            let outputs = RESULTS.saturating_sub(returns);
            if plan.params.len() > inputs {
                plan.input_tail = plan.params.split_off(inputs);
                plan.locals.extend(&plan.input_tail);
            }
            if plan.results.len() + plan.request_results.len() > outputs {
                if plan.results.len() > outputs {
                    plan.output_tail = plan.results.split_off(outputs);
                }
                plan.output_tail.extend(plan.request_results.split_off(outputs - plan.results.len()));
            }
            words = words.max(plan.input_tail.len()).max(plan.output_tail.len());
        }
        if words == 0 { return Some(Self::default()); }

        // The generated request ABI owns [0, heap) including the data,
        // scratch and frame ranges. Move the input guard and allocator
        // together. No mutable globals survive in the GC module.
        let mut heap = None;
        let mut floor = None;
        let mut limits = None;
        let mut text_entry = false;
        for field in fields {
            match field {
                ModuleField::Global(g) => {
                    // An externref entry spills its input via the allocator.
                    // Its unused linear-input guard can already be pruned.
                    text_entry |= g.id.is_some_and(|id| id.name() == "text_input");
                    let GlobalKind::Inline(init) = &mut g.kind else { continue };
                    let [I::i32_const(start)] = init.instrs.as_mut() else { continue };
                    match g.id.map(|id| id.name()) {
                        Some("heap") => heap = Some(start),
                        Some("request_floor") => floor = Some(start),
                        _ => {}
                    }
                }
                ModuleField::Memory(m) => {
                    let MemoryKind::Normal(ty) = &mut m.kind else { return None };
                    limits = Some(&mut ty.limits);
                }
                _ => {}
            }
        }
        let (heap, limits) = (heap?, limits?);
        let base = *heap;
        if base < 0 || floor.as_deref().map_or(!text_entry, |start| *start != base) { return None; }
        // Ordinary String pointers are eight-byte aligned. Bit 2 identifies
        // a view, so an odd number of words must not shift the allocator.
        let bytes = i32::try_from(words).ok()?.checked_mul(4)?;
        let end = base.checked_add(bytes)?.checked_add(7)? & !7;
        let pages = (end as u64).div_ceil(65536);
        if limits.max.is_some_and(|max| pages > max) { return None; }
        limits.min = limits.min.max(pages);
        *heap = end;
        if let Some(floor) = floor { *floor = end; }
        Some(Self { base, words })
    }

    fn address(&self, i: usize) -> i32 { self.base + 4 * i as i32 }

    fn memory() -> MemArg<'static> {
        MemArg { align: 4, offset: 0, target: MemArgTarget::Memory(Index::Num(0, Span::from_offset(0))), ordering: None }
    }

    pub(super) fn write<'a>(&self, body: &mut Vec<I<'a>>, graph: &Graph<'a>, slots: &[usize]) {
        for (i, &slot) in slots.iter().enumerate() {
            body.extend([I::i32_const(self.address(i)), I::local_get(Index::Id(graph.slots[slot].name)),
                I::i32_store(Self::memory())]);
        }
    }

    pub(super) fn read<'a>(&self, body: &mut Vec<I<'a>>, graph: &Graph<'a>, slots: &[usize]) {
        for (i, &slot) in slots.iter().enumerate() {
            body.extend([I::i32_const(self.address(i)), I::i32_load(Self::memory()),
                I::local_set(Index::Id(graph.slots[slot].name))]);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{GlobalKind, I, ModuleField};
    use std::fmt::Write;
    use wast::{core::ModuleKind, parser, Wat};

    #[test]
    fn a_wide_return_and_the_next_call_share_only_the_transfer_window() {
        let mut source = String::from(r#"(module
            (memory 1 2)
            (global $heap (mut i32) (i32.const 65528))
            (global $request_floor i32 (i32.const 65528))
            (global $used (mut i32) (i32.const 0))"#);
        for i in 0..1004 {
            write!(source, "(global $s{i} (mut i32) (i32.const 0))").unwrap();
        }
        source.push_str("(func $step (param i32) (result i32) (local i32)");
        for i in 0..1004 {
            write!(source, "(local.set 1 (i32.add (local.get 1) (global.get $s{i})))
                (global.set $s{i} (i32.add (local.get 0) (i32.const {i})))").unwrap();
        }
        source.push_str(r#"
            (if (local.get 0) (then (return (local.get 1))))
            (local.get 1))
          (func $run (param i32) (result i32)
            (drop (call $step (i32.const 42)))
            (call $step (local.get 0)))
          (func (export "wit_call") (param i32) (result i32 i32 i32)
            (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
            (global.set $used (i32.const 1))
            (global.get $heap) (global.get $request_floor) (call $run (local.get 0))))"#);
        // A text entry spills its argument, so there is no raw input
        // pointer to guard. Dead-global elimination can drop request_floor.
        let text_source = source.replace("(global $request_floor i32 (i32.const 65528))",
            "(global $text_input (mut i32) (i32.const 0))")
            .replace("(global.get $request_floor)", "(global.get $text_input)");
        let text_buffer = parser::ParseBuffer::new(&text_source).unwrap();
        let mut text = parser::parse::<Wat>(&text_buffer).unwrap();
        let Wat::Module(module) = &mut text else { unreachable!() };
        let ModuleKind::Text(fields) = &mut module.kind else { unreachable!() };
        assert_eq!(super::super::localize_application(fields, None).transfer_words, 7);
        assert!(fields.iter().any(|field| matches!(field,
            ModuleField::Global(g) if g.id.map(|id| id.name()) == Some("heap")
                && matches!(&g.kind, GlobalKind::Inline(init)
                    if matches!(init.instrs.as_ref(), [I::i32_const(65560)])))));
        wasmparser::Validator::new().validate_all(&text.encode().unwrap()).unwrap();

        let buffer = parser::ParseBuffer::new(&source).unwrap();
        let mut wat = parser::parse::<Wat>(&buffer).unwrap();
        let Wat::Module(module) = &mut wat else { unreachable!() };
        let ModuleKind::Text(fields) = &mut module.kind else { unreachable!() };
        let report = super::super::localize_application(fields, None);
        assert_eq!(report.transfer_words, 7);
        for name in ["heap", "request_floor"] {
            assert!(fields.iter().any(|field| matches!(field,
                ModuleField::Global(g) if g.id.map(|id| id.name()) == Some(name)
                    && matches!(&g.kind, GlobalKind::Inline(init)
                        if matches!(init.instrs.as_ref(), [I::i32_const(65560)])))));
        }
        let wasm = wat.encode().unwrap();
        wasmparser::Validator::new().validate_all(&wasm).unwrap();
        if let Some(dir) = std::env::var_os("CHIBURU_LOCAL_GLOBALS_TEST_OUTPUT") {
            std::fs::write(std::path::PathBuf::from(dir).join("wide-request.wasm"), wasm).unwrap();
        }
    }
}
