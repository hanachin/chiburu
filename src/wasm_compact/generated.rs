//! Size passes for closed, single-request Wasm emitted by the native lowerer.
use super::binary::Result;

#[path = "arguments.rs"]
mod arguments;
#[path = "families.rs"]
mod families;
#[path = "simplify_generated.rs"]
mod simplify_generated;
use serde::Serialize;
use std::{collections::HashMap, ops::Range};
use wasmparser::{ExternalKind, ValType, Validator, WasmFeatures};
#[derive(Default, Serialize)]
pub struct Report {
    input_bytes: usize,
    output_bytes: usize,
    rounds: Vec<Round>,
    #[serde(skip_serializing_if = "Option::is_none")]
    shared_bodies: Option<families::Report>,
    #[serde(skip_serializing_if = "Option::is_none")]
    post_sharing: Option<super::Report>,
    #[serde(skip_serializing_if = "Option::is_none")]
    arguments: Option<arguments::Report>,
    argument_rounds: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    simplification: Option<simplify_generated::Report>,
    #[serde(skip_serializing_if = "Option::is_none")]
    skipped: Option<String>,
}

#[derive(Default, Serialize)]
struct Round {
    input_bytes: usize,
    output_bytes: usize,
    removed_caches: usize,
    shared_functions: usize,
    inlined_functions: usize,
    unused_functions: usize,
    removed_globals: usize,
}

#[path = "resolved.rs"]
mod resolved;
use resolved::{Body, Module};
use std::sync::Arc;
use wasm_encoder::{BlockType, Instruction as Operator};
fn read<T>(result: wasmparser::Result<T>) -> Result<T> {
    result.map_err(|error| error.to_string())
}

fn validator() -> Validator {
    // No proposals that add function or global index operands other than the
    // numeric instruction set, direct calls, and reference types checked below.
    Validator::new_with_features(WasmFeatures::WASM2)
}

#[derive(Clone, Copy)]
struct Call {
    target: usize,
    in_loop: bool,
}

struct Function {
    calls: Range<usize>,
    instructions: Range<usize>,
    cache: Option<Cache>,
    inlinable: bool,
}

struct Cache {
    payload: Range<usize>,
    value: usize,
    done: Option<usize>,
    constant: bool,
}

fn scan_function(
    body: &Body<'_>,
    signature: &wasmparser::FuncType,
    calls: &mut Vec<Call>,
    globals: &mut [usize],
) -> Result<Function> {
    use wasm_encoder::Instruction::*;
    let no_locals = body.locals.is_empty();
    let start = 0;
    let end = body.ops.len() - 1;
    let mut can_move = no_locals && signature.params().is_empty();
    let mut cache_shape = can_move && signature.results() == [ValType::I32];
    let mut depth = 0;
    let mut loop_depth = None;
    let first_call = calls.len();
    let mut payload_start = 0;
    let mut guard_end = 0;
    let mut suffix = std::collections::VecDeque::new();
    let mut n = 0;
    let mut done = 0;
    for (offset, op) in body.ops.iter().enumerate() {
        match op {
            Call(function_index) => calls.push(self::Call {
                target: *function_index as usize,
                in_loop: loop_depth.is_some(),
            }),
            GlobalGet(global_index) | GlobalSet(global_index) => {
                globals[*global_index as usize] += 1;
            }
            Loop { .. } => {
                depth += 1;
                loop_depth.get_or_insert(depth);
            }
            Block { .. } | If { .. } => depth += 1,
            End => {
                if loop_depth == Some(depth) {
                    loop_depth = None;
                }
                depth -= 1;
                if depth == 0 && guard_end == 0 {
                    guard_end = offset;
                }
            }
            Else if depth == 1 => cache_shape = false,
            Br { .. } | BrIf { .. } | BrTable { .. } | Return | Unreachable => {
                can_move = false;
                cache_shape = false;
            }
            RefFunc { .. } | ReturnCall { .. } | CallIndirect { .. } => return Err("indirect or tail call".into()),
            _ => (),
        }
        if cache_shape && n < 3 {
            cache_shape = match (op, n) {
                (GlobalGet(global_index), 0) => {
                    done = *global_index as usize;
                    true
                }
                (I32Eqz, 1) => true,
                (If(BlockType::Empty), 2) => true,
                _ => false,
            };
            if cache_shape && n == 2 {
                payload_start = offset + 1;
            }
        } else if cache_shape {
            if suffix.len() == 6 {
                suffix.pop_front();
            }
            suffix.push_back((offset, op.clone()));
        }
        n += 1;
    }
    let cache = if cache_shape {
        let suffix = suffix.make_contiguous();
        let cache_tail = match suffix {
            [(payload_end, GlobalSet(value)), (_, I32Const(1)), (_, GlobalSet(mark)), (guard, End), (_, GlobalGet(load)), (last, End)]
                if value == load
                    && *value as usize != done
                    && *mark as usize == done
                    && *last == end
                    && *guard == guard_end =>
            {
                Some((*payload_end, *value as usize, Some(done), 10))
            }
            [.., (payload_end, GlobalSet(value)), (guard, End), (_, GlobalGet(load)), (last, End)]
                if value == load && *value as usize == done && *last == end && *guard == guard_end =>
            {
                Some((*payload_end, *value as usize, None, 8))
            }
            _ => None,
        };
        cache_tail
            .filter(|&(_, _, _, minimum)| n >= minimum)
            .map(|(payload_end, value, done, minimum)| {
                let payload = payload_start..payload_end;
                let constant = n == minimum && matches!(body.ops[payload.start], I32Const(_));
                Cache {
                    payload,
                    value,
                    done,
                    constant,
                }
            })
    } else {
        None
    };
    Ok(Function {
        calls: first_call..calls.len(),
        instructions: start..end,
        cache,
        inlinable: can_move,
    })
}

