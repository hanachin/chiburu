//! Remove proven dead or uniform scalar arguments across closed direct calls.
use super::{Body, Module, Operator, Result};
use serde::Serialize;
use std::ops::Range;
use wasmparser::ExternalKind;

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
    fn op(self) -> Operator<'static> {
        match self {
            Self::I32(v) => Operator::I32Const(v),
            Self::I64(v) => Operator::I64Const(v),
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
            (Self::Constant(first, bytes), Some((value, _))) if first == value => Self::Constant(first, bytes),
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
    bytes: usize,
}

fn atom(op: &Operator<'_>) -> Option<Atom> {
    match *op {
        Operator::LocalGet(local_index) => Some(Atom::Local(local_index as usize)),
        Operator::I32Const(value) => Some(Atom::Literal(Literal::I32(value))),
        Operator::I64Const(value) => Some(Atom::Literal(Literal::I64(value))),
        Operator::F32Const { .. } | Operator::F64Const { .. } | Operator::V128Const { .. } => {
            Some(Atom::OtherConstant)
        }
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
        for (i, op) in body.ops.iter().enumerate() {
            if let Some(atom) = atom(op) {
                if let Atom::Local(local) = atom {
                    if local < caller.len() {
                        parameters[caller.start + local].reads += 1;
                    }
                }
                pending.push(Push {
                    atom,
                    bytes: body.encoded(i..i + 1).len(),
                });
                continue;
            }
            match *op {
                Operator::Call(function_index) | Operator::ReturnCall(function_index) => {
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
                                Atom::Literal(value) => Some((value, push.bytes)),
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
                    if let Operator::LocalSet(local_index) | Operator::LocalTee(local_index) = *op {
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
    let mut queue: Vec<_> = parameters
        .iter()
        .enumerate()
        .filter_map(|(index, facts)| facts.live.then_some(index))
        .collect();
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
        let params = facts
            .iter()
            .map(|facts| {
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
            })
            .collect();
        report.projected_functions += usize::from(kept != facts.len());
        Self { params, retained: kept }
    }

    fn local(&self, index: usize) -> Projection {
        self.params
            .get(index)
            .copied()
            .unwrap_or_else(|| Projection::Keep(index - self.params.len() + self.retained))
    }

    fn rewrite<'a>(
        &self,
        body: &Body<'a>,
        imports: usize,
        projected: &[Function],
        report: &mut Report,
    ) -> Result<Body<'a>> {
        let mut output = Vec::with_capacity(body.ops.len());
        let mut start = 0;
        for (i, op) in body.ops.iter().enumerate() {
            if atom(op).is_some() {
                continue;
            }
            let params = match *op {
                Operator::Call(id) | Operator::ReturnCall(id) if id as usize >= imports => {
                    &projected[id as usize - imports].params[..]
                }
                _ => &[],
            };
            for (n, push) in body.ops[start..i].iter().enumerate() {
                if let Some(index) = params.len().checked_sub(i - start - n) {
                    if !matches!(params[index], Projection::Keep(_)) {
                        report.removed_call_arguments += 1;
                        continue;
                    }
                }
                output.push(match *push {
                    Operator::LocalGet(id) => match self.local(id as usize) {
                        Projection::Keep(id) => Operator::LocalGet(id as u32),
                        Projection::Constant(v) => v.op(),
                        Projection::Drop => return Err("live use of a removed parameter".into()),
                    },
                    _ => push.clone(),
                });
            }
            start = i + 1;
            output.push(match *op {
                Operator::LocalSet(id) | Operator::LocalTee(id) => {
                    let Projection::Keep(local) = self.local(id as usize) else {
                        return Err("write to a removed parameter".into());
                    };
                    if matches!(op, Operator::LocalSet(_)) {
                        Operator::LocalSet(local as u32)
                    } else {
                        Operator::LocalTee(local as u32)
                    }
                }
                _ => op.clone(),
            });
        }
        Ok(Body::new(body.locals.clone(), output))
    }
}

pub(super) fn project<'a>(module: &Module<'a>) -> Result<Option<(Module<'a>, Report)>> {
    let mut count = 0;
    let ranges: Vec<_> = module
        .signatures
        .iter()
        .map(|&signature| {
            let start = count;
            count += module.types[signature as usize].params().len();
            start..count
        })
        .collect();
    let facts = analyze(module, &ranges, count)?;
    let mut report = Report {
        input_bytes: module.size(),
        ..Report::default()
    };
    let projected: Vec<_> = ranges
        .iter()
        .map(|range| Function::project(&facts[range.clone()], &mut report))
        .collect();
    if report.projected_functions == 0 {
        return Ok(None);
    }

    let mut output = module.clone();
    for (i, function) in projected.iter().enumerate() {
        if function.retained != function.params.len() {
            let old = &module.types[module.signatures[i] as usize];
            let params = old
                .params()
                .iter()
                .zip(&function.params)
                .filter_map(|(&ty, mode)| matches!(mode, Projection::Keep(_)).then_some(ty))
                .collect::<Vec<_>>();
            let ty = wasmparser::FuncType::new(params, old.results().iter().copied());
            let id = output.types.iter().position(|t| *t == ty).unwrap_or_else(|| {
                output.types.push(ty);
                output.types.len() - 1
            });
            output.signatures[i] = id as u32;
        }
        output.bodies[i] = function
            .rewrite(&module.bodies[i], module.imports, &projected, &mut report)?
            .into();
    }
    report.output_bytes = output.size();
    Ok(Some((output, report)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn projects_forwarded_and_uniform_arguments_preserving_effects_and_locals() {
        let input = wat::parse_str(
            r#"(module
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
                     (call $constant (i64.const -2000000)))))"#,
        )
        .unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let (output, report) = project(&Module::parse(&input).unwrap()).unwrap().unwrap();
        let output = output.encode();
        super::super::read(super::super::validator().validate_all(&output)).unwrap();
        assert_eq!(report.dead_parameters, 2);
        assert_eq!(report.constant_parameters, 1);
        assert_eq!(report.projected_functions, 3);
        assert_eq!(report.removed_call_arguments, 4);
        let module = Module::parse(&output).unwrap();
        assert_eq!(
            module
                .signatures
                .iter()
                .map(|&ty| module.types[ty as usize].params().len())
                .collect::<Vec<_>>(),
            [1, 0, 0, 1]
        );
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::Path::new(&directory);
            std::fs::write(directory.join("arguments-input.wasm"), input).unwrap();
            std::fs::write(directory.join("arguments-output.wasm"), output).unwrap();
        }
    }
}
