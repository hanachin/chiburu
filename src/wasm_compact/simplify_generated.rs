//! Streaming, function-local simplification for the generated numeric subset.
use super::{read, Module, Operator, Result};
use super::super::binary::{push_leb, push_vec, signed_constant};
use serde::Serialize;

#[derive(Default, Serialize)]
pub(super) struct Report { input_bytes: usize, output_bytes: usize, folds: usize, if_arms: usize, dead_ops: usize }

#[derive(Clone, Copy)]
enum Literal { I32(i32), I64(i64) }
#[derive(Clone, Copy)]
struct Frame { parent: bool, selected: Option<bool>, is_if: bool }

fn emit(out: &mut Vec<u8>, value: Literal) {
    match value { Literal::I32(v) => signed_constant(out, 0x41, v as i64), Literal::I64(v) => signed_constant(out, 0x42, v) }
}
fn fold(op: &Operator<'_>, a: Literal, b: Literal) -> Option<Literal> {
    use Operator::*;
    match (a, b) {
        (Literal::I32(a), Literal::I32(b)) => Some(Literal::I32(match op {
            I32Add => a.wrapping_add(b), I32Sub => a.wrapping_sub(b), I32Mul => a.wrapping_mul(b),
            I32And => a & b, I32Or => a | b, I32Xor => a ^ b,
            I32Shl => a.wrapping_shl(b as u32), I32ShrS => a.wrapping_shr(b as u32),
            I32ShrU => ((a as u32).wrapping_shr(b as u32)) as i32,
            I32Eq => (a == b) as i32, I32Ne => (a != b) as i32,
            I32LtS => (a < b) as i32, I32GtS => (a > b) as i32,
            I32LeS => (a <= b) as i32, I32GeS => (a >= b) as i32,
            I32LtU => ((a as u32) < (b as u32)) as i32, I32GtU => ((a as u32) > (b as u32)) as i32,
            I32LeU => ((a as u32) <= (b as u32)) as i32, I32GeU => ((a as u32) >= (b as u32)) as i32,
            _ => return None,
        })),
        (Literal::I64(a), Literal::I64(b)) if matches!(op, I64Eq | I64Ne | I64LtS | I64GtS | I64LeS | I64GeS | I64LtU | I64GtU | I64LeU | I64GeU) => Some(Literal::I32(match op {
            I64Eq => (a == b) as i32, I64Ne => (a != b) as i32,
            I64LtS => (a < b) as i32, I64GtS => (a > b) as i32, I64LeS => (a <= b) as i32, I64GeS => (a >= b) as i32,
            I64LtU => ((a as u64) < (b as u64)) as i32, I64GtU => ((a as u64) > (b as u64)) as i32,
            I64LeU => ((a as u64) <= (b as u64)) as i32, I64GeU => ((a as u64) >= (b as u64)) as i32, _ => unreachable!(),
        })),
        (Literal::I64(a), Literal::I64(b)) => Some(Literal::I64(match op {
            I64Add => a.wrapping_add(b), I64Sub => a.wrapping_sub(b), I64Mul => a.wrapping_mul(b),
            I64And => a & b, I64Or => a | b, I64Xor => a ^ b,
            I64Shl => a.wrapping_shl(b as u32), I64ShrS => a.wrapping_shr(b as u32),
            I64ShrU => ((a as u64).wrapping_shr(b as u32)) as i64,
            _ => return None,
        })),
        _ => None,
    }
}

fn body(module: &Module<'_>, index: usize, stats: &mut Report) -> Result<Vec<u8>> {
    let body = &module.bodies[index];
    let mut reader = read(body.get_operators_reader())?;
    let start = reader.original_position() as usize;
    let mut out = module.bytes[body.range().start as usize..start].to_vec();
    let mut literals: Vec<(usize, Literal)> = Vec::with_capacity(2);
    let mut frames: Vec<Frame> = Vec::new();
    let mut active = true;
    while !reader.eof() {
        let pos = reader.original_position() as usize;
        let op = read(reader.read())?;
        let end = reader.original_position() as usize;
        match op {
            Operator::Block { .. } | Operator::Loop { .. } | Operator::If { .. } => {
                let is_if = matches!(op, Operator::If { .. });
                let selected = if active && is_if {
                    match literals.last().copied() { Some((p, Literal::I32(v))) => { out.truncate(p); Some(v != 0) }, _ => None }
                } else { None };
                let parent = active;
                if selected.is_some() { stats.if_arms += 1; }
                if parent {
                    if selected.is_some() { out.push(0x02); out.extend_from_slice(&module.bytes[pos + 1..end]); }
                    else { out.extend_from_slice(&module.bytes[pos..end]); }
                }
                frames.push(Frame { parent, selected, is_if });
                active = parent && selected.unwrap_or(true);
                literals.clear();
            }
            Operator::Else => {
                let frame = *frames.last().ok_or("unexpected else")?;
                if frame.parent && frame.selected.is_none() { out.extend_from_slice(&module.bytes[pos..end]); }
                active = frame.parent && frame.is_if && frame.selected.map_or(true, |v| !v);
                literals.clear();
            }
            Operator::End => {
                if let Some(frame) = frames.pop() {
                    if frame.parent { out.extend_from_slice(&module.bytes[pos..end]); }
                    active = frame.parent;
                } else { out.extend_from_slice(&module.bytes[pos..end]); }
                literals.clear();
            }
            _ if !active => { stats.dead_ops += 1; literals.clear(); }
            Operator::I32Const { value } => {
                let p = out.len(); out.extend_from_slice(&module.bytes[pos..end]); literals.push((p, Literal::I32(value)));
                if literals.len() > 2 { literals.remove(0); }
            }
            Operator::I64Const { value } => {
                let p = out.len(); out.extend_from_slice(&module.bytes[pos..end]); literals.push((p, Literal::I64(value)));
                if literals.len() > 2 { literals.remove(0); }
            }
            _ => {
                let result = if literals.len() == 2 { fold(&op, literals[0].1, literals[1].1) } else { None };
                let result = result.or_else(|| match (literals.last().map(|x| x.1), &op) {
                    (Some(Literal::I32(v)), Operator::I32Eqz) => Some(Literal::I32((v == 0) as i32)),
                    (Some(Literal::I64(v)), Operator::I64Eqz) => Some(Literal::I32((v == 0) as i32)),
                    _ => None,
                });
                if let Some(value) = result {
                    let p = if matches!(op, Operator::I32Eqz | Operator::I64Eqz) { literals.last().unwrap().0 } else { literals[0].0 }; out.truncate(p); emit(&mut out, value); literals.clear(); literals.push((p, value)); stats.folds += 1;
                } else {
                    out.extend_from_slice(&module.bytes[pos..end]); literals.clear();
                    if matches!(op, Operator::Br { .. } | Operator::BrTable { .. } | Operator::Return | Operator::Unreachable) { active = false; }
                }
            }
        }
    }
    Ok(out)
}

