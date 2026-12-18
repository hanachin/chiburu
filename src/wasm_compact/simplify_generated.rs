//! Streaming, function-local simplification for the generated numeric subset.
use super::{Body, Module, Operator, Result};
use serde::Serialize;

#[derive(Default, Serialize)]
pub(super) struct Report {
    input_bytes: usize,
    output_bytes: usize,
    folds: usize,
    if_arms: usize,
    dead_ops: usize,
}

#[derive(Clone, Copy)]
enum Literal {
    I32(i32),
    I64(i64),
}
#[derive(Clone, Copy)]
struct Frame {
    parent: bool,
    selected: Option<bool>,
    is_if: bool,
}

fn fold(op: &Operator<'_>, a: Literal, b: Literal) -> Option<Literal> {
    use wasm_encoder::Instruction::*;
    match (a, b) {
        (Literal::I32(a), Literal::I32(b)) => Some(Literal::I32(match op {
            I32Add => a.wrapping_add(b),
            I32Sub => a.wrapping_sub(b),
            I32Mul => a.wrapping_mul(b),
            I32And => a & b,
            I32Or => a | b,
            I32Xor => a ^ b,
            I32Shl => a.wrapping_shl(b as u32),
            I32ShrS => a.wrapping_shr(b as u32),
            I32ShrU => ((a as u32).wrapping_shr(b as u32)) as i32,
            I32Eq => (a == b) as i32,
            I32Ne => (a != b) as i32,
            I32LtS => (a < b) as i32,
            I32GtS => (a > b) as i32,
            I32LeS => (a <= b) as i32,
            I32GeS => (a >= b) as i32,
            I32LtU => ((a as u32) < (b as u32)) as i32,
            I32GtU => ((a as u32) > (b as u32)) as i32,
            I32LeU => ((a as u32) <= (b as u32)) as i32,
            I32GeU => ((a as u32) >= (b as u32)) as i32,
            _ => return None,
        })),
        (Literal::I64(a), Literal::I64(b))
            if matches!(
                op,
                I64Eq | I64Ne | I64LtS | I64GtS | I64LeS | I64GeS | I64LtU | I64GtU | I64LeU | I64GeU
            ) =>
        {
            Some(Literal::I32(match op {
                I64Eq => (a == b) as i32,
                I64Ne => (a != b) as i32,
                I64LtS => (a < b) as i32,
                I64GtS => (a > b) as i32,
                I64LeS => (a <= b) as i32,
                I64GeS => (a >= b) as i32,
                I64LtU => ((a as u64) < (b as u64)) as i32,
                I64GtU => ((a as u64) > (b as u64)) as i32,
                I64LeU => ((a as u64) <= (b as u64)) as i32,
                I64GeU => ((a as u64) >= (b as u64)) as i32,
                _ => unreachable!(),
            }))
        }
        (Literal::I64(a), Literal::I64(b)) => Some(Literal::I64(match op {
            I64Add => a.wrapping_add(b),
            I64Sub => a.wrapping_sub(b),
            I64Mul => a.wrapping_mul(b),
            I64And => a & b,
            I64Or => a | b,
            I64Xor => a ^ b,
            I64Shl => a.wrapping_shl(b as u32),
            I64ShrS => a.wrapping_shr(b as u32),
            I64ShrU => ((a as u64).wrapping_shr(b as u32)) as i64,
            _ => return None,
        })),
        _ => None,
    }
}

fn body<'a>(body: &Body<'a>, stats: &mut Report) -> Result<Body<'a>> {
    let mut out = Vec::with_capacity(body.ops.len());
    let mut literals: Vec<(usize, Literal)> = Vec::with_capacity(2);
    let mut frames: Vec<Frame> = Vec::new();
    let mut active = true;
    for op in &body.ops {
        match *op {
            Operator::Block { .. } | Operator::Loop { .. } | Operator::If { .. } => {
                let is_if = matches!(op, Operator::If { .. });
                let selected = if active && is_if {
                    match literals.last().copied() {
                        Some((p, Literal::I32(v))) => {
                            out.truncate(p);
                            Some(v != 0)
                        }
                        _ => None,
                    }
                } else {
                    None
                };
                let parent = active;
                if selected.is_some() {
                    stats.if_arms += 1;
                }
                if parent {
                    if selected.is_some() {
                        let Operator::If(ty) = op else { unreachable!() };
                        out.push(Operator::Block(*ty));
                    } else {
                        out.push(op.clone());
                    }
                }
                frames.push(Frame {
                    parent,
                    selected,
                    is_if,
                });
                active = parent && selected.unwrap_or(true);
                literals.clear();
            }
            Operator::Else => {
                let frame = *frames.last().ok_or("unexpected else")?;
                if frame.parent && frame.selected.is_none() {
                    out.push(op.clone());
                }
                active = frame.parent && frame.is_if && frame.selected.map_or(true, |v| !v);
                literals.clear();
            }
            Operator::End => {
                if let Some(frame) = frames.pop() {
                    if frame.parent {
                        out.push(op.clone());
                    }
                    active = frame.parent;
                } else {
                    out.push(op.clone());
                }
                literals.clear();
            }
            _ if !active => {
                stats.dead_ops += 1;
                literals.clear();
            }
            Operator::I32Const(value) => {
                let p = out.len();
                out.push(op.clone());
                literals.push((p, Literal::I32(value)));
                if literals.len() > 2 {
                    literals.remove(0);
                }
            }
            Operator::I64Const(value) => {
                let p = out.len();
                out.push(op.clone());
                literals.push((p, Literal::I64(value)));
                if literals.len() > 2 {
                    literals.remove(0);
                }
            }
            _ => {
                let result = if literals.len() == 2 {
                    fold(op, literals[0].1, literals[1].1)
                } else {
                    None
                };
                let result = result.or_else(|| match (literals.last().map(|x| x.1), &op) {
                    (Some(Literal::I32(v)), Operator::I32Eqz) => Some(Literal::I32((v == 0) as i32)),
                    (Some(Literal::I64(v)), Operator::I64Eqz) => Some(Literal::I32((v == 0) as i32)),
                    _ => None,
                });
                if let Some(value) = result {
                    let p = if matches!(op, Operator::I32Eqz | Operator::I64Eqz) {
                        literals.last().unwrap().0
                    } else {
                        literals[0].0
                    };
                    out.truncate(p);
                    out.push(match value {
                        Literal::I32(v) => Operator::I32Const(v),
                        Literal::I64(v) => Operator::I64Const(v),
                    });
                    literals.clear();
                    literals.push((p, value));
                    stats.folds += 1;
                } else {
                    out.push(op.clone());
                    literals.clear();
                    if matches!(
                        op,
                        Operator::Br { .. } | Operator::BrTable { .. } | Operator::Return | Operator::Unreachable
                    ) {
                        active = false;
                    }
                }
            }
        }
    }
    Ok(Body::new(body.locals.clone(), out))
}

