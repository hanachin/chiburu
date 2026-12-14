//! Share remaining private function bodies and give common references shorter indices.
use super::binary::{push_leb, Module, Result};
use super::sequence::{indexed, Sequence};
use serde_json::{json, Value};
use std::collections::HashMap;
#[cfg(test)]
use wasmparser::{BinaryReader, ElementItems, ElementSectionReader};
pub(super) fn compact<'a>(module: &Module<'a>) -> Result<(Option<Module<'a>>, Value)> {
    let skip = |reason| Ok((None, json!({"skipped": reason})));
    // Custom metadata can contain physical function indices.
    if module.section(0).is_some() {
        return skip("custom sections");
    }
    let Some(pinned) = module.pinned_signatures()? else {
        return skip("table or element initializer expression");
    };
    let mut canonical: Vec<_> = (0..module.ids.len()).collect();
    let mut bodies = HashMap::new();
    let mut merged = 0;
    for (i, body) in module.bodies.iter().enumerate() {
        let id = module.imports + i;
        if !pinned[id] {
            let first = *bodies.entry((module.signature(id), body.bytes.as_ref())).or_insert(id);
            canonical[id] = first;
            merged += usize::from(first != id);
        }
    }
    let mut pending: Vec<_> = (module.imports..module.ids.len()).filter(|&id| pinned[id]).collect();
    let mut live = pinned;
    let mut references = vec![0usize; module.ids.len()];
    for (_, items) in &module.elements {
        for &id in items {
            references[id] += 1;
        }
    }
    while let Some(id) = pending.pop() {
        for op in &module.bodies[id - module.imports].ops {
            if !matches!(op.code, 0x10 | 0xd2) {
                continue;
            }
            let target = canonical[op.arg as usize];
            references[target] += 1;
            if !live[target] {
                live[target] = true;
                pending.push(target);
            }
        }
    }
    let mut order: Vec<_> = (module.imports..module.ids.len()).filter(|&id| live[id]).collect();
    order.sort_by_key(|&id| std::cmp::Reverse(references[id]));
    let mut indices = vec![usize::MAX; module.ids.len()];
    for (id, index) in indices[..module.imports].iter_mut().enumerate() {
        *index = id;
    }
    for (new, &old) in (module.imports..).zip(&order) {
        indices[old] = new;
    }
    let map = |old: usize| indices[canonical[old]];
    let mut signatures = Vec::new();
    let mut next = module.clone();
    next.bodies.clear();
    next.ids.truncate(module.imports);

    push_leb(&mut signatures, order.len());
    for &id in &order {
        push_leb(&mut signatures, module.ids[id]);
        next.ids.push(module.ids[id]);
        let body = &module.bodies[id - module.imports];
        let mut edits = vec![];
        for op in &body.ops {
            if !matches!(op.code, 0x10 | 0xd2) {
                continue;
            }
            let target = map(op.arg as usize);
            if target != op.arg as usize {
                let mut bytes = Sequence::default();
                indexed(&mut bytes, op.code, target);
                edits.push((op.range.clone(), bytes));
            }
        }
        next.bodies.push(if edits.is_empty() {
            body.clone()
        } else {
            body.edited(&module.signature(id).0, &edits)?.into()
        });
    }
    next.set_section(3, signatures);
    if module.section(7).is_some() {
        for (_, kind, id) in &mut next.export_items {
            if *kind == 0 {
                *id = map(*id);
            } else if *kind > 3 {
                return skip("unsupported export kind");
            }
        }
        next.update_exports();
    }
    if let Some(id) = module.start {
        let mut section = vec![];
        next.start = Some(map(id));
        push_leb(&mut section, map(id));
        next.set_section(8, section);
    }
    if !next.elements.is_empty() {
        for (_, items) in &mut next.elements {
            for id in items {
                *id = map(*id);
            }
        }
        next.update_elements();
    }
    Ok((
        Some(next),
        json!({
            "merged_functions": merged,
            "removed_functions": module.bodies.len() - order.len(),
            "reindexed_functions": order.iter().enumerate().filter(|&(new, &old)| module.imports + new != old).count(),
        }),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserves_table_entries_and_shares_callers_on_the_next_round() {
        let input = wat::parse_str(
            r#"(module
            (type $value (func (result i32)))
            (table (export "table") 2 funcref)
            (global $init (mut i32) (i32.const 0))
            (func $a (type $value) i32.const 5)
            (func $b (type $value) i32.const 5)
            (func $caller_a (type $value) call $a)
            (func $caller_b (type $value) call $b)
            (func $entry_a (type $value) i32.const 8)
            (func $entry_b (type $value) i32.const 8)
            (elem (i32.const 0) $entry_a $entry_b)
            (func $start i32.const 6 global.set $init)
            (start $start)
            (func (export "sum") (param i32) (result i32)
                call $caller_a call $caller_b i32.add
                local.get 0 call_indirect (type $value) i32.add
                global.get $init i32.add))"#,
        )
        .unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let (first, proof) = compact(&Module::parse(&input).unwrap()).unwrap();
        let first = first.unwrap().encode();
        assert_eq!(proof["merged_functions"], 1);
        let (second, proof) = compact(&Module::parse(&first).unwrap()).unwrap();
        let second = second.unwrap().encode();
        assert_eq!(proof["merged_functions"], 1);
        let module = Module::parse(&second).unwrap();
        let elements = ElementSectionReader::new(BinaryReader::new(module.section(9).unwrap(), 0)).unwrap();
        let ElementItems::Functions(items) = elements.into_iter().next().unwrap().unwrap().items else {
            panic!("expected the original indexed element segment");
        };
        let targets: Vec<_> = items.into_iter().collect::<wasmparser::Result<_>>().unwrap();
        assert_ne!(targets[0], targets[1]);
        wasmparser::Validator::new().validate_all(&second).unwrap();
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("function-indices-input.wasm"), input).unwrap();
            std::fs::write(directory.join("function-indices-output.wasm"), second).unwrap();
        }
    }
}
