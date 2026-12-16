//! Inline private calls without adding executed argument or local operations.
use super::sequence::{indexed, signed_constant, Sequence};
use super::{
    binary::{Body, Module, Result, Rewrite},
    function_indices, validate,
};
use serde_json::{json, Value};

struct Inline<'a> {
    body: &'a Body<'a>,
    arity: usize,
    prefix: usize,
    tee: bool,
    zero: Vec<usize>,
    exit_block: Option<i64>,
}

impl<'a> Inline<'a> {
    fn plan(module: &'a Module<'a>, function: usize, stack_only: bool) -> Option<Self> {
        let body = &module.bodies[function - module.imports];
        let (params, results) = module.signature(function);
        // Scratch slots and their zero initializers are numeric. Keep
        // helpers with externref locals or results as separate functions.
        if body.locals.iter().chain(results).any(|ty| !matches!(*ty, 0x7c..=0x7f)) {
            return None;
        }
        let arity = params.len();
        let (_, ops) = body.ops.split_last()?;

        let mut depth = 0;
        let mut exits = false;
        for op in ops {
            match op.code {
                0x02..=0x04 => depth += 1,
                0x0b => depth -= 1,
                0x0f => exits = true,
                0x10 if op.arg as usize == function => return None,
                _ => {}
            }
            exits |= op.branches().contains(&depth);
        }
        let zero = zeroed_locals(body, arity);
        let mut last_access = vec![None; arity];
        for (i, op) in ops.iter().enumerate() {
            if let Some(local) = op.local().filter(|&local| local < arity) {
                last_access[local] = Some(i);
            }
        }
        let leading = ops
            .iter()
            .take(arity)
            .enumerate()
            .take_while(|(local, op)| op.code == 0x20 && op.arg as usize == *local)
            .count();
        if stack_only {
            // Keep the original cheap forwarding pass ahead of larger copies.
            if body.locals.len() != arity
                || leading != arity
                || ops.len() - leading > 12
                || ops[leading..]
                    .iter()
                    .any(|op| matches!(op.code, 0x03 | 0x0c..=0x0f) || op.local().is_some())
            {
                return None;
            }
            return Some(Self {
                body,
                arity,
                prefix: arity,
                tee: false,
                zero,
                exit_block: None,
            });
        }
        for prefix in (0..=leading).rev() {
            let earlier = prefix.saturating_sub(1);
            if last_access[..earlier].iter().flatten().any(|&i| i >= prefix) {
                continue;
            }
            let tee = prefix != 0 && last_access[earlier].is_some_and(|i| i >= prefix);
            // Stores, an optional tee, and any resets must cost at most the
            // eliminated call and the original argument reads in the prefix.
            if arity - prefix + usize::from(tee) + 2 * zero.len() > prefix + 1 {
                continue;
            }
            // A block introduced to intercept returns must let the retained
            // operands cross its boundary. Reuse a type already in the module.
            let exit_block = if exits {
                let block_params = &params[..prefix];
                Some(match (block_params, results.as_slice()) {
                    ([], []) => -64,
                    ([], [ty]) => i64::from(*ty) - 128,
                    _ => match module.types.iter().position(|(p, r)| p == block_params && r == results) {
                        Some(index) => index as i64,
                        None => continue,
                    },
                })
            } else {
                None
            };
            return Some(Self {
                body,
                arity,
                prefix,
                tee,
                zero,
                exit_block,
            });
        }
        None
    }

    fn write(&self, out: &mut Sequence, scratch: &mut Scratch) {
        let first = self.prefix - usize::from(self.tee);
        let slots = scratch.bind(&self.body.locals[first..]);
        let slot = |local: usize| slots[local - first];
        for local in (self.prefix..self.arity).rev() {
            indexed(out, 0x21, slot(local));
        }
        if self.tee {
            indexed(out, 0x22, slot(first));
        }
        for &local in &self.zero {
            let ty = self.body.locals[local];
            match ty {
                0x7f => signed_constant(out, 0x41, 0),
                0x7e => signed_constant(out, 0x42, 0),
                0x7d => out.float_zero(0x43),
                0x7c => out.float_zero(0x44),
                _ => unreachable!(),
            }
            indexed(out, 0x21, slot(local));
        }
        if let Some(result) = self.exit_block {
            signed_constant(out, 0x02, result);
        }
        let mut depth = 0;
        for op in &self.body.ops[self.prefix..self.body.ops.len() - 1] {
            match op.code {
                0x02..=0x04 => depth += 1,
                0x0b => depth -= 1,
                _ => {}
            }
            if let Some(local) = op.local() {
                indexed(out, op.code, slot(local));
            } else if op.code == 0x0f {
                indexed(out, 0x0c, depth);
            } else {
                out.copy(op, self.body.bytes_for(op));
            }
        }
        if self.exit_block.is_some() {
            out.push(0x0b);
        }
    }
}