struct Rewrite<'m, 'a> {
    module: &'m Module<'a>,
    aliases: Vec<usize>,
    code: Vec<Range<usize>>,
    call_counts: Vec<usize>,
    inline: Vec<bool>,
    function_ids: Vec<usize>,
    global_ids: Vec<usize>,
}

impl<'m, 'a> Rewrite<'m, 'a> {
    fn plan(module: &'m Module<'a>, report: &mut Round) -> Result<Self> {
        let count = module.bodies.len();
        let mut calls = Vec::new();
        let mut raw_globals = vec![0; module.globals.len()];
        let mut functions = Vec::with_capacity(count);
        for (index, body) in module.bodies.iter().enumerate() {
            let signature = &module.types[module.signatures[index] as usize];
            functions.push(scan_function(body, signature, &mut calls, &mut raw_globals)?);
        }

        let mut public = vec![false; count];
        for export in &module.exports {
            let index = export.index as usize;
            if export.kind == ExternalKind::Global {
                raw_globals[index] += 1;
            } else if export.kind == ExternalKind::Func && index >= module.imports {
                public[index - module.imports] = true;
            }
        }
        let mut incoming = vec![0; module.imports + count];
        for call in &calls {
            incoming[call.target] += 1;
        }
        let entry = module.entry - module.imports;
        let mut once = vec![false; count];
        let mut pending = Vec::new();
        if incoming[module.entry] == 0 {
            once[entry] = true;
            pending.push(entry);
        }
        while let Some(index) = pending.pop() {
            for call in &calls[functions[index].calls.clone()] {
                if let Some(target) = call.target.checked_sub(module.imports) {
                    if !call.in_loop && incoming[call.target] == 1 && !public[target] && !once[target] {
                        once[target] = true;
                        pending.push(target);
                    }
                }
            }
        }

        let is_private_cache_slot = |index: usize, references: usize| {
            raw_globals[index] == references && module.globals[index] == [0x7f, 1, 0x41, 0, 0x0b]
        };
        let mut code = Vec::with_capacity(count);
        let mut aliases = Vec::with_capacity(count);
        let mut bodies = HashMap::new();
        for (index, function) in functions.iter().enumerate() {
            let range = if let Some(cache) = function.cache.as_ref().filter(|cache| {
                (once[index] || cache.constant)
                    && is_private_cache_slot(cache.value, if cache.done.is_some() { 2 } else { 3 })
                    && cache.done.is_none_or(|done| is_private_cache_slot(done, 2))
            }) {
                report.removed_caches += 1;
                cache.payload.clone()
            } else {
                function.instructions.clone()
            };
            // Local declarations are part of a function's identity. A removed
            // cache has no locals, and its payload is the complete new body.
            let body = &module.bodies[index];
            let key = (
                module.signatures[index],
                body.declarations(),
                body.encoded(range.clone()),
            );
            let alias = if public[index] {
                index
            } else {
                *bodies.entry(key).or_insert(index)
            };
            report.shared_functions += usize::from(alias != index);
            aliases.push(alias);
            code.push(range);
        }

        let mut call_counts = vec![0; count];
        pending.extend(public.iter().enumerate().filter_map(|(i, &value)| value.then_some(i)));
        for &index in &pending {
            call_counts[index] = 1;
        }
        // Use only the call edges of retained representatives. The cache
        // guards themselves contain no calls, so their removal preserves edges.
        while let Some(index) = pending.pop() {
            for call in &calls[functions[index].calls.clone()] {
                if let Some(target) = call.target.checked_sub(module.imports) {
                    let target = aliases[target];
                    if call_counts[target] == 0 {
                        pending.push(target);
                    }
                    call_counts[target] += 1;
                }
            }
        }

        let inline: Vec<_> = functions
            .iter()
            .enumerate()
            .map(|(index, function)| {
                // A small, branch-free body with no locals can be substituted in
                // the operand stack at its only call, even when that call is in a loop.
                call_counts[index] == 1
                    && !public[index]
                    && function.inlinable
                    && module.bodies[index].encoded(code[index].clone()).len() <= 64
            })
            .collect();
        report.inlined_functions = inline.iter().filter(|&&inline| inline).count();
        report.unused_functions = call_counts
            .iter()
            .enumerate()
            .filter(|&(i, &count)| count == 0 && aliases[i] == i)
            .count();
        Ok(Self {
            module,
            aliases,
            code,
            call_counts,
            inline,
            function_ids: vec![usize::MAX; count],
            global_ids: Vec::new(),
        })
    }

