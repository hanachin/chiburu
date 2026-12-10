//! Replace repeated integer immediates with reads of private immutable constants.
use super::binary::{indexed, leb_size, push_leb, Module, Result, Rewrite};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use wasmparser::{BinaryReader, GlobalSectionReader};

pub(super) fn compact(m: &Module<'_>) -> Result<(Option<Vec<u8>>, Value)> {
    let mut counts = BTreeMap::new();
    for body in &m.bodies {
        for op in &body.ops {
            if matches!(op.code, 0x41 | 0x42) && op.range.len() > 2 {
                *counts.entry(body.bytes_for(op)).or_insert(0usize) += 1;
            }
        }
    }
    let mut indices = BTreeMap::new();
    let mut old_entries = &[][..];
    if let Some(section) = m.section(6) {
        let mut reader = BinaryReader::new(section, 0);
        reader.read_var_u32().map_err(|e| e.to_string())?;
        old_entries = &section[reader.original_position() as usize..];
        let globals = GlobalSectionReader::new(BinaryReader::new(section, 0)).map_err(|e| e.to_string())?;
        // Module::parse admitted only function imports and single integer initializers.
        for (index, global) in globals.into_iter().enumerate() {
            let global = global.map_err(|e| e.to_string())?;
            if global.ty.mutable { continue; }
            let expr = global.init_expr.get_binary_reader().range();
            let literal = &section[expr.start as usize..expr.end as usize - 1];
            if counts.contains_key(literal) && 1 + leb_size(index) < literal.len() {
                indices.entry(literal).or_insert(index);
            }
        }
    }

    // A one-byte global index keeps the replacement to two bytes and bounds
    // the number of extra per-instance constants. Prefer the largest net saving.
    let mut candidates = Vec::new();
    for (&literal, &count) in &counts {
        if indices.contains_key(literal) { continue; }
        let saved = count * (literal.len() - 2);
        let declaration = literal.len() + 3; // type, mutability and end
        if saved > declaration {
            candidates.push((std::cmp::Reverse(saved - declaration), literal));
        }
    }
    candidates.sort_unstable();
    let mut added = Vec::new();
    let mut next = m.globals.len();
    for (_, literal) in candidates.into_iter().take(128usize.saturating_sub(next)) {
        added.extend_from_slice(&[if literal[0] == 0x41 { 0x7f } else { 0x7e }, 0]);
        added.extend_from_slice(literal);
        added.push(0x0b);
        indices.insert(literal, next);
        next += 1;
    }
    if indices.is_empty() { return Ok((None, json!({"added_globals": 0, "reads": 0}))); }

    let mut sections = BTreeMap::new();
    if !added.is_empty() {
        let mut globals = Vec::new();
        push_leb(&mut globals, next);
        globals.extend_from_slice(old_entries);
        globals.extend_from_slice(&added);
        sections.insert(6, globals);
    }
    let mut rewrite = Rewrite::new(m);
    let mut reads = 0;
    for (f, body) in m.bodies.iter().enumerate() {
        for op in &body.ops {
            if !matches!(op.code, 0x41 | 0x42) { continue; }
            if let Some(&index) = indices.get(body.bytes_for(op)) {
                let mut get = Vec::new();
                indexed(&mut get, 0x23, index);
                rewrite.edits[f].push((op.range.clone(), get));
                reads += 1;
            }
        }
    }
    Ok((Some(rewrite.finish_with_sections(m, sections)?),
        json!({"added_globals": next - m.globals.len(), "reads": reads})))
}
