//! Keep the identity of the runtime globals across optimizer renumbering.
use std::collections::BTreeMap;
use wasmparser::{BinaryReader, Encoding, ExternalKind, Parser, Payload, TypeRef, ValType};
use wast::core::{GlobalKind, ModuleField};

use super::{
    binary::{push_leb, push_vec, Result},
    validate,
};

const PREFIX: &str = "__chiburu_global:";
pub(super) const REQUEST_GUARD_MARKER: &str = "__chiburu_global:used";
const ROLES: [&str; 8] = ["heap", "string_view_next", "string_view_end", "used",
    "input_start", "input_length", "stream_pending", "host_contract"];
const HEAP_MARKER: &str = "__chiburu_global:heap";
const MARKERS: [&str; 8] = [
    HEAP_MARKER,
    "__chiburu_global:string_view_next",
    "__chiburu_global:string_view_end",
    REQUEST_GUARD_MARKER,
    "__chiburu_global:input_start",
    "__chiburu_global:input_length",
    "__chiburu_global:stream_pending",
    "__chiburu_global:host_contract",
];

pub(crate) fn is_runtime_role(name: &str) -> bool {
    ROLES.contains(&name)
}

pub(crate) fn mark(fields: &mut [ModuleField<'_>]) -> Result<()> {
    for field in fields {
        let ModuleField::Global(global) = field else { continue };
        let Some(id) = global.id else { continue };
        let Some(role) = ROLES.iter().position(|&role| role == id.name()) else {
            continue;
        };
        if !matches!(global.kind, GlobalKind::Inline(_))
            || !global.ty.mutable
            || global.ty.shared
            || global.ty.ty != wast::core::ValType::I32
        {
            return Err(format!("invalid Chiburu runtime global: ${}", id.name()));
        }
        global.exports.names.push(MARKERS[role]);
    }
    Ok(())
}

pub(super) fn check_resolved(
    globals: &[Vec<u8>],
    exports: &mut Vec<wasmparser::Export<'_>>,
    keep: bool,
) -> Result<()> {
    let mut marked = BTreeMap::new();
    for e in exports.iter() {
        let i = e.index as usize;
        if let Some(role) = e.name.strip_prefix(PREFIX) {
            if !ROLES.contains(&role)
                || e.kind != ExternalKind::Global
                || !globals.get(i).is_some_and(|g| g.starts_with(&[0x7f, 1]))
                || marked.values().any(|r| *r == role)
                || marked.insert(i, role).is_some()
            {
                return Err(format!("invalid runtime global marker: {role}"));
            }
        } else if e.kind == ExternalKind::Global && globals[i][1] != 0 {
            return Err(format!("mutable Wasm global #{i} has a public export"));
        }
    }
    validate_roles(&marked, globals.iter().map(|g| g[1] != 0))?;
    if !keep {
        exports.retain(|e| !e.name.starts_with(PREFIX));
    }
    Ok(())
}

fn read<T>(value: wasmparser::Result<T>) -> Result<T> {
    value.map_err(|error| error.to_string())
}

fn inspect(input: &[u8]) -> Result<(Vec<&'static str>, Vec<&[u8]>)> {
    validate(input)?;
    let mut types = Vec::new();
    let mut marked = BTreeMap::new();
    let mut public_globals = Vec::new();
    let mut retained_exports = Vec::new();
    for payload in Parser::new(0).parse_all(input) {
        match read(payload)? {
            Payload::Version {
                encoding: Encoding::Component,
                ..
            } => return Err("expected a core Wasm module for global validation".into()),
            Payload::ImportSection(imports) => {
                for entry in imports.into_imports() {
                    let entry = read(entry)?;
                    if let TypeRef::Global(ty) = entry.ty {
                        if ty.mutable {
                            return Err(format!("imported mutable global {}.{}", entry.module, entry.name));
                        }
                        types.push(ty);
                    }
                }
            }
            Payload::GlobalSection(globals) => {
                for global in globals {
                    types.push(read(global)?.ty);
                }
            }
            Payload::ExportSection(exports) => {
                let end = exports.range().end;
                let mut exports = exports.into_iter_with_offsets().peekable();
                while let Some(entry) = exports.next() {
                    let (start, export) = read(entry)?;
                    if let Some(role) = export.name.strip_prefix(PREFIX) {
                        let Some(role) = ROLES.iter().copied().find(|name| *name == role) else {
                            return Err(format!("unknown runtime global marker: {}", export.name));
                        };
                        let index = export.index as usize;
                        if export.kind != ExternalKind::Global
                            || types
                                .get(index)
                                .is_none_or(|ty| !ty.mutable || ty.shared || ty.content_type != ValType::I32)
                        {
                            return Err(format!("invalid runtime global marker: {}", export.name));
                        }
                        if let Some(previous) = marked.insert(index, role) {
                            return Err(format!(
                                "runtime global markers {previous} and {role} refer to global #{index}"
                            ));
                        }
                    } else {
                        if export.kind == ExternalKind::Global {
                            public_globals.push(export.index as usize);
                        }
                        let next = match exports.peek() {
                            Some(Ok((start, _))) => *start,
                            Some(Err(error)) => return Err(error.to_string()),
                            None => end,
                        };
                        retained_exports.push(&input[start as usize..next as usize]);
                    }
                }
            }
            _ => (),
        }
    }
    validate_roles(&marked, types.iter().map(|ty| ty.mutable))?;
    if let Some(index) = public_globals.into_iter().find(|&index| types[index].mutable) {
        return Err(format!("mutable Wasm global #{index} has a public export"));
    }
    let roles = ROLES
        .into_iter()
        .filter(|role| marked.values().any(|name| name == role))
        .collect();
    Ok((roles, retained_exports))
}

/// Accept only the mutable globals identified by the emitter.
pub fn verify(input: &[u8]) -> Result<Vec<&'static str>> {
    inspect(input).map(|(roles, _)| roles)
}