pub(super) fn simplify(module: &Module<'_>) -> Result<(Vec<u8>, Report)> {
    let mut stats = Report { input_bytes: module.bytes.len(), ..Report::default() };
    let mut code = Vec::new();
    push_leb(&mut code, module.bodies.len());
    for i in 0..module.bodies.len() { push_vec(&mut code, &body(module, i, &mut stats)?); }
    let mut output = module.bytes[..8].to_vec();
    for id in [1, 2, 3, 5, 6, 7, 12, 10, 11] {
        let section = if id == 10 { Some(code.as_slice()) } else { module.sections[id] };
        if let Some(section) = section { output.push(id as u8); push_vec(&mut output, section); }
    }
    stats.output_bytes = output.len();
    Ok((output, stats))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::wasm_compact::generated::validator;

    #[test]
    fn selects_constant_arms_without_losing_labels_or_effects() {
        let input = wat::parse_str(r#"(module
          (global $g (mut i32) (i32.const 0))
          (func (export "wit_call") (result i32)
            (block $out (result i32)
              (if $chosen (result i32) (i32.add (i32.const 2) (i32.const 3))
                (then (global.set $g (i32.const 7)) (br $chosen (i32.const 8)))
                (else (unreachable)))
              (drop)
              (if (i32.const 0) (then (unreachable)) (else (global.set $g (i32.const 9))))
              (br $out (global.get $g))
              (global.set $g (i32.const 42))
              (i32.const 3))))"#).unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let module = Module::parse(&input).unwrap();
        let (output, _) = simplify(&module).unwrap();
        if let Ok(dir) = std::env::var("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            std::fs::write(format!("{dir}/simplify-input.wasm"), &input).unwrap();
            std::fs::write(format!("{dir}/simplify-output.wasm"), &output).unwrap();
        }
        assert!(output.len() < input.len());
        validator().validate_all(&output).unwrap();
        let parsed = Module::parse(&output).unwrap();
        let mut reader = parsed.bodies[0].get_operators_reader().unwrap();
        let mut has_branch = false;
        let mut sets = 0;
        while !reader.eof() {
            match reader.read().unwrap() {
                Operator::If { .. } | Operator::Else | Operator::Unreachable | Operator::I32Add => panic!("unreduced instruction"),
                Operator::Br { relative_depth: 0 } => has_branch = true,
                Operator::GlobalSet { .. } => sets += 1,
                _ => (),
            }
        }
        assert!(has_branch);
        assert_eq!(sets, 2);
    }

    #[test]
    fn preserves_trapping_division_and_live_side_effects() {
        let input = wat::parse_str(r#"(module
          (global $g (export "effect") (mut i32) (i32.const 0))
          (func (export "wit_call") (result i32)
            (global.set $g (i32.const 1))
            (i32.div_s (i32.const 1) (i32.const 0))))"#).unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let (output, _) = simplify(&Module::parse(&input).unwrap()).unwrap();
        if let Ok(dir) = std::env::var("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            std::fs::write(format!("{dir}/simplify-trap-input.wasm"), &input).unwrap();
            std::fs::write(format!("{dir}/simplify-trap-output.wasm"), &output).unwrap();
        }
        validator().validate_all(&output).unwrap();
        let module = Module::parse(&output).unwrap();
        let mut reader = module.bodies[0].get_operators_reader().unwrap();
        let mut division = false;
        let mut effect = false;
        while !reader.eof() { match reader.read().unwrap() {
            Operator::I32DivS => division = true,
            Operator::GlobalSet { .. } => effect = true,
            _ => (),
        }}
        assert!(division && effect);
    }
}
