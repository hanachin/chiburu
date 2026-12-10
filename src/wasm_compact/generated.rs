//! Size passes for closed, single-request Wasm emitted by the native lowerer.
use super::binary::{indexed, push_leb, push_vec, Result};

#[path = "simplify_generated.rs"]
mod simplify_generated;
#[path = "arguments.rs"]
mod arguments;
#[path = "families.rs"]
mod families;
use serde::Serialize;
use std::{collections::HashMap, ops::Range};
use wasmparser::{BlockType, ExternalKind, FunctionBody, Operator, OperatorsReader, Parser, Payload,
    ValType, Validator, WasmFeatures};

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

struct Module<'a> {
    bytes: &'a [u8],
    sections: [Option<&'a [u8]>; 13],
    imports: usize,
    imported_signatures: Vec<u32>,
    types: Vec<wasmparser::FuncType>,
    signatures: Vec<u32>,
    bodies: Vec<FunctionBody<'a>>,
    globals: Vec<Range<usize>>,
    exports: Vec<wasmparser::Export<'a>>,
    entry: usize,
}

fn read<T>(result: wasmparser::Result<T>) -> Result<T> {
    result.map_err(|error| error.to_string())
}

fn offsets(range: Range<u64>) -> Range<usize> {
    range.start as usize..range.end as usize
}

fn validator() -> Validator {
    // No proposals that add function or global index operands other than the
    // numeric instruction set, direct calls, and reference types checked below.
    Validator::new_with_features(WasmFeatures::WASM2)
}

