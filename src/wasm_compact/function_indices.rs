//! Share remaining private function bodies and give common references shorter indices.
use super::binary::{indexed, push_leb, push_vec, Module, Result};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};
use wasmparser::{BinaryReader, ElementItems, ElementSectionReader, ExportSectionReader, ExternalKind};

fn read<T>(result: wasmparser::Result<T>) -> Result<T> {
    result.map_err(|error| error.to_string())
}

pub(super) fn compact(module: &Module<'_>) -> Result<(Option<Vec<u8>>, Value)> {
    let skip = |reason| Ok((None, json!({"skipped": reason})));
    // Custom metadata can contain physical function indices.
    if module.section(0).is_some() {
        return skip("custom sections");
    }
    let Some(pinned) = module.pinned_signatures()? else {
        return skip("table or element initializer expression");
    };
    let elements = module.section(9)
        .map(|section| read(ElementSectionReader::new(BinaryReader::new(section, 0))))
        .transpose()?;

    let mut canonical: Vec<_> = (0..module.ids.len()).collect();
    let mut bodies = HashMap::new();
    let mut merged = 0;
    for (i, body) in module.bodies.iter().enumerate() {
        let id = module.imports + i;
        if !pinned[id] {
            let first = *bodies.entry((module.signature(id), body.bytes)).or_insert(id);
            canonical[id] = first;
            merged += usize::from(first != id);
        }
    }
    let mut pending: Vec<_> = (module.imports..module.ids.len()).filter(|&id| pinned[id]).collect();
    let mut live = pinned;
    let mut references = vec![0usize; module.ids.len()];
    if let Some(elements) = &elements {
        for element in elements.clone() {
            let ElementItems::Functions(items) = read(element)?.items else { unreachable!() };
            for item in items {
                references[read(item)? as usize] += 1;
            }
        }
    }
    while let Some(id) = pending.pop() {
        for op in &module.bodies[id - module.imports].ops {
            if !matches!(op.code, 0x10 | 0xd2) { continue; }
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
    let mut codes = Vec::new();
    push_leb(&mut signatures, order.len());
    push_leb(&mut codes, order.len());
    let mut encoded = Vec::new();
    for &id in &order {
        push_leb(&mut signatures, module.ids[id]);
        let body = &module.bodies[id - module.imports];
        let mut cursor = 0;
        encoded.clear();
        for op in &body.ops {
            if !matches!(op.code, 0x10 | 0xd2) { continue; }
            let target = map(op.arg as usize);
            if target == op.arg as usize { continue; }
            encoded.extend_from_slice(&body.bytes[cursor..op.range.start]);
            indexed(&mut encoded, op.code, target);
            cursor = op.range.end;
        }
        encoded.extend_from_slice(&body.bytes[cursor..]);
        push_vec(&mut codes, &encoded);
    }
    let mut replacement = BTreeMap::from([(3, signatures), (10, codes)]);
    if let Some(exports) = module.section(7) {
        let exports = read(ExportSectionReader::new(BinaryReader::new(exports, 0)))?;
        let mut output = Vec::new();
        push_leb(&mut output, exports.count() as usize);
        for export in exports {
            let export = read(export)?;
            push_vec(&mut output, export.name.as_bytes());
            let id = export.index as usize;
            let (kind, id) = match export.kind {
                ExternalKind::Func => (0, map(id)),
                ExternalKind::Table => (1, id),
                ExternalKind::Memory => (2, id),
                ExternalKind::Global => (3, id),
                _ => return skip("unsupported export kind"),
            };
            indexed(&mut output, kind, id);
        }
        replacement.insert(7, output);
    }
    if let Some(start) = module.section(8) {
        let id = read(BinaryReader::new(start, 0).read_var_u32())? as usize;
        let mut output = Vec::new();
        push_leb(&mut output, map(id));
        replacement.insert(8, output);
    }
    if let (Some(raw), Some(elements)) = (module.section(9), elements) {
        let mut output = Vec::new();
        let mut cursor = 0;
        for element in elements {
            let element = read(element)?;
            let ElementItems::Functions(items) = element.items else { unreachable!() };
            // Copy the flags, offset expression, and entry count unchanged.
            let start = items.original_position() as usize;
            output.extend_from_slice(&raw[cursor..start]);
            for item in items {
                push_leb(&mut output, map(read(item)? as usize));
            }
            cursor = element.range.end as usize;
        }
        output.extend_from_slice(&raw[cursor..]);
        replacement.insert(9, output);
    }
    Ok((Some(module.replace(replacement)), json!({
        "merged_functions": merged,
        "removed_functions": module.bodies.len() - order.len(),
        "reindexed_functions": order.iter().enumerate().filter(|&(new, &old)| module.imports + new != old).count(),
    })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserves_table_entries_and_shares_callers_on_the_next_round() {
        let input = wat::parse_str(r#"(module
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
                global.get $init i32.add))"#).unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let (first, proof) = compact(&Module::parse(&input).unwrap()).unwrap();
        let first = first.unwrap();
        assert_eq!(proof["merged_functions"], 1);
        let (second, proof) = compact(&Module::parse(&first).unwrap()).unwrap();
        let second = second.unwrap();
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