    fn operators(&self, index: usize) -> &[Operator<'a>] {
        &self.module.bodies[index].ops[self.code[index].clone()]
    }

    fn rewrite(&self, index: usize) -> Arc<Body<'a>> {
        let original = &self.module.bodies[index];
        // Retain both the instructions and their layout when renumbering
        // leaves the function unchanged. Most late folding rounds are sparse.
        if self.code[index] == (0..original.ops.len() - 1)
            && !self.operators(index).iter().any(|op| match *op {
                Operator::Call(id) if id as usize >= self.module.imports => {
                    let target = self.aliases[id as usize - self.module.imports];
                    self.inline[target] || self.function_ids[target] != id as usize
                }
                Operator::GlobalGet(id) | Operator::GlobalSet(id) => self.global_ids[id as usize] != id as usize,
                _ => false,
            })
        {
            return original.clone();
        }
        let mut ops = Vec::with_capacity(original.ops.len());
        let mut pending = vec![self.operators(index).iter()];
        while let Some(iter) = pending.last_mut() {
            let Some(op) = iter.next() else {
                pending.pop();
                continue;
            };
            match *op {
                Operator::Call(id) if id as usize >= self.module.imports => {
                    let target = self.aliases[id as usize - self.module.imports];
                    if self.inline[target] {
                        pending.push(self.operators(target).iter());
                    } else {
                        ops.push(Operator::Call(self.function_ids[target] as u32));
                    }
                }
                Operator::GlobalGet(id) => ops.push(Operator::GlobalGet(self.global_ids[id as usize] as u32)),
                Operator::GlobalSet(id) => ops.push(Operator::GlobalSet(self.global_ids[id as usize] as u32)),
                _ => ops.push(op.clone()),
            }
        }
        ops.push(Operator::End);
        Arc::new(Body::new(original.locals.clone(), ops))
    }

    fn finish(mut self, report: &mut Round) -> Result<Module<'a>> {
        let mut globals = vec![0; self.module.globals.len()];
        for export in &self.module.exports {
            if export.kind == ExternalKind::Global {
                globals[export.index as usize] += 1;
            }
        }
        let mut order = Vec::new();
        for (i, &calls) in self.call_counts.iter().enumerate() {
            if calls == 0 {
                continue;
            }
            if !self.inline[i] {
                order.push(i);
            }
            for op in self.operators(i) {
                match *op {
                    Operator::GlobalGet(global_index) | Operator::GlobalSet(global_index) => {
                        globals[global_index as usize] += 1;
                    }
                    _ => (),
                }
            }
        }
        // High fan-in should pay for the shortest LEB indices. Stable ties
        // keep builds deterministic and avoid churn from equal weights.
        order.sort_by_key(|&i| std::cmp::Reverse(self.call_counts[i]));
        for (id, &i) in order.iter().enumerate() {
            self.function_ids[i] = self.module.imports + id;
        }
        // Imported string constants own the prefix of the global index space.
        let imported = self.module.imported_globals;
        let mut global_order: Vec<_> = (0..globals.len()).filter(|&i| i < imported || globals[i] != 0).collect();
        global_order[imported..].sort_by_key(|&i| std::cmp::Reverse(globals[i]));
        self.global_ids = vec![usize::MAX; globals.len()];
        for (id, &i) in global_order.iter().enumerate() {
            self.global_ids[i] = id;
        }
        report.removed_globals = globals.len() - global_order.len();

        let mut output = self.module.clone();
        output.signatures = order.iter().map(|&i| self.module.signatures[i]).collect();
        output.bodies = order.iter().map(|&i| self.rewrite(i)).collect();
        output.starts = global_order.iter().map(|&i| self.module.starts[i]).collect();
        output.globals = global_order.iter().map(|&i| self.module.globals[i].clone()).collect();
        for e in &mut output.exports {
            let i = e.index as usize;
            match e.kind {
                ExternalKind::Func if i >= self.module.imports => {
                    e.index = self.function_ids[i - self.module.imports] as u32
                }
                ExternalKind::Global => e.index = self.global_ids[i] as u32,
                _ => (),
            }
        }
        output.refresh()?;
        Ok(output)
    }
}
fn fold_functions(module: &mut Module<'_>, rounds: &mut Vec<Round>) -> Result<()> {
    loop {
        let mut stats = Round {
            input_bytes: module.size(),
            ..Round::default()
        };
        let output = Rewrite::plan(module, &mut stats)?.finish(&mut stats)?;
        stats.output_bytes = output.size();
        if stats.output_bytes >= stats.input_bytes {
            break;
        }
        *module = output;
        rounds.push(stats);
    }
    Ok(())
}

