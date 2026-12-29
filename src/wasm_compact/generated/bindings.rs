//! Rebind literal sections of an editor module with identical code and
//! declarations. The unchanged signatures supply the function type indices.
//! Only handle the closed shapes emitted by the typed builder.
use super::{
    super::{
        binary::{indexed, push_leb, push_vec, signed_constant, STRING_CONSTANTS},
        ReleasePlan,
    },
    Report,
};
use wast::core::{DataKind, DataVal, FuncKind, GlobalKind, Instruction, ModuleField, ModuleKind};

pub(crate) fn relink(original: &ReleasePlan, wat: &wast::Wat<'_>) -> Option<(ReleasePlan, Report)> {
    let wast::Wat::Module(module) = wat else { return None };
    let ModuleKind::Text(fields) = &module.kind else {
        return None;
    };
    let mut plan = original.clone();
    let m = &mut plan.0;
    let mut imports = Vec::new();
    push_leb(&mut imports, m.imports + m.imported_globals);
    let mut functions = 0;
    let mut constants = 0;
    let mut data = Vec::new();
    let segments = fields
        .iter()
        .filter(|field| matches!(field, ModuleField::Data(_)))
        .count();
    push_leb(&mut data, segments);
    m.data.clear();
    for field in fields {
        match field {
            ModuleField::Func(f) => {
                let FuncKind::Import(import, false) = &f.kind else {
                    continue;
                };
                push_vec(&mut imports, import.module.as_bytes());
                push_vec(&mut imports, import.field.as_bytes());
                indexed(&mut imports, 0, *m.ids.get(functions)?);
                functions += 1;
            }
            ModuleField::Global(g) => {
                let GlobalKind::Import(import) = &g.kind else { continue };
                if import.module != STRING_CONSTANTS {
                    return None;
                }
                push_vec(&mut imports, import.module.as_bytes());
                push_vec(&mut imports, import.field.as_bytes());
                imports.extend([3, 0x6f, 0]);
                constants += 1;
            }
            ModuleField::Data(d) => {
                let [DataVal::Integral(bytes)] = &d.data[..] else {
                    return None;
                };
                match &d.kind {
                    DataKind::Passive => data.push(1),
                    DataKind::Active {
                        offset,
                        memory: wast::token::Index::Num(0, _),
                    } => {
                        let [Instruction::i32_const(start)] = &offset.instrs[..] else {
                            return None;
                        };
                        m.data.push((usize::try_from(*start).ok()?, bytes.as_slice().into()));
                        data.push(0);
                        signed_constant(&mut data, 0x41, i64::from(*start));
                        data.push(11);
                    }
                    _ => return None,
                }
                push_vec(&mut data, bytes);
            }
            ModuleField::Import(_) => return None,
            _ => (),
        }
    }
    if functions != m.imports || constants != m.imported_globals {
        return None;
    }
    if functions + constants != 0 {
        m.set_section(2, imports);
    }
    if segments != 0 {
        m.set_section(11, data);
    }
    let size = plan.len();
    Some((
        plan,
        Report {
            input_bytes: size,
            output_bytes: size,
            ..Report::default()
        },
    ))
}

#[test]
fn rebinds_active_and_passive_data_and_import_names_in_place() {
    use super::resolved::Module;
    use crate::wasm_commands::{self, Code};
    #[chiburu_wasm_templates::lower]
    fn shell(field: &str, data: &Code) -> Code {
        format!(
            r#"(module
            (import "test" "read" (func $read (result i32)))
            (import "wasm:js/string-constants" {field} (global $text externref))
            (memory 1 1)
            (func (export "wit_call") (result i32) (call $read))
            {data})"#
        )
    }
    fn example(name: &str, text: &[u8]) -> Code {
        let mut data = Code::new();
        wasm_commands::data(&mut data, None, 128, text);
        wasm_commands::data(&mut data, Some("source"), 0, &text[..2]);
        shell(name, &data)
    }
    let arena = bumpalo::Bump::new();
    let generate = |input: Code| {
        let wast::Wat::Module(mut module) = wasm_commands::module(&arena, &input).unwrap().0 else {
            unreachable!()
        };
        ReleasePlan(Module::resolve(&mut module).unwrap().layout())
    };
    let original = generate(example("\"x\"", b"before"));
    let changed = example("\"a longer name\"", &[0xff; 140]);
    let expected = generate(changed.clone());
    let wat = wasm_commands::module(&arena, &changed).unwrap().0;
    let (linked, _) = relink(&original, &wat).unwrap();
    assert_eq!(linked.encode().unwrap(), expected.encode().unwrap());
    assert_eq!(linked.0.data, expected.0.data);
    assert_ne!(original.encode().unwrap(), linked.encode().unwrap());
}
