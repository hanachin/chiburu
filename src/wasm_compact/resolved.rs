//! Closed numeric module after name resolution. Instruction boundaries survive
//! edits. Canonical encodings are cached per body for structural equality,
//! exact size comparisons, and copying unchanged code into the final module.
use super::super::binary::{indexed, leb_size, push_leb, push_vec, write_locals};
use super::{read, Result};
use std::sync::Arc;
use wasm_encoder::{BlockType, Encode, Instruction as Op, MemArg};
use wasmparser::{Export, ExternalKind, FuncType, Parser, Payload, ValType};
use wast::{core as w, token::Index};

pub(super) type Instruction<'a> = Op<'a>;

pub(super) struct Body<'a> {
    pub ops: Vec<Instruction<'a>>,
    pub locals: Vec<u8>,
    pub bytes: Vec<u8>,
    offsets: Vec<usize>,
}

impl<'a> Body<'a> {
    pub fn new(locals: Vec<u8>, ops: Vec<Instruction<'a>>) -> Self {
        let mut bytes = Vec::with_capacity(ops.len() * 2 + 1);
        write_locals(&mut bytes, &locals);
        let mut offsets = Vec::with_capacity(ops.len() + 1);
        for op in &ops {
            offsets.push(bytes.len());
            op.encode(&mut bytes);
        }
        offsets.push(bytes.len());
        Self {
            ops,
            locals,
            bytes,
            offsets,
        }
    }
    pub fn declarations(&self) -> &[u8] {
        &self.bytes[..self.offsets[0]]
    }
    pub fn encoded(&self, range: std::ops::Range<usize>) -> &[u8] {
        &self.bytes[self.offsets[range.start]..self.offsets[range.end]]
    }
    pub fn from_binary(body: wasmparser::FunctionBody<'a>) -> Result<Self> {
        use wasm_encoder::reencode::{Reencode, RoundtripReencoder};
        let mut locals = Vec::new();
        for local in read(body.get_locals_reader())? {
            let (count, ty) = read(local)?;
            if matches!(ty, ValType::Ref(_)) || locals.len().saturating_add(count as usize) > 100_000 {
                return Err("unsupported local".into());
            }
            locals.extend(std::iter::repeat_n(super::families::type_byte(ty), count as usize));
        }
        let mut ops = vec![];
        for op in read(body.get_operators_reader())? {
            let op = read(op)?;
            let op = RoundtripReencoder.instruction(op).map_err(|e| e.to_string())?;
            ops.push(op);
        }
        Ok(Self::new(locals, ops))
    }
}

#[derive(Default, Clone)]
pub(super) struct Module<'a> {
    pub imports: usize,
    pub imported_globals: usize,
    pub imported_signatures: Vec<u32>,
    pub types: Vec<FuncType>,
    pub signatures: Vec<u32>,
    pub bodies: Vec<Arc<Body<'a>>>,
    pub globals: Vec<Vec<u8>>,
    pub exports: Vec<Export<'a>>,
    pub entry: usize,
    pub starts: Vec<Option<usize>>,
    pub limits: Option<(usize, usize)>,
    pub active: Vec<(usize, Arc<[u8]>)>,
    pub segments: Vec<(Option<usize>, std::ops::Range<usize>)>,
    pub sections: [Option<Arc<[u8]>>; 13],
}

fn vector_cost(n: usize) -> usize {
    leb_size(n) + n
}
impl<'a> Module<'a> {
    pub fn size(&self) -> usize {
        let mut size = 8;
        let mut add = |n: usize| size += 1 + vector_cost(n);
        for section in self.sections.iter().flatten() {
            add(section.len());
        }
        if !self.types.is_empty() {
            add(leb_size(self.types.len())
                + self
                    .types
                    .iter()
                    .map(|t| 1 + vector_cost(t.params().len()) + vector_cost(t.results().len())
                        + t.results().iter().filter(|&&ty| ty == ValType::Ref(wasmparser::RefType::EXTERN)).count())
                    .sum::<usize>());
        }
        if !self.signatures.is_empty() {
            add(leb_size(self.signatures.len())
                + self.signatures.iter().map(|&id| leb_size(id as usize)).sum::<usize>());
            add(leb_size(self.bodies.len())
                + self.bodies.iter().map(|b| vector_cost(b.bytes.len())).sum::<usize>());
        }
        let definitions = &self.globals[self.imported_globals..];
        if !definitions.is_empty() {
            add(leb_size(definitions.len()) + definitions.iter().map(Vec::len).sum::<usize>());
        }
        if !self.exports.is_empty() {
            add(leb_size(self.exports.len())
                + self
                    .exports
                    .iter()
                    .map(|e| vector_cost(e.name.len()) + 1 + leb_size(e.index as usize))
                    .sum::<usize>());
        }
        size
    }