pub fn optimize(input: Vec<u8>) -> Result<(Vec<u8>, Report)> {
    optimize_with_packing(input, true)
}

pub fn optimize_for_static(input: Vec<u8>) -> Result<(Vec<u8>, Report)> {
    optimize_with_packing(input, false)
}

pub(crate) fn optimize_with_packing(input: Vec<u8>, pack_initial_data: bool) -> Result<(Vec<u8>, Report)> {
    let bytes = input.len();
    let module = match Module::parse(&input) {
        Ok(m) => m,
        Err(reason) => {
            return Ok((
                input,
                Report {
                    input_bytes: bytes,
                    output_bytes: bytes,
                    skipped: Some(reason),
                    ..Report::default()
                },
            ))
        }
    };
    read(validator().validate_all(&input))?;
    let (plan, report) = optimize_module(module, pack_initial_data)?;
    Ok((plan.encode()?, report))
}
#[path = "generated/bindings.rs"]
mod bindings;
pub(crate) use bindings::relink;

pub(crate) fn optimize_ast(
    module: &mut wast::core::Module<'_>,
    markers: bool,
    previous: Option<&super::ReleasePlan>,
) -> Result<(super::ReleasePlan, Report)> {
    let mut resolved = Module::resolve(module)?;
    super::release_globals::check_resolved(&resolved.globals, &mut resolved.exports, markers)?;
    module.kind = wast::core::ModuleKind::Text(Vec::new());
    if let Some(previous) = previous.filter(|_| super::editing()) {
        let plan = super::ReleasePlan(resolved.layout_after(Some(&previous.0)));
        let report = Report { input_bytes: resolved.size(), output_bytes: plan.len(), ..Default::default() };
        return Ok((plan, report));
    }
    optimize_module(resolved, false)
}
fn optimize_module(mut module: Module<'_>, pack_initial_data: bool) -> Result<(super::ReleasePlan, Report)> {
    let mut report = Report {
        input_bytes: module.size(),
        ..Report::default()
    };
    if super::editing() {
        let plan = super::ReleasePlan(module.layout());
        report.output_bytes = plan.len();
        return Ok((plan, report));
    }
    let (simplified, stats) = simplify_generated::simplify(&module)?;
    if simplified.size() < module.size() {
        module = simplified;
        report.simplification = Some(stats);
    }
    fold_functions(&mut module, &mut report.rounds)?;
    while let Some((output, stats)) = arguments::project(&module)? {
        if output.size() >= module.size() {
            break;
        }
        module = output;
        report.argument_rounds += 1;
        if let Some(total) = &mut report.arguments {
            total.extend(stats);
        } else {
            report.arguments = Some(stats);
        }
        fold_functions(&mut module, &mut report.rounds)?;
    }
    // Delay control-flow outlining until similar specializations have shared their bodies.
    const POST_SHARING_LIMIT: usize = 8 * 1024 * 1024;
    let size = module.size();
    let mut best: Option<(super::ReleasePlan, families::Report, Option<super::Report>)> = None;
    for (literals, indexed_rows, packed) in [
        (false, false, false),
        (true, false, false),
        (true, true, false),
        (true, true, true),
    ] {
        let Some((mut output, stats)) = families::share(&module, literals, indexed_rows, packed)? else {
            continue;
        };
        if output.size() >= size {
            continue;
        }
        let mut late = None;
        if output.size() <= POST_SHARING_LIMIT {
            let mut stats = super::Report::new(output.size());
            super::run_passes(&mut output, &mut stats, super::Profile::Shared)?;
            late = Some(stats);
        }
        let mut output = super::ReleasePlan(output);
        if pack_initial_data {
            if let Some(late) = &mut late {
                output.pack(late)?;
            }
        }
        if best.as_ref().is_none_or(|(current, _, _)| output.len() < current.len()) {
            best = Some((output, stats, late));
        }
    }
    let input = if let Some((output, shared, late)) = best {
        report.shared_bodies = Some(shared);
        report.post_sharing = late;
        output
    } else {
        super::ReleasePlan(module.layout())
    };
    report.output_bytes = input.len();
    Ok((input, report))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn removes_private_single_use_cache_but_keeps_loop_and_initialized_state() {
        let input = wat::parse_str(
            r#"(module
          (global $source (mut i32) (i32.const 7))
          (global $value1 (mut i32) (i32.const 0))
          (global $value2 (mut i32) (i32.const 0))
          (global $done2 (mut i32) (i32.const 0))
          (global $value3 (mut i32) (i32.const 9))
          (global $done3 (mut i32) (i32.const 1))
          (func $once (result i32)
            (if (i32.eqz (global.get $value1)) (then
              (global.set $value1 (global.get $source))))
            (global.get $value1))
          (func $repeated (result i32)
            (if (i32.eqz (global.get $done2)) (then
              (global.set $value2 (global.get $source))
              (global.set $done2 (i32.const 1))))
            (global.get $value2))
          (func $already_cached (result i32)
            (if (i32.eqz (global.get $done3)) (then
              (global.set $value3 (i32.const 8))
              (global.set $done3 (i32.const 1))))
            (global.get $value3))
          (func $a (result i32) (i32.const 4))
          (func $b (result i32) (i32.const 4))
          (func (export "wit_call") (param $count i32) (result i32)
            (drop (call $once))
            (global.set $source (i32.const 12))
            (loop $again
              (drop (call $repeated))
              (global.set $source (i32.const 13))
              (br_if $again (local.tee $count (i32.sub (local.get $count) (i32.const 1)))))
            (i32.add (call $already_cached) (i32.add (call $a) (call $b)))))"#,
        )
        .unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let (output, report) = optimize(input.clone()).unwrap();
        assert!(output.len() < input.len());
        assert_eq!(report.rounds[0].removed_caches, 1);
        assert_eq!(report.rounds[0].removed_globals, 1);
        assert_eq!(report.rounds[0].shared_functions, 1);
        assert_eq!(Module::parse(&output).unwrap().globals.len(), 5);
    }

    #[test]
    fn leaves_function_table_indices_unmodified() {
        let input = wat::parse_str(
            r#"(module
          (table 1 funcref)
          (elem (i32.const 0) $target)
          (func $target)
          (func (export "wit_call") (call $target)))"#,
        )
        .unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let (output, report) = optimize(input.clone()).unwrap();
        assert_eq!(input, output);
        assert!(report.skipped.is_some());
    }
}

