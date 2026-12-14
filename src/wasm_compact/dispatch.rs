//! Encode dense, uniform call dispatchers as a private function table.
use super::binary::{leb_size, Body, Module, Rewrite};
use super::sequence::{indexed, signed_constant, Sequence};
use super::{validate, Result};
use serde_json::{json, Value};

fn match_dispatch(module: &Module<'_>, index: usize, body: &Body<'_>) -> Option<(usize, Vec<usize>)> {
    let (params, results) = module.signature(index);
    if body.locals.len() != params.len() {
        return None;
    }
    let blocks = body
        .ops
        .iter()
        .take_while(|op| op.code == 0x02 && op.arg == -64)
        .count();
    let arms = blocks.checked_sub(1)?;
    let [selector, table] = body.ops.get(blocks..blocks + 2)? else {
        return None;
    };
    let selected = selector.arg as usize;
    if arms < 2
        || selector.code != 0x20
        || params.get(selected) != Some(&0x7f)
        || table.code != 0x0e
        || table.branches().iter().copied().ne(0..blocks)
    {
        return None;
    }
    let forwarded: Vec<_> = (0..params.len()).filter(|&slot| slot != selected).collect();
    let case_len = forwarded.len() + 3;
    let case_start = blocks + 2;
    let case_end = case_start.checked_add(arms.checked_mul(case_len)?)?;
    let [close, trap, end] = body.ops.get(case_end..)? else {
        return None;
    };
    if [close.code, trap.code, end.code] != [0x0b, 0x00, 0x0b] {
        return None;
    }
    let signature = (forwarded.iter().map(|&slot| params[slot]).collect(), results.clone());
    let mut targets = Vec::with_capacity(arms);
    for case in body.ops[case_start..case_end].chunks_exact(case_len) {
        let call = &case[case_len - 2];
        if case[0].code != 0x0b
            || call.code != 0x10
            || case[case_len - 1].code != 0x0f
            || case[1..case_len - 2]
                .iter()
                .zip(&forwarded)
                .any(|(op, &slot)| op.code != 0x20 || op.arg as usize != slot)
        {
            return None;
        }
        let target = call.arg as usize;
        if module.signature(target) != &signature {
            return None;
        }
        targets.push(target);
    }
    Some((selected, targets))
}

fn indirect_body(arity: usize, selector: usize, first: usize, len: usize, signature: usize) -> Sequence {
    let mut bytes = Sequence::declarations(&[]); // no additional locals
    indexed(&mut bytes, 0x20, selector);
    signed_constant(&mut bytes, 0x41, i64::from(len as i32));
    // Reject out-of-range selectors before adding the offset of this group.
    bytes.push(0x4f);
    signed_constant(&mut bytes, 4, -64);
    bytes.push(0);
    bytes.push(11); // ge_u, if, unreachable, end
    for slot in (0..arity).filter(|&slot| slot != selector) {
        indexed(&mut bytes, 0x20, slot);
    }
    indexed(&mut bytes, 0x20, selector);
    if first != 0 {
        signed_constant(&mut bytes, 0x41, i64::from(first as i32));
        bytes.push(0x6a); // add
    }
    indexed(&mut bytes, 0x11, signature);
    bytes.push(11); // table 0, end
    bytes
}

pub(super) fn compact(input: &[u8]) -> Result<(Vec<u8>, Value)> {
    validate(input)?;
    let unchanged = |reason: &str| {
        (
            input.to_vec(),
            json!({
                "input_bytes": input.len(), "output_bytes": input.len(), "skipped": reason,
            }),
        )
    };
    let module = match Module::parse(input) {
        Ok(module) => module,
        Err(reason) => return Ok(unchanged(&reason)),
    };
    let (output, report) = run(module)?;
    let bytes = output.encode();
    validate(&bytes)?;
    Ok((bytes, report))
}

