//! Layout and construction of the guest's Ruby execution state. It can be
//! allocated and populated without a Rack request or host service binding.
//! The byte arena and reference fields must always belong to the same root.
use super::*;

pub(super) const ARENA: u32 = 0;

pub(super) struct RubyState {
    index: u32,
    pub(super) array: u32,
    pub(super) text: Option<text::Text>,
    pub(super) fields: Vec<Option<u32>>,
}

impl RubyState {
    pub(super) fn declare(types: &mut TypeSection, m: &Module<'_>, uses_text: bool) -> Result<Self> {
        let array = types.len();
        types.ty().array(&StorageType::I8, true);
        let mut layout = vec![field(reference(array), true)];
        let text = uses_text.then(|| text::Text::declare(types, &mut layout));
        let mut fields = Vec::new();
        for init in &m.initializers {
            if init[1] == 0 {
                fields.push(None);
                continue;
            }
            if init[0] != 0x7f {
                return Err("unexpected mutable Ruby state global".into());
            }
            fields.push(Some(layout.len() as u32));
            layout.push(field(I32, true));
        }
        let index = types.len();
        types.ty().struct_(layout);
        Ok(Self { index, array, text, fields })
    }

    pub(super) fn reference(&self) -> ValType {
        reference(self.index)
    }

    pub(super) fn get(&self, index: u32) -> I<'static> {
        I::StructGet { struct_type_index: self.index, field_index: index }
    }
    pub(super) fn set(&self, index: u32) -> I<'static> {
        I::StructSet { struct_type_index: self.index, field_index: index }
    }

    pub(super) fn constructor(
        &self,
        m: &Module<'_>,
        initial: i32,
        passive: &mut Vec<bool>,
    ) -> Result<(Function, DataSection)> {
        let mut f = Function::new([(1, reference(self.array))]);
        emit(&mut f, &[I::I32Const(initial), I::ArrayNewDefault(self.array), I::LocalSet(0)]);
        let mut data = DataSection::new();
        if let Some(section) = m.section(11) {
            for item in read(DataSectionReader::new(BinaryReader::new(section, 0)))? {
                let item = read(item)?;
                passive.push(matches!(item.kind, DataKind::Passive));
                if let DataKind::Active { memory_index, offset_expr } = item.kind {
                    let mut ops = offset_expr.get_operators_reader();
                    let Operator::I32Const { value } = read(ops.read())? else {
                        return Err("nonconstant Ruby state initializer".into());
                    };
                    if memory_index != 0
                        || !matches!(read(ops.read())?, Operator::End)
                        || !ops.eof()
                        || (value as u32 as usize + item.data.len()) > initial as usize
                    {
                        return Err("invalid Ruby state data initializer".into());
                    }
                    emit(
                        &mut f,
                        &[
                            I::LocalGet(0),
                            I::I32Const(value),
                            I::I32Const(0),
                            I::I32Const(item.data.len() as i32),
                            I::ArrayInitData { array_type_index: self.array, array_data_index: data.len() },
                        ],
                    );
                }
                data.passive(item.data.iter().copied());
            }
        }
        f.instruction(&I::LocalGet(0));
        if let Some(text) = self.text {
            text.init(&mut f, initial);
        }
        for init in &m.initializers {
            if init[1] == 1 {
                f.raw(init[2..init.len() - 1].iter().copied());
            }
        }
        f.instruction(&I::StructNew(self.index));
        Ok((f, data))
    }
}