// A store dominates later reads in its arm and nested blocks. Drop the
// evidence on leaving that arm, since a branch can bypass the store.
fn zeroed_locals(body: &Body<'_>, arity: usize) -> Vec<usize> {
    if body.locals.len() == arity {
        return Vec::new();
    }
    let mut initialized = vec![false; body.locals.len()];
    let mut zero = vec![false; body.locals.len()];
    let mut scopes = vec![Vec::new()];
    for op in &body.ops[..body.ops.len() - 1] {
        match op.code {
            0x02..=0x04 => scopes.push(Vec::new()),
            0x05 | 0x0b => {
                for index in scopes.last_mut().unwrap().drain(..) {
                    initialized[index] = false;
                }
                if op.code == 0x0b {
                    scopes.pop();
                }
            }
            _ => {
                let Some(local) = op.local().filter(|&local| local >= arity) else {
                    continue;
                };
                if op.code == 0x20 {
                    zero[local] |= !initialized[local];
                } else if !initialized[local] {
                    initialized[local] = true;
                    scopes.last_mut().unwrap().push(local);
                }
            }
        }
    }
    zero.into_iter()
        .enumerate()
        .filter_map(|(i, needed)| needed.then_some(i))
        .collect()
}

// A call site uses fresh slots relative to the original caller. Copies at
// different sites can reuse them, since every inlined activation resets or
// writes its locals before reading them.
struct Scratch {
    first: usize,
    types: Vec<u8>,
    pools: [Vec<usize>; 4],
}

impl Scratch {
    fn new(first: usize) -> Self {
        Self {
            first,
            types: Vec::new(),
            pools: Default::default(),
        }
    }

    fn bind(&mut self, types: &[u8]) -> Vec<usize> {
        let mut used = [0; 4];
        let mut slots = Vec::with_capacity(types.len());
        for &ty in types {
            let kind = (ty - 0x7c) as usize;
            let pool = &mut self.pools[kind];
            if used[kind] == pool.len() {
                pool.push(self.first + self.types.len());
                self.types.push(ty);
            }
            slots.push(pool[used[kind]]);
            used[kind] += 1;
        }
        slots
    }
}

fn inline_once<'a>(module: &Module<'a>, growth: usize, stack_only: bool) -> Result<Option<(Module<'a>, usize)>> {
    let Some(pinned) = module.pinned_signatures()? else {
        return Ok(None);
    };
    let mut calls = vec![0; pinned.len()];
    for op in module.bodies.iter().flat_map(|body| &body.ops) {
        if op.code == 0x10 {
            calls[op.arg as usize] += 1;
        }
    }
    let plans: Vec<_> = pinned
        .iter()
        .enumerate()
        .map(|(id, &pinned)| {
            if pinned || calls[id] == 0 {
                None
            } else {
                Inline::plan(module, id, stack_only)
            }
        })
        .collect();

    // Prefer eliminating definitions with the least duplication. Estimate
    // encoding at the largest original local index, including the new locals.
    let max_locals = module.bodies.iter().map(|b| b.locals.len()).max().unwrap_or(0);
    let scratch_types = 4 * plans
        .iter()
        .flatten()
        .map(|plan| plan.body.locals.len() - plan.prefix + usize::from(plan.tee))
        .max()
        .unwrap_or(0);
    let max_slot_base = max_locals + scratch_types;
    let mut candidates = Vec::new();

    for (id, plan) in plans.iter().enumerate() {
        let Some(plan) = plan else { continue };
        let mut expanded = Sequence::default();
        let mut scratch = Scratch::new(max_slot_base);
        plan.write(&mut expanded, &mut scratch);
        let mut call = Sequence::default();
        indexed(&mut call, 0x10, id);
        let delta = (expanded.len() as i64 - call.len() as i64) * calls[id]
            + (2 * scratch.types.len()) as i64 * calls[id]
            - plan.body.bytes.len() as i64;
        candidates.push((delta, id));
    }
    candidates.sort_unstable();
    let mut remaining = growth as i64;
    let mut chosen = vec![false; pinned.len()];
    for (delta, id) in candidates {
        if !stack_only && delta > remaining {
            break;
        }
        chosen[id] = true;
        remaining -= delta;
    }

    let mut sites = 0;
    let mut rewrite = Rewrite::new(module);
    for (i, body) in module.bodies.iter().enumerate() {
        let mut scratch = Scratch::new(body.locals.len());
        for op in &body.ops {
            if op.code != 0x10 || !chosen[op.arg as usize] {
                continue;
            }
            if let Some(plan) = &plans[op.arg as usize] {
                let mut expanded = Sequence::default();
                plan.write(&mut expanded, &mut scratch);
                rewrite.edits[i].push((op.range.clone(), expanded));
                sites += 1;
            }
        }
        if !scratch.types.is_empty() {
            let arity = module.signature(module.imports + i).0.len();
            let mut types = body.locals[arity..].to_vec();
            types.extend(scratch.types);
            let locals = Sequence::declarations(&types);
            rewrite.edits[i].push((0..body.ops[0].range.start, locals));
        }
    }
    if sites == 0 {
        return Ok(None);
    }
    Ok(Some((rewrite.apply(module)?, sites)))
}