pub(super) fn simplify<'a>(module: &Module<'a>) -> Result<(Module<'a>, Report)> {
    let mut stats = Report {
        input_bytes: module.size(),
        ..Report::default()
    };
    let mut output = module.clone();
    for b in &mut output.bodies {
        let next = body(b, &mut stats)?;
        if next.bytes != b.bytes {
            *b = next.into();
        }
    }
    stats.output_bytes = output.size();
    Ok((output, stats))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::wasm_compact::generated::validator;

    #[test]
    fn shift_fold_crosses_signed_leb_widths() {
        // Replay the NativeNumericFolding witness through the actual encoder.
        // Two short immediates and a shift can be smaller than one literal.
        let input = wat::parse_str(
            r#"(module (func (export "wit_call") (result i32) i32.const 1 i32.const 30 i32.shl))"#,
        )
        .unwrap();
        let module = Module::parse(&input).unwrap();
        let (output, report) = simplify(&module).unwrap();
        let encoded = output.encode();
        validator().validate_all(&encoded).unwrap();
        let parsed = Module::parse(&encoded).unwrap();
        assert_eq!(report.folds, 1);
        assert!(matches!(parsed.bodies[0].ops[0], Operator::I32Const(1_073_741_824)));
        assert_eq!(parsed.bodies[0].ops.len() + 2, module.bodies[0].ops.len());
        assert_eq!(encoded.len(), input.len() + 1);
    }

    #[test]
    fn selects_constant_arms_without_losing_labels_or_effects() {
        let input = wat::parse_str(
            r#"(module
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
              (i32.const 3))))"#,
        )
        .unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let module = Module::parse(&input).unwrap();
        let (output, _) = simplify(&module).unwrap();
        let output = output.encode();
        if let Ok(dir) = std::env::var("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            std::fs::write(format!("{dir}/simplify-input.wasm"), &input).unwrap();
            std::fs::write(format!("{dir}/simplify-output.wasm"), &output).unwrap();
        }
        assert!(output.len() < input.len());
        validator().validate_all(&output).unwrap();
        let parsed = Module::parse(&output).unwrap();
        let reader = &parsed.bodies[0].ops;
        let mut has_branch = false;
        let mut sets = 0;
        for op in reader {
            match op {
                Operator::If { .. } | Operator::Else | Operator::Unreachable | Operator::I32Add => {
                    panic!("unreduced instruction")
                }
                Operator::Br(0) => has_branch = true,
                Operator::GlobalSet { .. } => sets += 1,
                _ => (),
            }
        }
        assert!(has_branch);
        assert_eq!(sets, 2);
    }

    #[test]
    fn preserves_trapping_division_and_live_side_effects() {
        let input = wat::parse_str(
            r#"(module
          (global $g (export "effect") (mut i32) (i32.const 0))
          (func (export "wit_call") (result i32)
            (global.set $g (i32.const 1))
            (i32.div_s (i32.const 1) (i32.const 0))))"#,
        )
        .unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let (output, _) = simplify(&Module::parse(&input).unwrap()).unwrap();
        let output = output.encode();
        if let Ok(dir) = std::env::var("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            std::fs::write(format!("{dir}/simplify-trap-input.wasm"), &input).unwrap();
            std::fs::write(format!("{dir}/simplify-trap-output.wasm"), &output).unwrap();
        }
        validator().validate_all(&output).unwrap();
        let module = Module::parse(&output).unwrap();
        let reader = &module.bodies[0].ops;
        let mut division = false;
        let mut effect = false;
        for op in reader {
            match op {
                Operator::I32DivS => division = true,
                Operator::GlobalSet { .. } => effect = true,
                _ => (),
            }
        }
        assert!(division && effect);
    }
}
