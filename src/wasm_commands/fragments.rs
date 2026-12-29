//! Reuse closed function templates before assigning addresses or indices.
//! Only the initial image borrows the long-lived symbol arena. A miss on
//! an edit belongs to that edit and cannot grow the arena over time.
use super::*;
use std::{cell::RefCell, collections::HashMap};

// An equality witness, never decoded or executed. Lengths delimit the
// functions and variable operands. Store the exact values: a hash match
// alone cannot justify reusing generated code.
#[derive(Default, PartialEq, Eq)]
pub(crate) struct Keys(Vec<u8>);

pub(crate) struct Recorded<'a> {
    source: &'a Code,
    key: &'a [u8],
}

impl Keys {
    pub fn record<'a>(&'a mut self, cache: bool, code: &'a Code) -> Recorded<'a> {
        let out = &mut self.0;
        let start = out.len();
        out.push(cache as u8);
        out.extend(code.parts.len().to_le_bytes());
        fn bytes(out: &mut Vec<u8>, data: &[u8]) {
            out.extend(data.len().to_le_bytes());
            out.extend_from_slice(data);
        }
        for part in &code.parts {
            match part {
                Part::I32(n) => {
                    out.push(0);
                    out.extend(n.to_le_bytes());
                }
                Part::I64(n) => {
                    out.push(1);
                    out.extend(n.to_le_bytes());
                }
                Part::LocalGet(name) => {
                    out.push(2);
                    bytes(out, name.as_bytes());
                }
                Part::GlobalGet(name) => {
                    out.push(3);
                    bytes(out, name.as_bytes());
                }
                Part::Frame(n) => {
                    out.push(4);
                    out.extend(n.to_le_bytes());
                }
                Part::Table(n) => {
                    out.push(5);
                    out.extend(n.to_le_bytes());
                }
                Part::Open(op) => out.extend([6, *op as u8]),
                Part::End => out.push(7),
                Part::Word(name) => {
                    out.push(8);
                    bytes(out, name.as_bytes());
                }
                Part::Number(n) => {
                    out.push(9);
                    out.extend(n.to_le_bytes());
                }
                Part::Data(data) => {
                    out.extend([10, data.0.is_some() as u8]);
                    if let Some(name) = &data.0 {
                        bytes(out, name.as_bytes());
                    }
                    out.extend(data.1.to_le_bytes());
                    bytes(out, &data.2);
                }
                Part::Functions => out.push(11),
                Part::Arg(n) => {
                    out.push(12);
                    out.extend(n.to_le_bytes());
                }
                Part::Join => out.push(13),
                Part::Hook(name) => {
                    out.push(14);
                    bytes(out, name.as_bytes());
                }
            }
        }
        Recorded {
            source: code,
            key: &out[start..],
        }
    }
}

struct Fragment<'a> {
    key: Box<[u8]>,
    function: Func<'a>,
    sites: Sites,
    relocations: Vec<(usize, usize, Part)>,
}

#[derive(Default)]
pub(crate) struct Fragments<'a> {
    entries: RefCell<HashMap<&'a str, Fragment<'a>>>,
}

impl<'s> Fragments<'s> {
    pub fn append<'a>(
        &'a self,
        permanent: &'s Bump,
        recording: bool,
        arena: &'a Bump,
        into: &mut Builder<'a>,
        Recorded { source, key }: Recorded<'_>,
        offset: &mut usize,
    ) -> R<bool> {
        let [Part::Open(Op::Func), Part::Word(name), ..] = &*source.parts else {
            into.append(arena, source, offset)?;
            return Ok(false);
        };
        // A large body tends to change with every shifted operand. Do not
        // retain a second AST for it. Its key still participates in whole
        // module equality and its resolved body can still be shared.
        if source.parts.len() > 64 {
            into.append(arena, source, offset)?;
            return Ok(false);
        }
        let name = name.strip_prefix('$').unwrap_or_default();
        if let Some(fragment) = self.entries.borrow().get(name).filter(|f| &*f.key == key) {
            fragment.instantiate(into, offset, source.parts.len());
            return Ok(true);
        }
        if recording {
            let mut built = Builder::default();
            let mut length = 0;
            built.append(permanent, source, &mut length)?;
            if built.fields.len() == 1
                && built.pending.is_empty()
                && built.insertion.is_none()
                && built.instructions.is_empty()
                && length == source.parts.len()
            {
                if let Some(ModuleField::Func(function)) = built.fields.pop() {
                    if let (Some(id), FuncKind::Inline { .. }) = (function.id, &function.kind) {
                        let fragment = Fragment {
                            sites: built.records.remove(&function.span.offset()).unwrap(),
                            key: key.into(),
                            function,
                            relocations: built.relocations,
                        };
                        fragment.instantiate(into, offset, source.parts.len());
                        self.entries.borrow_mut().insert(id.name(), fragment);
                        return Ok(false);
                    }
                }
            }
        }
        into.append(arena, source, offset)?;
        Ok(false)
    }
}