pub(super) fn optimize(input: &[u8]) -> Result<(Vec<u8>, Value)> {
    validate(input)?;
    let module = match Module::parse(input) {
        Ok(m) if m.section(0).is_none() => m,
        Ok(_) => return Ok((input.to_vec(), json!({"skipped":"custom sections"}))),
        Err(reason) => return Ok((input.to_vec(), json!({"skipped":reason}))),
    };
    let (module, report) = run(module)?;
    let current = module.encode();
    validate(&current)?;
    Ok((current, report))
}

pub(super) fn run(mut module: Module<'_>) -> Result<(Module<'_>, Value)> {
    let input = module.size();
    // A short body may still appear at many sites. Bound the growth for the
    // whole release, and accept a round only when private functions disappear.
    let size_limit = input.saturating_add(input / 8);
    let mut rounds = Vec::new();
    for stack_only in [true, false] {
        loop {
            let Some((expanded, sites)) = inline_once(&module, size_limit - module.size(), stack_only)? else {
                break;
            };

            let (Some(pruned), _) = function_indices::compact(&expanded)? else {
                break;
            };
            let functions_before = module.bodies.len();
            let functions_after = pruned.bodies.len();
            if functions_after >= functions_before || pruned.size() > size_limit {
                break;
            }

            rounds.push(json!({
                "mode": if stack_only { "stack" } else { "locals" },
                "input_bytes": module.size(), "output_bytes": pruned.size(), "inlined_sites": sites,
                "functions_before": functions_before, "functions_after": functions_after,
            }));
            module = pruned;
        }
    }
    let report = json!({"input_bytes": input, "output_bytes": module.size(), "rounds": rounds});
    Ok((module, report))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn forwards_arguments_in_stack_order_and_keeps_public_functions() {
        let input = wat::parse_str(
            r#"(module
            (data (i32.const 0) "padding to leave space for expansions")
            (memory 1)
            (func $sub (param i32 i32) (result i32) local.get 0 local.get 1 i32.sub)
            (func $reverse (param i32 i32) (result i32) local.get 1 local.get 0 i32.sub)
            (func $wrap (param i32 i32) (result i32) local.get 0 local.get 1 call $sub)
            (func $kept (export "kept") (param i32) (result i32) local.get 0)
            (func (export "run") (result i32 i32 i32)
                i32.const 9 i32.const 2 call $wrap
                i32.const 9 i32.const 2 call $reverse
                i32.const 4 call $kept))"#,
        )
        .unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let (output, report) = optimize(&input).unwrap();
        let module = Module::parse(&output).unwrap();
        assert_eq!(module.bodies.len(), 3);
        let operations: Vec<_> = module.bodies[module.exports[1]].ops.iter().map(|op| op.code).collect();
        assert_eq!(operations, [0x41, 0x41, 0x6b, 0x41, 0x41, 0x10, 0x41, 0x10, 0x0b]);
        assert!(report["rounds"].as_array().is_some_and(|rounds| !rounds.is_empty()));
    }

    #[test]
    fn reuses_typed_scratch_locals_and_preserves_function_exits() {
        let input = wat::parse_str(r#"(module
            (memory 1)
            (data (i32.const 0) "padding for repeated bodies padding for repeated bodies padding for repeated bodies")
            (func $fresh (param i32) (result i32) (local i32)
                local.get 0 if i32.const 77 local.set 1 end local.get 1)
            (func $exit (param i32) (result i32) (local i32)
                local.get 0 i32.const 5 i32.eq
                if i32.const 81 br 1 end
                local.get 0 if i32.const 82 return end
                i32.const 83 local.set 1 local.get 1)
            (func $double (param i64) (result i64)
                local.get 0 local.get 0 i64.add)
            (func (export "run") (param i32) (result i32 i64 i32 i32)
                local.get 0 call $fresh
                i64.const 21 call $double
                i32.const 0 call $fresh
                local.get 0 call $exit))"#).unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let (output, _) = optimize(&input).unwrap();
        let module = Module::parse(&output).unwrap();
        assert_eq!(module.bodies.len(), 1);
        let body = &module.bodies[0];
        assert_eq!(body.locals.iter().filter(|&&ty| ty == 0x7f).count(), 3);
        assert_eq!(body.locals.iter().filter(|&&ty| ty == 0x7e).count(), 1);
        assert_eq!(body.ops.iter().filter(|op| op.code == 0x0c).count(), 2);
        if let Some(path) = std::env::var_os("CHIBURU_INLINE_TEST_OUTPUT") {
            let path = std::path::PathBuf::from(path);
            std::fs::write(path.join("input.wasm"), input).unwrap();
            std::fs::write(path.join("output.wasm"), output).unwrap();
        }
    }
}
