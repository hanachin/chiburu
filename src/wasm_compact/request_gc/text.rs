//! Reference fields for objects whose numeric part is in the packed arena.
//! Address the field by the exact owner offset (wire fields can be unaligned).
//! Lazy pages avoid a 64 Mi-entry array. Neither the bytes nor JS contain a
//! slot number. Copying a byte span cannot manufacture a reference.
use super::*;

const BITS: i32 = 8;
const COUNT: i32 = 1 << BITS;

fn nullable(index: u32) -> ValType {
    ValType::Ref(RefType { nullable: true, heap_type: HeapType::Concrete(index) })
}

#[derive(Clone, Copy)]
pub(super) struct Text {
    field: u32,
    value: u32,
    leaf: u32,
    root: u32,
}

impl Text {
    pub(super) fn declare(types: &mut TypeSection, layout: &mut Vec<FieldType>) -> Self {
        let value = types.len();
        types.ty().struct_([field(ValType::EXTERNREF, false), field(I32, false), field(I32, false)]);
        let mut array = |element| {
            let id = types.len();
            types.ty().array(&StorageType::Val(nullable(element)), true);
            id
        };
        let leaf = array(value);
        let root = array(leaf);
        let field_index = layout.len() as u32;
        layout.push(field(reference(root), true));
        Self { field: field_index, value, leaf, root }
    }

    pub(super) fn init(self, f: &mut Function, initial: i32) {
        emit(f, &[I::I32Const(initial >> BITS), I::ArrayNewDefault(self.root)]);
    }

    // One nullable leaf per COUNT arena bytes. Resize the shallow index
    // together with the arena, retaining all previously attached fields.
    pub(super) fn grow(self, lower: &mut Lower) -> u32 {
        let mut f = Function::new([(1, reference(self.root))]);
        emit(
            &mut f,
            &[
                I::LocalGet(0),
                I::I32Const(PAGE_SHIFT - BITS),
                I::I32Shl,
                I::ArrayNewDefault(self.root),
                I::LocalTee(2),
                I::I32Const(0),
                I::LocalGet(1),
                lower.state.get(self.field),
                I::I32Const(0),
                I::LocalGet(1),
                lower.state.get(self.field),
                I::ArrayLen,
                I::ArrayCopy { array_type_index_dst: self.root, array_type_index_src: self.root },
                I::LocalGet(1),
                I::LocalGet(2),
                lower.state.set(self.field),
            ],
        );
        lower.helper(&[I32, lower.state.reference()], &[], f)
    }

    // Only writes may allocate leaves. A missing field is distinct
    // from an empty string. The root bounds check also covers the arena.
    fn locate(self, lower: &mut Lower, create: bool) -> u32 {
        let mut f = Function::new([(1, nullable(self.leaf))]);
        emit(
            &mut f,
            &[
                I::LocalGet(1),
                lower.state.get(self.field),
                I::LocalGet(0),
                I::I32Const(BITS),
                I::I32ShrU,
                I::ArrayGet(self.root),
                I::LocalTee(2),
                I::RefIsNull,
                I::If(BlockType::Empty),
            ],
        );
        if create {
            emit(
                &mut f,
                &[
                    I::LocalGet(1),
                    lower.state.get(self.field),
                    I::LocalGet(0),
                    I::I32Const(BITS),
                    I::I32ShrU,
                    I::I32Const(COUNT),
                    I::ArrayNewDefault(self.leaf),
                    I::LocalTee(2),
                    I::ArraySet(self.root),
                ],
            );
        } else {
            emit(&mut f, &[I::RefNull(HeapType::Concrete(self.value)), I::Return]);
        }
        emit(&mut f, &[I::End, I::LocalGet(2), I::LocalGet(0), I::I32Const(COUNT - 1), I::I32And]);
        let state = lower.state.reference();
        if create {
            lower.helper(&[I32, state], &[nullable(self.leaf), I32], f)
        } else {
            f.instruction(&I::ArrayGet(self.leaf));
            lower.helper(&[I32, state], &[nullable(self.value)], f)
        }
    }

    pub(super) fn helpers(self, lower: &mut Lower) -> [(&'static str, u32); 5] {
        let state = lower.state.reference();
        let read = self.locate(lower, false);
        let write = self.locate(lower, true);
        let mut put = Function::new([]);
        emit(
            &mut put,
            &[
                I::LocalGet(0),
                I::LocalGet(4),
                I::Call(write),
                I::LocalGet(1),
                I::LocalGet(2),
                I::LocalGet(3),
                I::StructNew(self.value),
                I::ArraySet(self.leaf),
            ],
        );
        let put = lower.helper(&[I32, ValType::EXTERNREF, I32, I32, state], &[], put);
        let mut get = Function::new([]);
        emit(
            &mut get,
            &[
                I::LocalGet(0),
                I::LocalGet(1),
                I::Call(read),
                I::StructGet { struct_type_index: self.value, field_index: 0 },
            ],
        );
        let get = lower.helper(&[I32, state], &[ValType::EXTERNREF], get);
        let mut size = Function::new([(1, nullable(self.value))]);
        emit(
            &mut size,
            &[
                I::LocalGet(0),
                I::LocalGet(1),
                I::Call(read),
                I::LocalTee(2),
                I::RefIsNull,
                I::If(BlockType::Empty),
                I::I32Const(-1),
                I::Return,
                I::End,
                I::LocalGet(2),
                I::StructGet { struct_type_index: self.value, field_index: 1 },
            ],
        );
        let size = lower.helper(&[I32, state], &[I32], size);
        lower.exports.export("set_text", ExportKind::Func, put);
        lower.exports.export("get_text", ExportKind::Func, get);
        // Aliases share the immutable value and its proofs. Replacing
        // either Ruby header updates only its own leaf.
        let mut copy = Function::new([]);
        emit(
            &mut copy,
            &[
                I::LocalGet(0),
                I::LocalGet(2),
                I::Call(write),
                I::LocalGet(1),
                I::LocalGet(2),
                I::Call(read),
                I::RefAsNonNull,
                I::ArraySet(self.leaf),
            ],
        );
        let copy = lower.helper(&[I32, I32, state], &[], copy);
        let mut count = Function::new([]);
        emit(
            &mut count,
            &[
                I::LocalGet(0),
                I::LocalGet(1),
                I::Call(read),
                I::StructGet { struct_type_index: self.value, field_index: 2 },
            ],
        );
        let count = lower.helper(&[I32, state], &[I32], count);
        [("put", put), ("get", get), ("width", size), ("copy", copy), ("characters", count)]
    }
}