impl<'s> Fragment<'s> {
    fn instantiate<'a>(&self, into: &mut Builder<'a>, offset: &mut usize, length: usize)
    where
        's: 'a,
    {
        let f = &self.function;
        let FuncKind::Inline { locals, expression } = &f.kind else {
            unreachable!()
        };
        // Site records and pruning use the closing span as the function key.
        // Instruction offsets and relocation positions are function-relative.
        let span = Span::from_offset(*offset + f.span.offset());
        *offset += length;
        let field = into.fields.len();
        into.relocations.extend(
            self.relocations
                .iter()
                .map(|(_, pos, part)| (field, *pos, part.clone())),
        );
        into.records.insert(span.offset(), self.sites.clone());
        into.fields.push(ModuleField::Func(Func {
            span,
            id: f.id,
            name: f.name,
            exports: InlineExport {
                names: f.exports.names.clone(),
            },
            ty: f.ty.clone(),
            kind: FuncKind::Inline {
                locals: locals.clone(),
                expression: expression_of(expression.instrs.to_vec()),
            },
        }));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[chiburu_wasm_templates::lower]
    fn body(n: i32) -> Code {
        format!("(func $f (result i32) (i32.add (i32.const {n}) (global.get $g)))")
    }

    #[test]
    fn exact_keys_distinguish_operands_and_function_boundaries() {
        let key = |cache, parts| {
            let mut result = Keys::default();
            result.record(cache, &Code { parts });
            result
        };
        assert!(key(true, vec![Part::Frame(1)]) != key(false, vec![Part::Frame(1)]));
        assert!(key(false, vec![Part::Frame(1)]) != key(false, vec![Part::Table(1)]));
        assert!(key(false, vec![Part::I64(-1)]) != key(false, vec![Part::Number(-1)]));
        assert!(
            key(false, vec![Part::word("ab"), Part::word("c")])
                != key(false, vec![Part::word("a"), Part::word("bc")])
        );
        let mut split = key(false, vec![Part::word("a")]);
        split.record(
            false,
            &Code {
                parts: vec![Part::word("b")],
            },
        );
        assert!(split != key(false, vec![Part::word("a"), Part::word("b")]));
    }

    #[test]
    fn a_shifted_fragment_has_its_own_sites_and_rechecks_operands() {
        let permanent = Bump::new();
        let fragments = Fragments::default();
        let mut initial = Builder::default();
        let arena = Bump::new();
        let hit = fragments
            .append(
                &permanent,
                true,
                &arena,
                &mut initial,
                Keys::default().record(false, &body(42)),
                &mut 0,
            )
            .unwrap();
        assert!(!hit);
        let next = Bump::new();
        let mut builder = Builder::default();
        let mut offset = 71;
        let hit = fragments
            .append(
                &permanent,
                false,
                &next,
                &mut builder,
                Keys::default().record(false, &body(42)),
                &mut offset,
            )
            .unwrap();
        assert!(hit);
        assert_eq!(offset, 71 + body(42).parts.len());
        assert_eq!(builder.records[&(offset - 1)].references, vec![1]);
        let hit = fragments
            .append(
                &permanent,
                false,
                &next,
                &mut builder,
                Keys::default().record(false, &body(43)),
                &mut offset,
            )
            .unwrap();
        assert!(!hit);
        let ModuleField::Func(f) = &builder.fields[1] else {
            panic!()
        };
        let FuncKind::Inline { expression, .. } = &f.kind else {
            panic!()
        };
        assert!(matches!(expression.instrs[0], I::i32_const(43)));
        assert_eq!(builder.records.len(), 2);
    }
}