/// Decoder templates are closed modules. Their internal calls become
/// references to the corresponding helper indices in the destination.
pub(super) fn template(code: &crate::wasm_commands::Code, base: usize) -> Result<Vec<super::sequence::Sequence>> {
    use super::sequence::{indexed, Sequence};
    use wast::core::{FuncKind, ModuleField, ModuleKind};
    let arena = bumpalo::Bump::new();
    let (wast::Wat::Module(mut module), _) = crate::wasm_commands::module(&arena, code)? else {
        return Err("expected decoder module".into());
    };
    module.resolve().map_err(|e| e.to_string())?;
    let ModuleKind::Text(fields) = module.kind else {
        return Err("expected decoder fields".into());
    };
    let mut bodies = vec![];
    for field in fields {
        if let ModuleField::Func(f) = field {
            let FuncKind::Inline { locals, expression } = f.kind else {
                return Err("imported decoder".into());
            };
            let body = resolved::lower_body(&locals, &expression)?;
            let mut seq = Sequence::declarations(&body.locals);
            for (i, op) in body.ops.iter().enumerate() {
                if let Operator::Call(index) = op {
                    indexed(&mut seq, 0x10, base + *index as usize);
                } else {
                    seq.copy(&body.node(i), body.encoded(i..i + 1));
                }
            }
            bodies.push(seq);
        }
    }
    Ok(bodies)
}