impl<'a> Module<'a> {
    fn parse(bytes: &'a [u8]) -> Result<Self> {
        let mut module = Self {
            bytes,
            sections: [None; 13],
            imports: 0,
            imported_signatures: Vec::new(),
            types: Vec::new(),
            signatures: Vec::new(),
            bodies: Vec::new(),
            globals: Vec::new(),
            exports: Vec::new(),
            entry: usize::MAX,
        };
        for part in Parser::new(0).parse_all(bytes) {
            let part = read(part)?;
            if let Some((id, range)) = part.as_section() {
                if !matches!(id, 1 | 2 | 3 | 5 | 6 | 7 | 10 | 11 | 12) {
                    return Err(format!("unsupported generated Wasm section {id}"));
                }
                module.sections[usize::from(id)] = Some(&bytes[offsets(range)]);
            }
            match part {
                Payload::TypeSection(reader) => {
                    for ty in reader.into_iter_err_on_gc_types() {
                        let ty = read(ty)?;
                        if ty.params().iter().chain(ty.results()).any(|ty| matches!(ty, ValType::Ref(_))) {
                            return Err("reference in function signature".into());
                        }
                        module.types.push(ty);
                    }
                }
                Payload::ImportSection(reader) => {
                    for entry in reader.into_imports() {
                        let wasmparser::TypeRef::Func(ty) = read(entry)?.ty else {
                            return Err("non-function import".into());
                        };
                        module.imported_signatures.push(ty);
                        module.imports += 1;
                    }
                }
                Payload::FunctionSection(reader) => {
                    for signature in reader {
                        module.signatures.push(read(signature)?);
                    }
                }
                Payload::GlobalSection(reader) => {
                    let mut reader = reader.into_iter();
                    loop {
                        let start = reader.original_position() as usize;
                        let Some(global) = reader.next() else { break };
                        if matches!(read(global)?.ty.content_type, ValType::Ref(_)) {
                            return Err("reference global".into());
                        }
                        module.globals.push(start..reader.original_position() as usize);
                    }
                }
                Payload::ExportSection(reader) => {
                    for export in reader {
                        let export = read(export)?;
                        if export.name == "wit_call" && export.kind == ExternalKind::Func {
                            module.entry = export.index as usize;
                        }
                        module.exports.push(export);
                    }
                }
                Payload::CodeSectionEntry(body) => module.bodies.push(body),
                _ => (),
            }
        }
        if module.entry < module.imports || module.entry >= module.imports + module.bodies.len() {
            return Err("no defined wit_call export".into());
        }
        Ok(module)
    }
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
    body: &FunctionBody<'_>,
    signature: &wasmparser::FuncType,
    calls: &mut Vec<Call>,
    globals: &mut [usize],
) -> Result<Function> {
    use Operator::*;
    let no_locals = read(body.get_locals_reader())?.get_count() == 0;
    let mut reader = read(body.get_operators_reader())?;
    let start = reader.original_position() as usize;
    let end = body.range().end as usize - 1;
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
    while !reader.eof() {
        let offset = reader.original_position() as usize;
        let op = read(reader.read())?;
        match &op {
            Call { function_index } => calls.push(self::Call {
                target: *function_index as usize,
                in_loop: loop_depth.is_some(),
            }),
            GlobalGet { global_index } | GlobalSet { global_index } => {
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
            cache_shape = match (&op, n) {
                (GlobalGet { global_index }, 0) => {
                    done = *global_index as usize;
                    true
                }
                (I32Eqz, 1) => true,
                (If { blockty: BlockType::Empty }, 2) => true,
                _ => false,
            };
            if cache_shape && n == 2 {
                payload_start = reader.original_position() as usize;
            }
        } else if cache_shape {
            if suffix.len() == 6 {
                suffix.pop_front();
            }
            suffix.push_back((offset, op));
        }
        n += 1;
    }
    let cache = if cache_shape {
        let suffix = suffix.make_contiguous();
        let cache_tail = match suffix {
            [(payload_end, GlobalSet { global_index: value }),
             (_, I32Const { value: 1 }), (_, GlobalSet { global_index: mark }),
             (guard, End), (_, GlobalGet { global_index: load }), (last, End)]
                if value == load && *value as usize != done && *mark as usize == done
                    && *last == end && *guard == guard_end =>
                Some((*payload_end, *value as usize, Some(done), 10)),
            [.., (payload_end, GlobalSet { global_index: value }),
             (guard, End), (_, GlobalGet { global_index: load }), (last, End)]
                if value == load && *value as usize == done && *last == end && *guard == guard_end =>
                Some((*payload_end, *value as usize, None, 8)),
            _ => None,
        };
        cache_tail.filter(|&(_, _, _, minimum)| n >= minimum).map(|(payload_end, value, done, minimum)| {
            let payload = payload_start..payload_end;
            let constant = n == minimum && body.as_bytes()[payload.start - body.range().start as usize] == 0x41;
            Cache { payload, value, done, constant }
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

struct Rewrite<'a> {
    module: Module<'a>,
    functions: Vec<Function>,
    aliases: Vec<usize>,
    code: Vec<Range<usize>>,
    call_counts: Vec<usize>,
    inline: Vec<bool>,
    function_ids: Vec<usize>,
    global_ids: Vec<usize>,
}

impl<'a> Rewrite<'a> {
    fn plan(module: Module<'a>, report: &mut Round) -> Result<Self> {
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
            raw_globals[index] == references
                && module.bytes[module.globals[index].clone()] == [0x7f, 1, 0x41, 0, 0x0b]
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
            let body_start = module.bodies[index].range().start as usize;
            let key = (
                module.signatures[index],
                &module.bytes[body_start..function.instructions.start],
                &module.bytes[range.clone()],
            );
            let alias = if public[index] { index } else { *bodies.entry(key).or_insert(index) };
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

        let inline: Vec<_> = functions.iter().enumerate().map(|(index, function)| {
            // A small, branch-free body with no locals can be substituted in
            // the operand stack at its only call, even when that call is in a loop.
            call_counts[index] == 1 && !public[index] && function.inlinable && code[index].len() <= 64
        }).collect();
        report.inlined_functions = inline.iter().filter(|&&inline| inline).count();
        report.unused_functions = call_counts.iter().enumerate()
            .filter(|&(i, &count)| count == 0 && aliases[i] == i).count();
        Ok(Self {
            module, functions, aliases, code, call_counts, inline,
            function_ids: vec![usize::MAX; count], global_ids: Vec::new(),
        })
    }

    fn operators(&self, index: usize) -> Result<OperatorsReader<'a>> {
        let mut reader = read(self.module.bodies[index].get_operators_reader())?;
        while (reader.original_position() as usize) < self.code[index].start {
            read(reader.read())?;
        }
        Ok(reader)
    }

    fn encode_body(&self, index: usize, output: &mut Vec<u8>) -> Result<()> {
        let body_start = self.module.bodies[index].range().start as usize;
        output.extend_from_slice(&self.module.bytes[body_start..self.functions[index].instructions.start]);
        let mut pending = vec![(self.operators(index)?, self.code[index].end)];
        while let Some((reader, end)) = pending.last_mut() {
            let start = reader.original_position() as usize;
            if start == *end {
                pending.pop();
                continue;
            }
            match read(reader.read())? {
                Operator::Call { function_index } => {
                    let raw_target = function_index as usize;
                    if let Some(target) = raw_target.checked_sub(self.module.imports) {
                        let target = self.aliases[target];
                        if self.inline[target] {
                            pending.push((self.operators(target)?, self.code[target].end));
                        } else {
                            indexed(output, 0x10, self.function_ids[target]);
                        }
                    } else {
                        indexed(output, 0x10, raw_target);
                    }
                }
                Operator::GlobalGet { global_index } => indexed(output, 0x23, self.global_ids[global_index as usize]),
                Operator::GlobalSet { global_index } => indexed(output, 0x24, self.global_ids[global_index as usize]),
                _ => output.extend_from_slice(&self.module.bytes[start..reader.original_position() as usize]),
            }
        }
        output.push(0x0b);
        Ok(())
    }

    fn finish(mut self, report: &mut Round) -> Result<Vec<u8>> {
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
            let mut reader = self.operators(i)?;
            while (reader.original_position() as usize) < self.code[i].end {
                match read(reader.read())? {
                    Operator::GlobalGet { global_index } | Operator::GlobalSet { global_index } => {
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
        let mut global_order: Vec<_> = (0..globals.len()).filter(|&i| globals[i] != 0).collect();
        global_order.sort_by_key(|&i| std::cmp::Reverse(globals[i]));
        self.global_ids = vec![usize::MAX; globals.len()];
        for (id, &i) in global_order.iter().enumerate() {
            self.global_ids[i] = id;
        }
        report.removed_globals = globals.len() - global_order.len();

        let mut signatures = Vec::new();
        let mut code = Vec::new();
        let mut body = Vec::new();
        push_leb(&mut signatures, order.len());
        push_leb(&mut code, order.len());
        for index in order {
            push_leb(&mut signatures, self.module.signatures[index] as usize);
            body.clear();
            self.encode_body(index, &mut body)?;
            push_vec(&mut code, &body);
        }

        let mut global_section = Vec::new();
        push_leb(&mut global_section, global_order.len());
        for index in global_order {
            global_section.extend_from_slice(&self.module.bytes[self.module.globals[index].clone()]);
        }
        let mut exports = Vec::new();
        push_leb(&mut exports, self.module.exports.len());
        for export in &self.module.exports {
            push_vec(&mut exports, export.name.as_bytes());
            let index = export.index as usize;
            let (kind, id) = match export.kind {
                ExternalKind::Func if index >= self.module.imports => (0, self.function_ids[index - self.module.imports]),
                ExternalKind::Func => (0, index),
                ExternalKind::Memory => (2, index),
                ExternalKind::Global => (3, self.global_ids[index]),
                _ => return Err("unsupported export".into()),
            };
            indexed(&mut exports, kind, id);
        }

        let mut output = self.module.bytes[..8].to_vec();
        for id in [1, 2, 3, 5, 6, 7, 12, 10, 11] {
            let replacement = match id {
                3 => Some(signatures.as_slice()),
                6 if self.module.sections[6].is_some() => Some(global_section.as_slice()),
                7 => Some(exports.as_slice()),
                10 => Some(code.as_slice()),
                _ => self.module.sections[id],
            };
            if let Some(section) = replacement {
                output.push(id as u8);
                push_vec(&mut output, section);
            }
        }
        Ok(output)
    }
}

fn fold_functions(input: &mut Vec<u8>, rounds: &mut Vec<Round>) -> Result<()> {
    loop {
        let module = Module::parse(input)?;
        let mut stats = Round { input_bytes: input.len(), ..Round::default() };
        let output = Rewrite::plan(module, &mut stats)?.finish(&mut stats)?;
        stats.output_bytes = output.len();
        if output.len() >= input.len() {
            break;
        }
        read(validator().validate_all(&output))?;
        *input = output;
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

pub(crate) fn optimize_with_packing(mut input: Vec<u8>, pack_initial_data: bool) -> Result<(Vec<u8>, Report)> {
    let mut report = Report {
        input_bytes: input.len(), output_bytes: input.len(), ..Report::default()
    };
    if let Err(reason) = Module::parse(&input) {
        report.skipped = Some(reason);
        return Ok((input, report));
    }
    read(validator().validate_all(&input))?;
    let (simplified, stats) = simplify_generated::simplify(&Module::parse(&input)?)?;
    if simplified.len() < input.len() && validator().validate_all(&simplified).is_ok() {
        input = simplified;
        report.simplification = Some(stats);
    }
    fold_functions(&mut input, &mut report.rounds)?;
    while let Some((output, stats)) = arguments::project(&Module::parse(&input)?)? {
        if output.len() >= input.len() {
            break;
        }
        read(validator().validate_all(&output))?;
        input = output;
        report.argument_rounds += 1;
        if let Some(total) = &mut report.arguments {
            total.extend(stats);
        } else {
            report.arguments = Some(stats);
        }
        fold_functions(&mut input, &mut report.rounds)?;
    }
    // Run the full binary passes on the smaller shared module. Their
    // decoded working set would be much larger on the unshared module.
    const POST_SHARING_LIMIT: usize = 8 * 1024 * 1024;
    let module = Module::parse(&input)?;
    let mut best: Option<(Vec<u8>, families::Report, Option<super::Report>)> = None;
    for (literals, indexed_rows, packed) in [
        (false, false, false), (true, false, false), (true, true, false), (true, true, true),
    ] {
        let Some((mut output, stats)) = families::share(&module, literals, indexed_rows, packed)? else { continue };
        if output.len() >= input.len() {
            continue;
        }
        read(validator().validate_all(&output))?;
        let late = if output.len() <= POST_SHARING_LIMIT {
            let (compacted, late) = super::optimize_shared(&output, pack_initial_data)?;
            output = compacted;
            Some(late)
        } else {
            None
        };
        if best.as_ref().is_none_or(|(current, _, _)| output.len() < current.len()) {
            best = Some((output, stats, late));
        }
    }
    if let Some((output, shared, late)) = best {
        input = output;
        report.shared_bodies = Some(shared);
        report.post_sharing = late;
    }
    report.output_bytes = input.len();
    Ok((input, report))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn removes_private_single_use_cache_but_keeps_loop_and_initialized_state() {
        let input = wat::parse_str(r#"(module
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
            (i32.add (call $already_cached) (i32.add (call $a) (call $b)))))"#).unwrap();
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
        let input = wat::parse_str(r#"(module
          (table 1 funcref)
          (elem (i32.const 0) $target)
          (func $target)
          (func (export "wit_call") (call $target)))"#).unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let (output, report) = optimize(input.clone()).unwrap();
        assert_eq!(input, output);
        assert!(report.skipped.is_some());
    }
}