    #[cfg(test)]
    pub fn encode(&self) -> Vec<u8> {
        self.layout().encode()
    }
    pub fn refresh(&mut self) -> Result<()> {
        self.imports = self.imported_signatures.len();
        self.entry = self
            .exports
            .iter()
            .find(|e| e.name == "wit_call" && e.kind == ExternalKind::Func)
            .ok_or("missing wit_call")?
            .index as usize;
        if self.entry < self.imports || self.entry >= self.imports + self.bodies.len() {
            return Err("no defined wit_call export".into());
        }
        Ok(())
    }
    pub fn parse(bytes: &'a [u8]) -> Result<Self> {
        let mut module = Self::default();
        for part in Parser::new(0).parse_all(bytes) {
            let part = read(part)?;
            if let Some((id, range)) = part.as_section() {
                if !matches!(id, 1 | 2 | 3 | 5 | 6 | 7 | 10 | 11 | 12) {
                    return Err(format!("unsupported generated Wasm section {id}"));
                }
                if matches!(id, 2 | 5 | 11 | 12) {
                    module.sections[id as usize] = Some(bytes[range.start as usize..range.end as usize].into());
                }
            }
            match part {
                Payload::TypeSection(reader) => {
                    for ty in reader.into_iter_err_on_gc_types() {
                        let ty = read(ty)?;
                        if ty
                            .params()
                            .iter()
                            .chain(ty.results())
                            .any(|ty| matches!(ty, ValType::Ref(_)))
                        {
                            return Err("reference in function signature".into());
                        }
                        module.types.push(ty);
                    }
                }
                Payload::ImportSection(reader) => {
                    for entry in reader.into_imports() {
                        let wasmparser::TypeRef::Func(ty) = read(entry)?.ty else {
                            return Err("non-function import".into());
                        };
                        module.imported_signatures.push(ty);
                        module.imports += 1;
                    }
                }
                Payload::FunctionSection(reader) => {
                    for signature in reader {
                        module.signatures.push(read(signature)?);
                    }
                }
                Payload::MemorySection(reader) if reader.count() == 1 => {
                    let t = read(reader.into_iter().next().unwrap())?;
                    if !t.memory64 && !t.shared && t.page_size_log2.is_none() {
                        module.limits = t.maximum.map(|max| (t.initial as usize, max as usize));
                    }
                }
                Payload::DataSection(reader) => {
                    let base = reader.range().start as usize;
                    let mut items = reader.into_iter();
                    loop {
                        let begin = items.original_position() as usize - base;
                        let Some(item) = items.next() else { break };
                        let d = read(item)?;
                        let end = match d.kind {
                            wasmparser::DataKind::Active {
                                memory_index: 0,
                                offset_expr,
                            } => init(offset_expr).map(|v| v + d.data.len()),
                            _ => None,
                        };
                        if let Some(end) = end {
                            module.active.push((end - d.data.len(), d.data.into()));
                        }
                        module
                            .segments
                            .push((end, begin..items.original_position() as usize - base));
                    }
                }
                Payload::GlobalSection(reader) => {
                    let mut reader = reader.into_iter();
                    loop {
                        let start = reader.original_position() as usize;
                        let Some(global) = reader.next() else { break };
                        let g = read(global)?;
                        module
                            .starts
                            .push(if g.ty.mutable && g.ty.content_type == ValType::I32 {
                                init(g.init_expr)
                            } else {
                                None
                            });
                        if matches!(g.ty.content_type, ValType::Ref(_)) {
                            return Err("reference global".into());
                        }
                        module
                            .globals
                            .push(bytes[start..reader.original_position() as usize].to_vec());
                    }
                }
                Payload::ExportSection(reader) => {
                    for export in reader {
                        let export = read(export)?;
                        if export.name == "wit_call" && export.kind == ExternalKind::Func {
                            module.entry = export.index as usize;
                        }
                        module.exports.push(export);
                    }
                }
                Payload::CodeSectionEntry(body) => module.bodies.push(Arc::new(Body::from_binary(body)?)),
                _ => (),
            }
        }
        module.refresh()?;
        Ok(module)
    }

