//! Remove proven dead or uniform scalar arguments across closed direct calls.
use super::{read, Module, Result};
use crate::wasm_compact::binary::{indexed, push_leb, push_vec, type_entry, type_id, Signature};
use serde::Serialize;
use std::ops::Range;
use wasmparser::{ExternalKind, Operator};

#[derive(Default, Serialize)]
pub(super) struct Report {
    pub(super) input_bytes: usize,
    pub(super) output_bytes: usize,
    dead_parameters: usize,
    constant_parameters: usize,
    projected_functions: usize,
    removed_call_arguments: usize,
}

impl Report {
    pub(super) fn extend(&mut self, next: Self) {
        self.output_bytes = next.output_bytes;
        self.dead_parameters += next.dead_parameters;
        self.constant_parameters += next.constant_parameters;
        self.projected_functions += next.projected_functions;
        self.removed_call_arguments += next.removed_call_arguments;
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Literal {
    I32(i32),
    I64(i64),
}

impl Literal {
    fn encode(self, output: &mut Vec<u8>) {
        let mut value = match self {
            Self::I32(value) => {
                output.push(0x41);
                i64::from(value)
            }
            Self::I64(value) => {
                output.push(0x42);
                value
            }
        };
        loop {
            let byte = (value & 127) as u8;
            value >>= 7;
            if (value == 0 && byte & 64 == 0) || (value == -1 && byte & 64 != 0) {
                output.push(byte);
                break;
            }
            output.push(byte | 128);
        }
    }
}

#[derive(Clone, Copy, Default)]
enum Observed {
    #[default]
    None,
    Constant(Literal, usize),
    Varying,
}

impl Observed {
    fn meet(&mut self, value: Option<(Literal, usize)>) {
        *self = match (*self, value) {
            (Self::None, Some((value, bytes))) => Self::Constant(value, bytes),
            (Self::Constant(first, bytes), Some((value, _))) if first == value =>
                Self::Constant(first, bytes),
            _ => Self::Varying,
        };
    }
}

#[derive(Default)]
struct Parameter {
    live: bool,
    written: bool,
    reads: usize,
    calls: usize,
    incoming: Observed,
    forwards: Vec<usize>,
}

#[derive(Clone, Copy)]
enum Atom {
    Local(usize),
    Literal(Literal),
    OtherConstant,
}

struct Push {
    atom: Atom,
    bytes: Range<usize>,
}

fn atom(op: &Operator<'_>) -> Option<Atom> {
    match *op {
        Operator::LocalGet { local_index } => Some(Atom::Local(local_index as usize)),
        Operator::I32Const { value } => Some(Atom::Literal(Literal::I32(value))),
        Operator::I64Const { value } => Some(Atom::Literal(Literal::I64(value))),
        Operator::F32Const { .. } | Operator::F64Const { .. } | Operator::V128Const { .. } =>
            Some(Atom::OtherConstant),
        _ => None,
    }
}

fn arity(module: &Module<'_>, function: usize) -> usize {
    let ty = if function < module.imports {
        module.imported_signatures[function]
    } else {
        module.signatures[function - module.imports]
    };
    module.types[ty as usize].params().len()
}

fn consume(parameters: &mut [Parameter], caller: &Range<usize>, push: &Push) {
    if let Atom::Local(local) = push.atom {
        if local < caller.len() {
            parameters[caller.start + local].live = true;
        }
    }
}

fn analyze(module: &Module<'_>, ranges: &[Range<usize>], count: usize) -> Result<Vec<Parameter>> {
    let mut parameters: Vec<Parameter> = (0..count).map(|_| Parameter::default()).collect();
    for export in &module.exports {
        let index = export.index as usize;
        if export.kind == ExternalKind::Func && index >= module.imports {
            for parameter in &mut parameters[ranges[index - module.imports].clone()] {
                parameter.live = true;
                parameter.incoming.meet(None);
            }
        }
    }
    let mut pending = Vec::new();
    for (index, body) in module.bodies.iter().enumerate() {
        let caller = &ranges[index];
        let mut ops = read(body.get_operators_reader())?;
        while !ops.eof() {
            let start = ops.original_position() as usize;
            let op = read(ops.read())?;
            if let Some(atom) = atom(&op) {
                if let Atom::Local(local) = atom {
                    if local < caller.len() {
                        parameters[caller.start + local].reads += 1;
                    }
                }
                pending.push(Push { atom, bytes: start..ops.original_position() as usize });
                continue;
            }
            match op {
                Operator::Call { function_index } | Operator::ReturnCall { function_index } => {
                    let target = function_index as usize;
                    let args = arity(module, target);
                    let known = pending.len().min(args);
                    let prefix = pending.len() - known;
                    for push in &pending[..prefix] {
                        consume(&mut parameters, caller, push);
                    }
                    if target < module.imports {
                        for push in &pending[prefix..] {
                            consume(&mut parameters, caller, push);
                        }
                    } else {
                        let callee = &ranges[target - module.imports];
                        for parameter in &mut parameters[callee.start..callee.end - known] {
                            // A non-atomic value may contain calls, traps or
                            // branch results. Preserve its place in the call.
                            parameter.live = true;
                            parameter.incoming.meet(None);
                        }
                        for (position, push) in pending[prefix..].iter().enumerate() {
                            let parameter = &mut parameters[callee.end - known + position];
                            parameter.calls += 1;
                            let value = match push.atom {
                                Atom::Literal(value) => Some((value, push.bytes.len())),
                                Atom::Local(local) if local < caller.len() => {
                                    parameter.forwards.push(caller.start + local);
                                    None
                                }
                                _ => None,
                            };
                            parameter.incoming.meet(value);
                        }
                    }
                    pending.clear();
                }
                _ => {
                    for push in pending.drain(..) {
                        consume(&mut parameters, caller, &push);
                    }
                    if let Operator::LocalSet { local_index } | Operator::LocalTee { local_index } = op {
                        let local = local_index as usize;
                        if local < caller.len() {
                            let parameter = &mut parameters[caller.start + local];
                            parameter.live = true;
                            parameter.written = true;
                        }
                    }
                }
            }
        }
        debug_assert!(pending.is_empty());
    }
    let mut queue: Vec<_> = parameters.iter().enumerate()
        .filter_map(|(index, facts)| facts.live.then_some(index)).collect();
    while let Some(index) = queue.pop() {
        for source in std::mem::take(&mut parameters[index].forwards) {
            if !std::mem::replace(&mut parameters[source].live, true) {
                queue.push(source);
            }
        }
    }
    Ok(parameters)
}

#[derive(Clone, Copy)]
enum Projection {
    Keep(usize),
    Drop,
    Constant(Literal),
}

struct Function {
    params: Vec<Projection>,
    retained: usize,
}

impl Function {
    fn project(facts: &[Parameter], report: &mut Report) -> Self {
        let mut kept = 0;
        let params = facts.iter().map(|facts| {
            if !facts.live {
                report.dead_parameters += 1;
                return Projection::Drop;
            }
            if let Observed::Constant(value, bytes) = facts.incoming {
                if !facts.written && facts.calls * bytes + 1 > facts.reads * bytes.saturating_sub(2) {
                    report.constant_parameters += 1;
                    return Projection::Constant(value);
                }
            }
            let index = kept;
            kept += 1;
            Projection::Keep(index)
        }).collect();
        report.projected_functions += usize::from(kept != facts.len());
        Self { params, retained: kept }
    }

    fn local(&self, index: usize) -> Projection {
        self.params.get(index).copied().unwrap_or_else(|| {
            Projection::Keep(index - self.params.len() + self.retained)
        })
    }

    fn push(&self, output: &mut Vec<u8>, input: &[u8], push: &Push) -> Result<()> {
        let Atom::Local(local) = push.atom else {
            output.extend_from_slice(&input[push.bytes.clone()]);
            return Ok(());
        };
        match self.local(local) {
            Projection::Keep(index) => indexed(output, 0x20, index),
            Projection::Constant(value) => value.encode(output),
            Projection::Drop => return Err("live use of a removed parameter".into()),
        }
        Ok(())
    }
}

fn body(
    module: &Module<'_>, index: usize, projected: &[Function], pending: &mut Vec<Push>,
    output: &mut Vec<u8>, report: &mut Report,
) -> Result<()> {
    let function = &projected[index];
    let body = &module.bodies[index];
    let mut ops = read(body.get_operators_reader())?;
    output.extend_from_slice(
        &module.bytes[body.range().start as usize..ops.original_position() as usize],
    );
    while !ops.eof() {
        let start = ops.original_position() as usize;
        let op = read(ops.read())?;
        let end = ops.original_position() as usize;
        if let Some(atom) = atom(&op) {
            pending.push(Push { atom, bytes: start..end });
            continue;
        }
        if let Operator::Call { function_index } | Operator::ReturnCall { function_index } = op {
            if let Some(target) = (function_index as usize).checked_sub(module.imports) {
                let args = &projected[target].params;
                let known = pending.len().min(args.len());
                let prefix = pending.len() - known;
                for push in &pending[..prefix] {
                    function.push(output, module.bytes, push)?;
                }
                for (&mode, push) in args[args.len() - known..].iter().zip(&pending[prefix..]) {
                    if matches!(mode, Projection::Keep(_)) {
                        function.push(output, module.bytes, push)?;
                    } else {
                        report.removed_call_arguments += 1;
                    }
                }
                pending.clear();
                output.extend_from_slice(&module.bytes[start..end]);
                continue;
            }
        }
        for push in pending.drain(..) {
            function.push(output, module.bytes, &push)?;
        }
        match op {
            Operator::LocalSet { local_index } | Operator::LocalTee { local_index } => {
                let Projection::Keep(local) = function.local(local_index as usize) else {
                    return Err("write to a removed parameter".into());
                };
                indexed(output, module.bytes[start], local);
            }
            _ => output.extend_from_slice(&module.bytes[start..end]),
        }
    }
    Ok(())
}

pub(super) fn project(module: &Module<'_>) -> Result<Option<(Vec<u8>, Report)>> {
    let mut count = 0;
    let ranges: Vec<_> = module.signatures.iter().map(|&signature| {
        let start = count;
        count += module.types[signature as usize].params().len();
        start..count
    }).collect();
    let facts = analyze(module, &ranges, count)?;
    let mut report = Report { input_bytes: module.bytes.len(), ..Report::default() };
    let projected: Vec<_> = ranges.iter().map(|range| Function::project(&facts[range.clone()], &mut report)).collect();
    if report.projected_functions == 0 {
        return Ok(None);
    }

    let signature = |ty: &wasmparser::FuncType| -> Signature {
        let byte = super::families::type_byte;
        (ty.params().iter().copied().map(byte).collect(),
         ty.results().iter().copied().map(byte).collect())
    };
    let mut types: Vec<_> = module.types.iter().map(signature).collect();
    let mut functions = Vec::new();
    push_leb(&mut functions, projected.len());
    for (i, function) in projected.iter().enumerate() {
        let old = module.signatures[i] as usize;
        let id = if function.retained == function.params.len() {
            old
        } else {
            let (params, results) = signature(&module.types[old]);
            let params = params.into_iter().zip(&function.params)
                .filter_map(|(ty, mode)| matches!(mode, Projection::Keep(_)).then_some(ty)).collect();
            type_id(&mut types, (params, results))
        };
        push_leb(&mut functions, id);
    }
    let mut type_section = Vec::new();
    push_leb(&mut type_section, types.len());
    for signature in &types {
        type_entry(&mut type_section, signature);
    }
    let mut code = Vec::new();
    push_leb(&mut code, projected.len());
    let mut pending = Vec::new();
    let mut temporary = Vec::new();
    for i in 0..projected.len() {
        temporary.clear();
        body(module, i, &projected, &mut pending, &mut temporary, &mut report)?;
        push_vec(&mut code, &temporary);
    }

    let mut output = module.bytes[..8].to_vec();
    for id in [1, 2, 3, 5, 6, 7, 12, 10, 11] {
        let bytes = match id {
            1 => Some(type_section.as_slice()),
            3 => Some(functions.as_slice()),
            10 => Some(code.as_slice()),
            _ => module.sections[id],
        };
        if let Some(bytes) = bytes {
            output.push(id as u8);
            push_vec(&mut output, bytes);
        }
    }
    report.output_bytes = output.len();
    Ok(Some((output, report)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn projects_forwarded_and_uniform_arguments_preserving_effects_and_locals() {
        let input = wat::parse_str(r#"(module
          (import "host" "effect" (func $effect (result i32)))
          (func $drop (param i32 i32) (result i32) (local i32)
            (local.set 2 (i32.const 3)) (local.get 2))
          (func $forward (param i32) (result i32)
            (call $drop (call $effect) (local.get 0)))
          (func $constant (param i64) (result i64) (local i64)
            (local.set 1 (i64.add (local.get 0) (i64.const 6))) (local.get 1))
          (func (export "wit_call") (param i32) (result i32 i64)
            (call $forward (local.get 0))
            (i64.add (call $constant (i64.const -2000000))
                     (call $constant (i64.const -2000000)))))"#).unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let (output, report) = project(&Module::parse(&input).unwrap()).unwrap().unwrap();
        super::super::read(super::super::validator().validate_all(&output)).unwrap();
        assert_eq!(report.dead_parameters, 2);
        assert_eq!(report.constant_parameters, 1);
        assert_eq!(report.projected_functions, 3);
        assert_eq!(report.removed_call_arguments, 4);
        let module = Module::parse(&output).unwrap();
        assert_eq!(module.signatures.iter().map(|&ty| module.types[ty as usize].params().len())
            .collect::<Vec<_>>(), [1, 0, 0, 1]);
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::Path::new(&directory);
            std::fs::write(directory.join("arguments-input.wasm"), input).unwrap();
            std::fs::write(directory.join("arguments-output.wasm"), output).unwrap();
        }
    }
}
