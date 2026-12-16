//! Pieces of the numeric AST used for edits and new functions. Offsets
//! belong to the piece until it is spliced into its destination. The byte
//! cache provides an exact layout key, including NaN payloads and memargs.
use super::binary::{self, push_leb, Body, Op};

#[derive(Clone, Default)]
pub(super) struct Sequence {
    pub bytes: Vec<u8>,
    pub ops: Vec<Op>,
    pub locals: Option<Vec<u8>>,
}
impl PartialEq for Sequence {
    fn eq(&self, rhs: &Self) -> bool {
        self.bytes == rhs.bytes
    }
}
impl Eq for Sequence {}
impl std::hash::Hash for Sequence {
    fn hash<H: std::hash::Hasher>(&self, h: &mut H) {
        self.bytes.hash(h);
    }
}
impl Sequence {
    pub fn len(&self) -> usize {
        self.bytes.len()
    }
    pub fn declarations(types: &[u8]) -> Self {
        let mut s = Self {
            locals: Some(types.to_vec()),
            ..Self::default()
        };
        binary::write_locals(&mut s.bytes, types);
        s
    }
    /// Keep outlined slots separate until local coalescing. Grouping them
    /// here changes the size decisions of the intervening release passes.
    pub fn outlined(types: Vec<u8>) -> Self {
        let mut bytes = Vec::new();
        push_leb(&mut bytes, types.len());
        for &ty in &types {
            bytes.extend([1, ty]);
        }
        Self { bytes, ops: Vec::new(), locals: Some(types) }
    }
    pub fn body(self, params: &[u8]) -> Body<'static> {
        let mut locals = params.to_vec();
        locals.extend(self.locals.expect("body must declare its locals"));
        Body {
            arity: params.len(),
            locals,
            bytes: self.bytes.into(),
            ops: self.ops,
        }
    }
    pub fn copy(&mut self, op: &Op, bytes: &[u8]) {
        let start = self.len();
        self.bytes.extend_from_slice(bytes);
        self.ops.push(Op {
            code: op.code,
            arg: op.arg,
            targets: op.targets.clone(),
            range: start..self.len(),
        });
    }
    pub fn push(&mut self, code: u8) {
        debug_assert!(matches!(code, 0 | 1 | 5 | 11 | 15 | 26 | 27 | 0x45..=0xc4));
        self.emit(code, 0, vec![], |bytes| bytes.push(code));
    }
    pub fn branch(&mut self, code: u8, targets: &[usize]) {
        self.emit(code, 0, targets.to_vec(), |bytes| {
            bytes.push(code);
            if code == 0x0e {
                push_leb(bytes, targets.len() - 1);
            }
            for &id in targets {
                push_leb(bytes, id);
            }
        });
    }
    pub fn memory(&mut self, code: u8, alignment: u8, offset: usize) {
        self.emit(code, offset as i64, vec![], |bytes| {
            bytes.extend([code, alignment]);
            push_leb(bytes, offset);
        });
    }
    pub fn bulk(&mut self, subcode: u8) {
        self.emit(0xfc, subcode.into(), vec![], |bytes| {
            bytes.extend([0xfc, subcode, 0]);
            if matches!(subcode, 8 | 10) {
                bytes.push(0);
            }
        });
    }
    pub fn float_zero(&mut self, code: u8) {
        self.emit(code, 0, vec![], |bytes| {
            bytes.push(code);
            bytes.resize(bytes.len() + if code == 0x43 { 4 } else { 8 }, 0);
        });
    }
    fn emit(&mut self, code: u8, arg: i64, targets: Vec<usize>, encode: impl FnOnce(&mut Vec<u8>)) {
        let start = self.len();
        encode(&mut self.bytes);
        self.ops.push(Op {
            code,
            arg,
            targets,
            range: start..self.len(),
        });
    }
}
pub(super) fn indexed(out: &mut Sequence, code: u8, index: usize) {
    if matches!(code, 0x0c | 0x0d) {
        out.branch(code, &[index]);
        return;
    }
    out.emit(code, index as i64, vec![], |bytes| {
        binary::indexed(bytes, code, index);
        if code == 0x11 {
            bytes.push(0);
        }
    });
}
pub(super) fn signed_constant(out: &mut Sequence, code: u8, value: i64) {
    out.emit(code, value, vec![], |bytes| binary::signed_constant(bytes, code, value));
}