#[cfg(test)]
mod direct_tests {
    use super::*;

    #[test]
    fn resolved_layout_matches_encoder_and_binary_input_adapter() {
        let text = r#"(module
          (import "host" "touch" (func $touch (param i32)))
          (memory (export "memory") 1 10)
          (data (i32.const 32) "abc")
          (data $more "xyz")
          (global $heap (export "__chiburu_global:heap") (mut i32) (i32.const 512))
          (global $used (export "__chiburu_global:used") (mut i32) (i32.const 0))
          (func $a (param i32) (result i32) local.get 0 i32.const -129 i32.add)
          (func $b (param i32) (result i32) local.get 0 i32.const -129 i32.add)
          (func (export "wit_call") (param i32) (result i32)
            (local i32 i64 i32)
            i32.const 0 i32.const 0 i32.const 3 memory.init $more
            data.drop $more
            block block local.get 0 br_table 0 1 1 end local.get 0 call $touch end
            local.get 0 call $a local.get 0 call $b i32.add))"#;
        let buffer = wast::parser::ParseBuffer::new(text).unwrap();
        let wast::Wat::Module(mut module) = wast::parser::parse(&buffer).unwrap() else {
            unreachable!()
        };
        let (original, _) = crate::wasm_prune::strip_debug_names(wat::parse_str(text).unwrap()).unwrap();
        let resolved = Module::resolve(&mut module).unwrap();
        assert_eq!(resolved.size(), original.len());
        assert_eq!(resolved.encode(), original);
        let (plan, report) = optimize_module(resolved, false).unwrap();
        let (bytes, _) = optimize_for_static(original).unwrap();
        assert_eq!(plan.encode().unwrap(), bytes);
        assert_eq!(report.output_bytes, bytes.len());
        let output = plan.finish(true).unwrap();
        assert_eq!(output.roles, ["heap", "used"]);
        assert_eq!(output.report["output_bytes"], output.wasm.len());
        assert!(output.wasm.len() <= bytes.len());
        assert!(!output.wasm.windows(16).any(|part| part == b"__chiburu_global"));
        let decoded = super::super::binary::Module::parse(&output.wasm).unwrap();
        assert!(decoded.fixed_data_layout);
        assert_eq!(decoded.encode(), output.wasm);
    }
}