    pub fn resolve(module: &mut w::Module<'a>) -> Result<Self> {
        module.resolve().map_err(|e| e.to_string())?;
        let w::ModuleKind::Text(fields) = &module.kind else {
            return Err("expected generated module".into());
        };
        let mut m = Self::default();
        let mut imports = vec![];
        let mut data = vec![];
        let mut segments = 0;
        let mut needs_count = false;
        for f in fields {
            match f {
                w::ModuleField::Type(t) => {
                    let w::InnerTypeKind::Func(t) = &t.def.kind else {
                        return Err("non-function type".into());
                    };
                    m.types.push(FuncType::new(
                        t.params.iter().map(|x| val(x.2)).collect::<Result<Vec<_>>>()?,
                        t.results.iter().copied().map(val).collect::<Result<Vec<_>>>()?,
                    ));
                }
                w::ModuleField::Import(i) => {
                    let w::ImportItems::Single { module, name, sig } = &i.items else {
                        return Err("group import".into());
                    };
                    push_vec(&mut imports, module.as_bytes());
                    push_vec(&mut imports, name.as_bytes());
                    match &sig.kind {
                        w::ItemKind::Func(t) => {
                            let ty = index(t.index.ok_or("missing import type")?)?;
                            m.imported_signatures.push(ty);
                            indexed(&mut imports, 0, ty as usize);
                        }
                        w::ItemKind::Global(t) if *module == late::STRING_CONSTANTS && !t.mutable && !t.shared
                            && t.ty == w::ValType::Ref(w::RefType::r#extern()) => {
                            imports.extend([3, 0x6f, 0]);
                            m.imported_globals += 1;
                            m.globals.push(vec![0x6f, 0]);
                            m.starts.push(None);
                        }
                        _ => return Err("unsupported generated import".into()),
                    }
                }
                w::ModuleField::Func(f) => {
                    let w::FuncKind::Inline { locals, expression } = &f.kind else {
                        return Err("inline import".into());
                    };
                    m.signatures.push(index(f.ty.index.ok_or("missing signature")?)?);
                    let body = lower_body(locals, expression)?;
                    needs_count |= body
                        .ops
                        .iter()
                        .any(|op| matches!(op, Op::DataDrop(_) | Op::MemoryInit { .. }));
                    m.bodies.push(Arc::new(body));
                }
                w::ModuleField::Global(g) => {
                    let w::GlobalKind::Inline(expr) = &g.kind else {
                        return Err("imported global".into());
                    };
                    let mut bytes = vec![super::families::type_byte(val(g.ty.ty)?), g.ty.mutable as u8];
                    for i in &expr.instrs {
                        instruction(i)?.encode(&mut bytes);
                    }
                    m.starts.push(if g.ty.mutable { initial(expr) } else { None });
                    bytes.push(11);
                    m.globals.push(bytes);
                }
                w::ModuleField::Export(e) => {
                    let kind = match e.kind {
                        w::ExportKind::Func => ExternalKind::Func,
                        w::ExportKind::Memory => ExternalKind::Memory,
                        w::ExportKind::Global => ExternalKind::Global,
                        _ => return Err("unsupported export".into()),
                    };
                    m.exports.push(Export {
                        name: e.name,
                        kind,
                        index: index(e.item)?,
                    });
                }
                w::ModuleField::Memory(mem) => {
                    let w::MemoryKind::Normal(t) = &mem.kind else {
                        return Err("imported memory".into());
                    };
                    if t.limits.is64 || t.shared || t.page_size_log2.is_some() || m.sections[5].is_some() {
                        return Err("unsupported memory".into());
                    }
                    let mut bytes = vec![1, t.limits.max.is_some() as u8];
                    push_leb(&mut bytes, t.limits.min as usize);
                    if let Some(n) = t.limits.max {
                        push_leb(&mut bytes, n as usize);
                    }
                    m.limits = t.limits.max.map(|max| (t.limits.min as usize, max as usize));
                    m.sections[5] = Some(bytes.into());
                }
                w::ModuleField::Data(d) => {
                    segments += 1;
                    let begin = data.len();
                    let end = match &d.kind {
                        w::DataKind::Active { offset, .. } => {
                            initial(offset).map(|v| v + d.data.iter().map(|v| v.len()).sum::<usize>())
                        }
                        _ => None,
                    };
                    match &d.kind {
                        w::DataKind::Passive => data.push(1),
                        w::DataKind::Active { memory, offset } => {
                            if index(*memory)? != 0 {
                                return Err("non-default memory".into());
                            }
                            data.push(0);
                            for i in &offset.instrs {
                                instruction(i)?.encode(&mut data);
                            }
                            data.push(11);
                        }
                    }
                    push_leb(&mut data, d.data.iter().map(|v| v.len()).sum());
                    for v in &d.data {
                        match v {
                            w::DataVal::String(s) => data.extend_from_slice(s),
                            w::DataVal::Integral(s) => data.extend(s),
                        }
                    }
                    if let Some(end) = end {
                        let n = d.data.iter().map(|v| v.len()).sum::<usize>();
                        m.active.push((end - n, data[data.len() - n..].into()));
                    }
                    m.segments.push((end, begin..data.len()));
                }
                _ => return Err("unexpected generated field".into()),
            }
        }
        for (_, range) in &mut m.segments {
            range.start += leb_size(segments);
            range.end += leb_size(segments);
        }
        for (id, n, payload) in [
            (2, m.imported_signatures.len() + m.imported_globals, imports),
            (11, segments, data),
            (12, segments, vec![]),
        ] {
            if (id == 12 && needs_count) || (id != 12 && n != 0) {
                let mut bytes = vec![];
                push_leb(&mut bytes, n);
                bytes.extend(payload);
                m.sections[id] = Some(bytes.into());
            }
        }
        m.refresh()?;
        Ok(m)
    }
}
fn val(t: w::ValType<'_>) -> Result<ValType> {
    Ok(match t {
        w::ValType::I32 => ValType::I32,
        w::ValType::I64 => ValType::I64,
        w::ValType::F32 => ValType::F32,
        w::ValType::F64 => ValType::F64,
        w::ValType::Ref(r) if r.heap == w::RefType::r#extern().heap => {
            ValType::Ref(if r.nullable { wasmparser::RefType::EXTERNREF } else { wasmparser::RefType::EXTERN })
        }
        _ => return Err("non-numeric type".into()),
    })
}
fn index(i: Index<'_>) -> Result<u32> {
    match i {
        Index::Num(n, _) => Ok(n),
        _ => Err("unresolved index".into()),
    }
}
fn block(t: &w::BlockType<'_>) -> Result<BlockType> {
    if let Some(id) = t.ty.index {
        return Ok(BlockType::FunctionType(index(id)?));
    }
    Ok(match t.ty.inline.as_ref().map(|f| &*f.results).unwrap_or_default() {
        [] => BlockType::Empty,
        [w::ValType::I32] => BlockType::Result(wasm_encoder::ValType::I32),
        [w::ValType::I64] => BlockType::Result(wasm_encoder::ValType::I64),
        _ => return Err("unsupported block".into()),
    })
}
fn memory(m: &w::MemArg<'_>) -> Result<MemArg> {
    let w::MemArgTarget::Memory(i) = m.target else {
        return Err("non-memory load".into());
    };
    Ok(MemArg {
        align: m.align.ilog2(),
        offset: m.offset,
        target: wasm_encoder::MemArgTarget::Memory(index(i)?),
        ordering: None,
    })
}
fn instruction(i: &w::Instruction<'_>) -> Result<Instruction<'static>> {
    use w::Instruction as I;
    Ok(match i {
        I::block(t) => Op::Block(block(t)?),
        I::loop_(t) => Op::Loop(block(t)?),
        I::if_(t) => Op::If(block(t)?),
        I::else_(_) => Op::Else,
        I::end(_) => Op::End,
        I::br_table(t) => Op::BrTable(
            t.labels.iter().copied().map(index).collect::<Result<Vec<_>>>()?.into(),
            index(t.default)?,
        ),
        I::select(t) if t.tys.is_none() => Op::Select,
        I::memory_copy(m) => Op::MemoryCopy {
            src_mem: index(m.src)?,
            dst_mem: index(m.dst)?,
        },
        I::memory_fill(m) => Op::MemoryFill(index(m.mem)?),
        I::memory_grow(m) => Op::MemoryGrow(index(m.mem)?),
        I::memory_size(m) => Op::MemorySize(index(m.mem)?),
        I::memory_init(m) => Op::MemoryInit {
            mem: index(m.mem)?,
            data_index: index(m.data)?,
        },
        I::i32_const(v) => Op::I32Const(*v),
        I::i64_const(v) => Op::I64Const(*v),
        I::br(n) => Op::Br(index(*n)?),
        I::br_if(n) => Op::BrIf(index(*n)?),
        I::return_ => Op::Return,
        I::drop => Op::Drop,
        I::unreachable => Op::Unreachable,
        I::call(n) => Op::Call(index(*n)?),
        I::return_call(n) => Op::ReturnCall(index(*n)?),
        I::global_get(n) => Op::GlobalGet(index(*n)?),
        I::global_set(n) => Op::GlobalSet(index(*n)?),
        I::local_get(n) => Op::LocalGet(index(*n)?),
        I::local_set(n) => Op::LocalSet(index(*n)?),
        I::local_tee(n) => Op::LocalTee(index(*n)?),
        I::data_drop(n) => Op::DataDrop(index(*n)?),
        I::i32_add => Op::I32Add,
        I::i32_and => Op::I32And,
        I::i32_div_s => Op::I32DivS,
        I::i32_div_u => Op::I32DivU,
        I::i32_eq => Op::I32Eq,
        I::i32_eqz => Op::I32Eqz,
        I::i32_ge_s => Op::I32GeS,
        I::i32_ge_u => Op::I32GeU,
        I::i32_gt_s => Op::I32GtS,
        I::i32_gt_u => Op::I32GtU,
        I::i32_le_u => Op::I32LeU,
        I::i32_load(m) => Op::I32Load(memory(m)?),
        I::i32_load16_s(m) => Op::I32Load16S(memory(m)?),
        I::i32_load16_u(m) => Op::I32Load16U(memory(m)?),
        I::i32_load8_u(m) => Op::I32Load8U(memory(m)?),
        I::i32_lt_s => Op::I32LtS,
        I::i32_lt_u => Op::I32LtU,
        I::i32_mul => Op::I32Mul,
        I::i32_ne => Op::I32Ne,
        I::i32_or => Op::I32Or,
        I::i32_rem_u => Op::I32RemU,
        I::i32_rotr => Op::I32Rotr,
        I::i32_shl => Op::I32Shl,
        I::i32_shr_s => Op::I32ShrS,
        I::i32_shr_u => Op::I32ShrU,
        I::i32_store(m) => Op::I32Store(memory(m)?),
        I::i32_store16(m) => Op::I32Store16(memory(m)?),
        I::i32_store8(m) => Op::I32Store8(memory(m)?),
        I::i32_sub => Op::I32Sub,
        I::i32_wrap_i64 => Op::I32WrapI64,
        I::i32_xor => Op::I32Xor,
        I::i64_add => Op::I64Add,
        I::i64_and => Op::I64And,
        I::i64_ctz => Op::I64Ctz,
        I::i64_popcnt => Op::I64Popcnt,
        I::i64_div_s => Op::I64DivS,
        I::i64_div_u => Op::I64DivU,
        I::i64_eq => Op::I64Eq,
        I::i64_eqz => Op::I64Eqz,
        I::i64_extend_i32_s => Op::I64ExtendI32S,
        I::i64_extend_i32_u => Op::I64ExtendI32U,
        I::i64_ge_s => Op::I64GeS,
        I::i64_ge_u => Op::I64GeU,
        I::i64_gt_s => Op::I64GtS,
        I::i64_gt_u => Op::I64GtU,
        I::i64_le_s => Op::I64LeS,
        I::i64_le_u => Op::I64LeU,
        I::i64_load(m) => Op::I64Load(memory(m)?),
        I::i64_load32_s(m) => Op::I64Load32S(memory(m)?),
        I::i64_load32_u(m) => Op::I64Load32U(memory(m)?),
        I::i64_load8_s(m) => Op::I64Load8S(memory(m)?),
        I::i64_load8_u(m) => Op::I64Load8U(memory(m)?),
        I::i64_lt_s => Op::I64LtS,
        I::i64_lt_u => Op::I64LtU,
        I::i64_mul => Op::I64Mul,
        I::i64_ne => Op::I64Ne,
        I::i64_or => Op::I64Or,
        I::i64_rem_s => Op::I64RemS,
        I::i64_rem_u => Op::I64RemU,
        I::i64_shl => Op::I64Shl,
        I::i64_shr_s => Op::I64ShrS,
        I::i64_shr_u => Op::I64ShrU,
        I::i64_store(m) => Op::I64Store(memory(m)?),
        I::i64_store32(m) => Op::I64Store32(memory(m)?),
        I::i64_store8(m) => Op::I64Store8(memory(m)?),
        I::i64_sub => Op::I64Sub,
        I::i64_xor => Op::I64Xor,
        other => return Err(format!("unsupported generated instruction {other:?}")),
    })
}

fn initial(expr: &w::Expression<'_>) -> Option<usize> {
    match *expr.instrs {
        [w::Instruction::i32_const(v)] => v.try_into().ok(),
        _ => None,
    }
}
pub(super) fn lower_body(locals: &[w::Local<'_>], expression: &w::Expression<'_>) -> Result<Body<'static>> {
    let locals = locals
        .iter()
        .map(|l| val(l.ty).map(super::families::type_byte))
        .collect::<Result<_>>()?;
    let mut ops = Vec::with_capacity(expression.instrs.len() + 1);
    for i in &expression.instrs {
        ops.push(instruction(i)?);
    }
    ops.push(Op::End);
    Ok(Body::new(locals, ops))
}
fn init(expr: wasmparser::ConstExpr<'_>) -> Option<usize> {
    let mut ops = expr.get_operators_reader();
    let wasmparser::Operator::I32Const { value } = ops.read().ok()? else {
        return None;
    };
    if value < 0 || !matches!(ops.read().ok()?, wasmparser::Operator::End) || !ops.eof() {
        return None;
    }
    Some(value as usize)
}

use super::super::binary as late;
impl Body<'_> {
    /// Preserve resolved operands when switching from direct-call analysis to
    /// control-flow and layout analysis. Offsets are relative to this body.
    pub fn layout(&self, params: &[u8]) -> late::Body<'static> {
        let ops = (0..self.ops.len()).map(|i| self.node(i)).collect();
        let mut locals = params.to_vec();
        locals.extend(&self.locals);
        late::Body {
            bytes: self.bytes.clone().into(),
            locals,
            ops,
            arity: params.len(),
        }
    }
    pub fn node(&self, i: usize) -> late::Op {
        let op = &self.ops[i];
        let range = self.offsets[i]..self.offsets[i + 1];
        let code = self.bytes[range.start];
        let mut targets = Vec::new();
        let arg = match op {
            Op::Block(t) | Op::Loop(t) | Op::If(t) => match t {
                BlockType::Empty => -64,
                BlockType::FunctionType(id) => *id as i64,
                BlockType::Result(ty) => match ty {
                    wasm_encoder::ValType::I32 => -1,
                    wasm_encoder::ValType::I64 => -2,
                    wasm_encoder::ValType::F32 => -3,
                    wasm_encoder::ValType::F64 => -4,
                    wasm_encoder::ValType::V128 => -5,
                    wasm_encoder::ValType::Ref(_) => unreachable!("numeric blocks only"),
                },
            },
            Op::Br(t) | Op::BrIf(t) => {
                targets.push(*t as usize);
                0
            }
            Op::BrTable(ts, d) => {
                targets.extend(ts.iter().chain([d]).map(|&v| v as usize));
                0
            }
            Op::Call(t)
            | Op::GlobalGet(t)
            | Op::GlobalSet(t)
            | Op::LocalGet(t)
            | Op::LocalSet(t)
            | Op::LocalTee(t) => *t as i64,
            Op::I32Const(v) => i64::from(*v),
            Op::I64Const(v) => *v,
            // The late layout consumes the static address offset directly,
            // both here and when reading an optimizer's memarg in binary.rs.
            Op::I32Load(m)
            | Op::I64Load(m)
            | Op::F32Load(m)
            | Op::F64Load(m)
            | Op::I32Load8S(m)
            | Op::I32Load8U(m)
            | Op::I32Load16S(m)
            | Op::I32Load16U(m)
            | Op::I64Load8S(m)
            | Op::I64Load8U(m)
            | Op::I64Load16S(m)
            | Op::I64Load16U(m)
            | Op::I64Load32S(m)
            | Op::I64Load32U(m)
            | Op::I32Store(m)
            | Op::I64Store(m)
            | Op::F32Store(m)
            | Op::F64Store(m)
            | Op::I32Store8(m)
            | Op::I32Store16(m)
            | Op::I64Store8(m)
            | Op::I64Store16(m)
            | Op::I64Store32(m) => m.offset as i64,
            Op::MemoryInit { .. } => 8,
            Op::DataDrop(_) => 9,
            Op::MemoryCopy { .. } => 10,
            Op::MemoryFill(_) => 11,
            _ => 0,
        };
        late::Op {
            code,
            arg,
            targets,
            range,
        }
    }
}
impl Module<'_> {
    pub fn layout(&self) -> late::Module<'static> {
        self.layout_after(None)
    }

    pub fn layout_after(&self, previous: Option<&late::Module<'static>>) -> late::Module<'static> {
        let byte = super::families::type_byte;
        let types = self
            .types
            .iter()
            .map(|ty| {
                (
                    ty.params().iter().copied().map(byte).collect(),
                    ty.results().iter().copied().map(byte).collect(),
                )
            })
            .collect();
        let mut m = late::Module::generated(
            types,
            self.imported_signatures.iter().copied(),
            self.signatures.iter().map(|&id| id as usize),
        );
        for (i, section) in self.sections.iter().enumerate() {
            if let Some(bytes) = section {
                m.set_section(i as u8, bytes.to_vec());
            }
        }
        m.imported_globals = self.imported_globals;
        m.initializers = self.globals.clone();
        if !m.initializers.is_empty() {
            m.update_globals();
        }
        for e in &self.exports {
            let kind = match e.kind {
                ExternalKind::Func => 0,
                ExternalKind::Global => 3,
                ExternalKind::Memory => 2,
                _ => unreachable!(),
            };
            m.export_items.push((e.name.into(), kind, e.index as usize));
        }
        m.update_exports();
        m.fixed_data_layout = self.sections[12].is_some() || self.segments.iter().any(|(end, _)| end.is_none());
        m.data = self.active.clone();
        m.memory_minimum = self.limits.map(|t| t.0);
        // Index by canonical bytes after name resolution, so an index
        // shift misses only for bodies that refer to a shifted operand.
        // Parameter types are not present in the code section.
        let mut known = std::collections::HashMap::new();
        if let Some(old) = previous {
            for b in &old.bodies {
                known.insert((b.bytes.as_ref(), &b.locals[..b.arity]), b);
            }
        }
        let mut reused = 0;
        for (i, body) in self.bodies.iter().enumerate() {
            let params = &m.signature(m.imports + i).0;
            let next = if let Some(b) = known.get(&(body.bytes.as_slice(), params.as_slice())) {
                reused += 1;
                Arc::clone(b)
            } else {
                body.layout(params).into()
            };
            m.bodies.push(next);
        }
        if previous.is_some() && std::env::var_os("CHIBURU_EDIT_TRACE").is_some() {
            eprintln!("edit wasm layouts {reused}/{}", self.bodies.len());
        }
        debug_assert_eq!(m.size(), self.size());
        m
    }
}

#[test]
fn memory_offsets_survive_direct_and_binary_layout() {
    let arg = MemArg {
        offset: 257,
        align: 0,
        target: wasm_encoder::MemArgTarget::Memory(0),
        ordering: None,
    };
    let body = Body::new(vec![], vec![Op::I32Load(arg), Op::I64Store16(arg), Op::End]);
    let direct = body.layout(&[]);
    let parsed = late::instructions(&body.bytes, body.declarations().len()).unwrap();
    for ops in [&direct.ops, &parsed] {
        assert_eq!((ops[0].arg, ops[1].arg), (257, 257));
    }
}