/// Verify the layout and strip the runtime global markers.
pub fn seal(input: &[u8]) -> Result<(Vec<u8>, Vec<&'static str>)> {
    let (roles, retained_exports) = inspect(input)?;
    let mut exports = Vec::new();
    push_leb(&mut exports, retained_exports.len());
    for entry in retained_exports {
        exports.extend_from_slice(entry);
    }
    // Change only the export section. All instruction bytes and indices
    // survive exactly as verified, including those of immutable globals.
    let mut reader = BinaryReader::new(&input[8..], 8);
    while !reader.eof() {
        let start = reader.original_position() as usize;
        let section = read(reader.read_u8())?;
        let length = read(reader.read_var_u32())? as usize;
        read(reader.read_bytes(length))?;
        if section == 7 {
            let mut output = input[..start].to_vec();
            output.push(section);
            push_vec(&mut output, &exports);
            output.extend_from_slice(&input[reader.original_position() as usize..]);
            return Ok((output, roles));
        }
    }
    Err("missing Wasm export section for runtime globals".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn marks_only_runtime_roles_and_strips_them_after_validation() {
        let wat = r#"(module
            (global $used (mut i32) (i32.const 0))
            (global $constant (export "constant") i32 (i32.const 9))
            (global $string_view_next (mut i32) (i32.const 100))
            (global $heap (mut i32) (i32.const 1000))
            (global $string_view_end (mut i32) (i32.const 0))
            (global $input_length (mut i32) (i32.const 0))
            (global $input_start (mut i32) (i32.const 0))
            (global $stream_pending (mut i32) (i32.const 0))
            (global $host_contract (mut i32) (i32.const 0))
            (func (export "read") (result i32 i32 i32 i32 i32 i32 i32 i32 i32)
                (global.get $used) (global.get $constant) (global.get $string_view_next)
                (global.get $heap) (global.get $string_view_end)
                (global.get $input_start) (global.get $input_length) (global.get $stream_pending) (global.get $host_contract)))"#;
        let (marked, _) = crate::function_locals::fixture(wat, false, true).unwrap();
        let (plain, _) = crate::function_locals::fixture(wat, false, false).unwrap();
        let (sealed, roles) = seal(&marked).unwrap();
        assert_eq!(roles, ROLES);
        assert_eq!(sealed, plain);
        assert!(seal(&sealed).unwrap_err().contains("missing runtime global marker"));
    }

    #[test]
    fn rejects_unknown_globals_even_when_other_roles_are_absent() {
        let roles = r#"
            (global (export "__chiburu_global:used") (mut i32) (i32.const 0))
            (global (export "__chiburu_global:heap") (mut i32) (i32.const 1000))"#;
        let module = |extra| wat::parse_str(format!("(module {roles} {extra})")).unwrap();
        assert_eq!(seal(&module("")).unwrap().1, ["heap", "used"]);
        let extra = module("(global (mut i32) (i32.const 0))");
        assert_eq!(
            seal(&extra).unwrap_err(),
            "unexpected mutable Wasm globals at indices [2]"
        );
        let alias = module(r#"(export "__chiburu_global:string_view_end" (global 0))"#);
        assert!(seal(&alias).unwrap_err().contains("refer to global #0"));
        let exposed = module(r#"(export "accidental" (global 0))"#);
        assert!(seal(&exposed).unwrap_err().contains("has a public export"));
        let wrong_type = module(r#"(global (export "__chiburu_global:string_view_end") i32 (i32.const 0))"#);
        assert!(seal(&wrong_type).unwrap_err().contains("invalid runtime global marker"));
    }

    #[test]
    fn rejects_imported_mutable_globals() {
        let wasm = wat::parse_str(
            r#"(module
            (import "host" "state" (global (mut i32)))
            (global (export "__chiburu_global:heap") (mut i32) (i32.const 1000))
            (global (export "__chiburu_global:used") (mut i32) (i32.const 0)))"#,
        )
        .unwrap();
        assert_eq!(seal(&wasm).unwrap_err(), "imported mutable global host.state");
    }
}

fn validate_roles(marked: &BTreeMap<usize, &str>, mutable: impl Iterator<Item = bool>) -> Result<()> {
    for required in ["heap", "used"] {
        if !marked.values().any(|role| *role == required) {
            return Err(format!("missing runtime global marker: {required}"));
        }
    }
    let unexpected: Vec<_> = mutable
        .enumerate()
        .filter_map(|(index, ty)| (ty && !marked.contains_key(&index)).then_some(index))
        .collect();
    if !unexpected.is_empty() {
        return Err(format!("unexpected mutable Wasm globals at indices {unexpected:?}"));
    }
    Ok(())
}

// Use the final, optimizer-renumbered heap marker. Active data alone
// omits zero-filled scratch and the reserved view and frame slots.
pub(super) fn heap_start(module: &super::Module<'_>) -> Result<Option<u32>> {
    let Some((_, _, index)) = module.export_items.iter().find(|(name, _, _)| name == HEAP_MARKER) else {
        return Ok(None);
    };
    let Some([0x7f, 1, 0x41, bytes @ .., 0x0b]) = module.initializers.get(*index).map(Vec::as_slice) else {
        return Err("invalid initial heap".into());
    };
    let mut reader = BinaryReader::new(bytes, 0);
    let start = read(reader.read_var_i32())?;
    if !reader.eof() || start < 0 {
        return Err("invalid heap offset".into());
    }
    Ok(Some(start as u32))
}

pub(super) fn seal_plan(module: &mut super::Module<'_>) -> Result<Vec<&'static str>> {
    let mut exports = Vec::new();
    for (name, kind, index) in &module.export_items {
        let kind = match kind {
            0 => ExternalKind::Func,
            2 => ExternalKind::Memory,
            3 => ExternalKind::Global,
            _ => return Err("unexpected release export".into()),
        };
        exports.push(wasmparser::Export {
            name,
            kind,
            index: *index as u32,
        });
    }
    check_resolved(&module.initializers, &mut exports, true)?;
    let roles = ROLES
        .into_iter()
        .filter(|role| exports.iter().any(|e| e.name.strip_prefix(PREFIX) == Some(role)))
        .collect();
    module.export_items.retain(|(name, _, _)| !name.starts_with(PREFIX));
    module.update_exports();
    Ok(roles)
}