pub(super) fn run(module: Module<'_>) -> Result<(Module<'_>, Value)> {
    let unchanged = |reason: &str| {
        (
            module.clone(),
            json!({"input_bytes":module.size(),"output_bytes":module.size(),"skipped":reason}),
        )
    };
    if [0, 4, 9].iter().any(|&id| module.section(id).is_some()) {
        return Ok(unchanged("contains a table, elements, or custom metadata"));
    }

    let mut rewrite = Rewrite::new(&module);
    let mut entries = Vec::new();
    let mut dispatchers = 0;
    for (i, body) in module.bodies.iter().enumerate() {
        let index = module.imports + i;
        let Some((selector, targets)) = match_dispatch(&module, index, body) else {
            continue;
        };
        if u32::try_from(entries.len().saturating_add(targets.len())).is_err() {
            break;
        }
        let replacement = indirect_body(
            module.signature(index).0.len(),
            selector,
            entries.len(),
            targets.len(),
            module.ids[targets[0]],
        );
        let table_bytes: usize = targets.iter().map(|&target| leb_size(target)).sum();
        if replacement.len() + table_bytes >= body.bytes.len() {
            continue;
        }
        rewrite.edits[i].push((0..body.bytes.len(), replacement));
        entries.extend(targets);
        dispatchers += 1;
    }
    if dispatchers == 0 {
        return Ok(unchanged("no profitable dense call dispatchers"));
    }

    let mut output = rewrite.apply(&module)?;
    let table_entries = entries.len();
    output.install_table(entries);
    if output.size() >= module.size() {
        return Ok(unchanged("table overhead exceeds the code savings"));
    }

    let report = json!({
        "input_bytes": module.size(), "output_bytes": output.size(),
        "dispatchers": dispatchers, "table_entries": table_entries, "request_execution_used": false,
    });
    Ok((output, report))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fmt::Write;

    fn switch(name: &str, arms: usize, offset: usize) -> String {
        let mut code = format!("(func (export \"{name}\") (param i32 i64) (result i64 i32) ");
        for _ in 0..=arms {
            code.push_str("block ");
        }
        code.push_str("local.get 0 br_table ");
        for arm in 0..=arms {
            write!(code, "{arm} ").unwrap();
        }
        for arm in 0..arms {
            let callee = if (arm + offset) % 2 == 0 { "$left" } else { "$right" };
            write!(code, "end local.get 1 call {callee} return ").unwrap();
        }
        code.push_str("end unreachable)");
        code
    }

    const CALLEES: &str = "(func $left (param i64) (result i64 i32) local.get 0 i32.const 1)
                          (func $right (param i64) (result i64 i32) local.get 0 i32.const 2)";

    fn module(body: &str) -> Vec<u8> {
        let input = wat::parse_str(format!("(module {CALLEES} {body})")).unwrap();
        crate::wasm_prune::strip_debug_names(input).unwrap().0
    }

    #[test]
    fn compacts_uniform_dispatchers_with_separate_selector_ranges() {
        let input = module(&format!("{}{}", switch("first", 48, 0), switch("second", 65, 1)));
        let (output, proof) = compact(&input).unwrap();
        assert_eq!(proof["dispatchers"], 2);
        assert_eq!(proof["table_entries"], 113);
        assert!(output.len() < input.len());
        let packed = Module::parse(&output).unwrap();
        assert_eq!(packed.section(4), Some(&[1, 0x70, 1, 113, 113][..]));
        for body in &packed.bodies[2..] {
            assert!(body.ops.iter().any(|op| op.code == 0x11));
            assert_eq!(body.ops[2].code, 0x4f);
        }
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("dispatch-input.wasm"), &input).unwrap();
            std::fs::write(directory.join("dispatch-output.wasm"), output).unwrap();
        }
    }

    #[test]
    fn keeps_general_branch_tables_and_existing_tables() {
        let swapped = switch("first", 48, 0).replace("br_table 0 1 ", "br_table 1 0 ");
        let input = module(&swapped);
        assert_eq!(compact(&input).unwrap().0, input);
        let input = module(&format!("(table 1 funcref) {}", switch("first", 48, 0)));
        assert_eq!(compact(&input).unwrap().0, input);
    }
}
