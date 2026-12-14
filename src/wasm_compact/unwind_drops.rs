//! An unconditional transfer unwinds the operand stack below its label values.
//! A drop can be omitted when that transfer discards the value on every path.
use super::sequence::Sequence;
use super::{
    binary::{Module, Result, Rewrite},
    outline::effect,
};
use serde_json::{json, Value};

fn signature(m: &Module<'_>, block_type: i64) -> (usize, usize) {
    if block_type == -64 {
        (0, 0)
    } else if block_type < 0 {
        (0, 1)
    } else {
        let (args, results) = &m.types[block_type as usize];
        (args.len(), results.len())
    }
}

pub(super) fn compact<'a>(m: &Module<'a>) -> Result<(Option<Module<'a>>, Value)> {
    let mut rewrite = Rewrite::new(m);
    let mut removed = 0;
    for (f, body) in m.bodies.iter().enumerate() {
        let results = m.signature(m.imports + f).1.len();
        let mut labels = vec![results];
        let mut arities = vec![0; body.ops.len()];
        for (i, op) in body.ops.iter().enumerate() {
            match op.code {
                0x02..=0x04 => {
                    let (params, results) = signature(m, op.arg);
                    labels.push(if op.code == 0x03 { params } else { results });
                }
                0x0b => {
                    labels.pop();
                }
                0x0c..=0x0e => {
                    // A validated br_table has the same label types at every target.
                    arities[i] = labels[labels.len() - 1 - op.branches()[0]];
                }
                _ => (),
            }
        }

        // None means normal fallthrough may need an exact stack height. Some(n)
        // means transfers discard everything below at most n required operands.
        let mut needed: Option<usize> = None;
        let mut outer = Vec::new();
        for (i, op) in body.ops.iter().enumerate().rev() {
            match op.code {
                0x0b => {
                    outer.push(needed.take());
                }
                0x05 => needed = None,
                0x02..=0x04 => {
                    let (params, results) = signature(m, op.arg);
                    needed = outer
                        .pop()
                        .expect("validated control frame")
                        .map(|n| params + usize::from(op.code == 0x04) + n.saturating_sub(results));
                }
                0x00 => needed = Some(0),
                0x0f => needed = Some(results),
                0x0c | 0x0e => needed = Some(arities[i] + usize::from(op.code == 0x0e)),
                0x0d => needed = needed.map(|n| 1 + n.max(arities[i])),
                0x1a if needed == Some(0) => {
                    rewrite.edits[f].push((op.range.clone(), Sequence::default()));
                    removed += 1;
                }
                _ => {
                    needed = needed.and_then(|n| {
                        let (pops, pushes) = match op.code {
                            0x01 => (0, 0),
                            0x1b => (3, 1),
                            0x43 | 0x44 => (0, 1),
                            _ => {
                                let (pops, types) = effect(m, body, op, true)?;
                                (pops, types.len())
                            }
                        };
                        Some(pops + n.saturating_sub(pushes))
                    });
                }
            }
        }
    }
    let candidate = if removed == 0 { None } else { Some(rewrite.apply(m)?) };
    Ok((candidate, json!({ "removed_drops": removed })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn drops_above_label_values_are_removed_only_on_unwinding_paths() {
        let source = wat::parse_str(
            r#"(module (func (export "run") (param i32) (result i32)
          (block (result i32)
            i32.const 7 i32.const 8 drop
            local.get 0 br_if 0
            drop
            (if (local.get 0) (then nop))
            i32.const 11 br 0)))"#,
        )
        .unwrap();
        let (bytes, detail) = compact(&Module::parse(&source).unwrap()).unwrap();
        assert_eq!(detail["removed_drops"], 1);
        let bytes = bytes.unwrap().encode();
        super::super::validate(&bytes).unwrap();
        let decoded = Module::parse(&bytes).unwrap();
        assert_eq!(decoded.bodies[0].ops.iter().filter(|op| op.code == 0x1a).count(), 1);

        let fallthrough = wat::parse_str(
            r#"(module (func (param i32) (result i32)
          (loop local.get 0 drop)
          i32.const 11 i32.const 8 drop return))"#,
        )
        .unwrap();
        assert!(compact(&Module::parse(&fallthrough).unwrap()).unwrap().0.is_none());
    }
}
