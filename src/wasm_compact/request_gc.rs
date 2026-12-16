//! Final lowering of a sealed static application to a reentrant core Wasm module.
//! All request state is reachable from an explicit struct parameter. The byte
//! offsets in Ruby objects address only that struct's packed GC array. No
//! WebAssembly.Memory, mutable global, data.drop, or host string handle survives.
mod text;
use super::binary::{Body, Module, Result};
use std::collections::{BTreeMap, VecDeque};
use wasm_encoder::{
    BlockType, CodeSection, DataCountSection, DataSection, EntityType, ExportKind, ExportSection, FieldType,
    Function, FunctionSection, HeapType, ImportSection, Instruction as I, RawSection, RefType, StorageType,
    TypeSection,
    ValType::{self, I32, I64},
};
use wasmparser::{BinaryReader, DataKind, DataSectionReader, Operator};

const VIEW: [&str; 4] = ["getInt32", "getUint8", "setInt32", "setUint8"];
const FIELD: &str = "chiburu:field/v1";
const BUILTIN: &str = "wasm:js-string";

struct Incoming<'a> {
    functions: Vec<(&'a str, &'a str)>,
    constants: Vec<&'a str>,
}

fn imports_of<'a>(m: &'a Module<'_>) -> Result<Incoming<'a>> {
    let mut constants = Vec::new();
    let mut funcs = Vec::new();
    if let Some(section) = m.section(2) {
        let mut reader = BinaryReader::new(section, 0);
        for _ in 0..read(reader.read_var_u32())? {
            let module = read(reader.read_string())?;
            let name = read(reader.read_string())?;
            match read(reader.read_u8())? {
                0 => {
                    read(reader.read_var_u32())?;
                    funcs.push((module, name));
                }
                3 if module == "wasm:js/string-constants"
                    && read(reader.read_u8())? == 0x6f
                    && read(reader.read_u8())? == 0 =>
                {
                    constants.push(name);
                }
                _ => return Err("invalid request import".into()),
            }
        }
    }
    Ok(Incoming { functions: funcs, constants })
}

const HOST: u32 = 0;
const ARENA: u32 = 1;
const PAGE_SHIFT: i32 = 16;
const MAX_PAGES: i32 = 1024;

fn read<T>(r: wasmparser::Result<T>) -> Result<T> {
    r.map_err(|e| e.to_string())
}

fn ty(t: u8) -> Result<ValType> {
    match t {
        0x7f => Ok(I32),
        0x7e => Ok(I64),
        0x6f => Ok(ValType::EXTERNREF),
        super::binary::NON_NULL_EXTERN => Ok(ValType::Ref(RefType { nullable: false, ..RefType::EXTERNREF })),
        _ => Err(format!("unexpected request value type {t:#x}")),
    }
}

fn reference(index: u32) -> ValType {
    ValType::Ref(RefType { nullable: false, heap_type: HeapType::Concrete(index) })
}

fn emit(f: &mut Function, code: &[I<'_>]) {
    for i in code {
        f.instruction(i);
    }
}

fn field(t: ValType, mutable: bool) -> FieldType {
    FieldType { element_type: StorageType::Val(t), mutable }
}

// Imported calls require the current host binding. An indirect call always
// passes the request, so pin all address-taken functions to that convention.
fn effects(m: &Module<'_>, imports: &[(&str, &str)]) -> Result<Vec<bool>> {
    let mut users = vec![Vec::new(); m.ids.len()];
    let mut needs = vec![false; m.ids.len()];
    for (id, &(module, _)) in imports.iter().enumerate() {
        needs[id] = module != BUILTIN;
    }
    for &id in &m.exports {
        needs[id] = true;
    }
    for (_, items) in &m.elements {
        for &id in items {
            if id < m.imports {
                return Err("indirect host call in request module".into());
            }
            needs[id] = true;
        }
    }
    for (i, body) in m.bodies.iter().enumerate() {
        let caller = i + m.imports;
        for op in &body.ops {
            match op.code {
                0x10 => users[op.arg as usize].push(caller),
                0x23 if m.initializers[op.arg as usize][1] == 0 => (),
                0x11 | 0x23 | 0x24 | 0x28..=0x40 | 0xfc => needs[caller] = true,
                _ => (),
            }
        }
    }
    let mut work: VecDeque<_> = (0..needs.len()).filter(|&i| needs[i]).collect();
    while let Some(id) = work.pop_front() {
        for &caller in &users[id] {
            if !needs[caller] {
                needs[caller] = true;
                work.push_back(caller);
            }
        }
    }
    Ok(needs)
}

struct Lower {
    text: Option<text::Text>,
    mapped: Vec<u32>,
    host: Vec<bool>,
    array: u32,
    request: u32,
    fields: Vec<Option<u32>>,
    needs: Vec<bool>,
    types: TypeSection,
    signatures: BTreeMap<(Vec<ValType>, Vec<ValType>), u32>,
    functions: FunctionSection,
    exports: ExportSection,
    helpers: Vec<Function>,
    first_helper: u32,
    accesses: BTreeMap<u8, u32>,
    fixed: BTreeMap<(u8, i64), u32>,
    bulk: BTreeMap<(i64, u32), u32>,
    passive: Vec<bool>,
}

impl Lower {
    fn get(&self, index: u32) -> I<'static> {
        I::StructGet { struct_type_index: self.request, field_index: index }
    }
    fn set(&self, index: u32) -> I<'static> {
        I::StructSet { struct_type_index: self.request, field_index: index }
    }

    fn signature(&mut self, params: &[ValType], results: &[ValType]) -> u32 {
        let key = (params.to_vec(), results.to_vec());
        *self.signatures.entry(key).or_insert_with(|| {
            let index = self.types.len();
            self.types.ty().function(params.iter().copied(), results.iter().copied());
            index
        })
    }

    fn remap_type(&mut self, m: &Module<'_>, id: usize, extra: Option<ValType>) -> Result<u32> {
        let (params, results) = &m.types[id];
        let mut args = params.iter().copied().map(ty).collect::<Result<Vec<_>>>()?;
        args.extend(extra);
        let results = results.iter().copied().map(ty).collect::<Result<Vec<_>>>()?;
        Ok(self.signature(&args, &results))
    }

    fn helper(&mut self, params: &[ValType], results: &[ValType], mut f: Function) -> u32 {
        let sig = self.signature(params, results);
        self.functions.function(sig);
        f.instruction(&I::End);
        let index = self.first_helper + self.helpers.len() as u32;
        self.helpers.push(f);
        index
    }

    // V8's portable WasmGC subset has packed array access but no unaligned
    // multi-byte loads. Share one little-endian helper per width and sign.
    fn access(&mut self, op: u8) -> Result<u32> {
        if let Some(&idx) = self.accesses.get(&op) {
            return Ok(idx);
        }
        let size = match op {
            0x2c | 0x2d | 0x30 | 0x31 | 0x3a | 0x3c => 1,
            0x2e | 0x2f | 0x32 | 0x33 | 0x3b | 0x3d => 2,
            0x28 | 0x34 | 0x35 | 0x36 | 0x3e => 4,
            0x29 | 0x37 => 8,
            _ => return Err(format!("unsupported request memory operation {op:#x}")),
        };
        let wide = matches!(op, 0x29 | 0x30..=0x35 | 0x37 | 0x3c..=0x3e);
        let store = op >= 0x36;
        let value = if wide { I64 } else { I32 };
        let mut params = vec![I32];
        if store {
            params.push(value);
        }
        let offset = params.len() as u32;
        params.extend([I32, reference(self.request)]);
        let array = offset + 2;
        let mut f = Function::new([(1, reference(self.array))]);
        // Both the constant offset and the dynamic address are bounded
        // before addition. A wrapped address must trap, never alias byte 0.
        emit(
            &mut f,
            &[
                I::LocalGet(0),
                I::I32Const(MAX_PAGES << PAGE_SHIFT),
                I::I32GeU,
                I::If(BlockType::Empty),
                I::Unreachable,
                I::End,
                I::LocalGet(0),
                I::LocalGet(offset),
                I::I32Add,
                I::LocalSet(0),
                I::LocalGet(offset + 1),
                self.get(ARENA),
                I::LocalSet(array),
            ],
        );
        for i in 0..size {
            emit(&mut f, &[I::LocalGet(array), I::LocalGet(0)]);
            if i != 0 {
                emit(&mut f, &[I::I32Const(i), I::I32Add]);
            }
            if store {
                f.instruction(&I::LocalGet(1));
                if wide {
                    if i != 0 {
                        emit(&mut f, &[I::I64Const(i as i64 * 8), I::I64ShrU]);
                    }
                    f.instruction(&I::I32WrapI64);
                } else if i != 0 {
                    emit(&mut f, &[I::I32Const(i * 8), I::I32ShrU]);
                }
                f.instruction(&I::ArraySet(self.array));
            } else {
                f.instruction(&I::ArrayGetU(self.array));
                if wide {
                    f.instruction(&I::I64ExtendI32U);
                }
                if i != 0 {
                    if wide {
                        emit(&mut f, &[I::I64Const(i as i64 * 8), I::I64Shl, I::I64Or]);
                    } else {
                        emit(&mut f, &[I::I32Const(i * 8), I::I32Shl, I::I32Or]);
                    }
                }
            }
        }
        match op {
            0x2c => {
                f.instruction(&I::I32Extend8S);
            }
            0x2e => {
                f.instruction(&I::I32Extend16S);
            }
            0x30 => {
                f.instruction(&I::I64Extend8S);
            }
            0x32 => {
                f.instruction(&I::I64Extend16S);
            }
            0x34 => {
                f.instruction(&I::I64Extend32S);
            }
            _ => (),
        }
        let index = self.helper(&params, if store { &[] } else { std::slice::from_ref(&value) }, f);
        self.accesses.insert(op, index);
        Ok(index)
    }

    // Place frequently called memory operations before guest functions
    // so call indices stay within one LEB byte. For repeated offsets,
    // pass the constant once in a wrapper instead of at every access.
    fn plan_accesses(&mut self, m: &Module<'_>) -> Result<()> {
        let mut counts = BTreeMap::new();
        for op in m.bodies.iter().flat_map(|b| &b.ops).filter(|op| matches!(op.code, 0x28..=0x3e)) {
            if !(0..=i64::from(MAX_PAGES << PAGE_SHIFT)).contains(&op.arg) {
                return Err("request memory offset exceeds arena limit".into());
            }
            *counts.entry((op.code, op.arg)).or_insert(0usize) += 1;
        }
        for ((op, offset), count) in counts {
            let target = self.access(op)?;
            // A call saves at least two bytes per site. Allow for the
            // forwarding body, function index and signature overhead.
            if count < 12 || self.first_helper + self.helpers.len() as u32 >= 128 {
                continue;
            }
            let wide = matches!(op, 0x29 | 0x30..=0x35 | 0x37 | 0x3c..=0x3e);
            let value = if wide { I64 } else { I32 };
            let mut f = Function::new([]);
            let mut params = vec![I32];
            f.instruction(&I::LocalGet(0));
            if op >= 0x36 {
                params.push(value);
                f.instruction(&I::LocalGet(1));
            }
            emit(&mut f, &[I::I32Const(offset as i32), I::LocalGet(params.len() as u32), I::Call(target)]);
            params.push(reference(self.request));
            let index = self.helper(&params, if op >= 0x36 { &[] } else { std::slice::from_ref(&value) }, f);
            self.fixed.insert((op, offset), index);
        }
        Ok(())
    }

    fn bulk(&mut self, op: i64, segment: u32) -> Result<u32> {
        if let Some(&index) = self.bulk.get(&(op, segment)) {
            return Ok(index);
        }
        let mut f = Function::new([]);
        emit(&mut f, &[I::LocalGet(3), self.get(ARENA), I::LocalGet(0)]);
        if op == 10 {
            emit(&mut f, &[I::LocalGet(3), self.get(ARENA)]);
        }
        emit(&mut f, &[I::LocalGet(1), I::LocalGet(2)]);
        f.instruction(&match op {
            8 if self.passive.get(segment as usize) == Some(&true) => {
                I::ArrayInitData { array_type_index: self.array, array_data_index: segment }
            }
            10 => I::ArrayCopy { array_type_index_dst: self.array, array_type_index_src: self.array },
            11 => I::ArrayFill(self.array),
            _ => return Err("request modules require immutable passive data".into()),
        });
        let index = self.helper(&[I32, I32, I32, reference(self.request)], &[], f);
        self.bulk.insert((op, segment), index);
        Ok(index)
    }

    fn grow(&mut self, max: i32) -> u32 {
        // Publish the replacement only after all previous bytes are copied.
        // The allocator observes the exact length in 64 KiB pages.
        let a = self.array;
        let mut f = Function::new([(2, I32), (1, reference(a))]);
        emit(
            &mut f,
            &[
                I::LocalGet(1),
                self.get(ARENA),
                I::ArrayLen,
                I::I32Const(PAGE_SHIFT),
                I::I32ShrU,
                I::LocalSet(2),
                I::LocalGet(0),
                I::I32Const(max),
                I::LocalGet(2),
                I::I32Sub,
                I::I32GtU,
                I::If(BlockType::Empty),
                I::I32Const(-1),
                I::Return,
                I::End,
                I::LocalGet(0),
                I::LocalGet(2),
                I::I32Add,
                I::LocalSet(3),
                I::LocalGet(3),
                I::I32Const(PAGE_SHIFT),
                I::I32Shl,
                I::ArrayNewDefault(a),
                I::LocalSet(4),
                I::LocalGet(4),
                I::I32Const(0),
                I::LocalGet(1),
                self.get(ARENA),
                I::I32Const(0),
                I::LocalGet(2),
                I::I32Const(PAGE_SHIFT),
                I::I32Shl,
                I::ArrayCopy { array_type_index_dst: a, array_type_index_src: a },
            ],
        );
        if let Some(text) = self.text {
            let resize = text.grow(self);
            emit(&mut f, &[I::LocalGet(3), I::LocalGet(1), I::Call(resize)]);
        }
        emit(&mut f, &[I::LocalGet(1), I::LocalGet(4), self.set(ARENA), I::LocalGet(2)]);
        self.helper(&[I32, reference(self.request)], &[I32], f)
    }

    // Cross the JS -> Wasm boundary once per frame. V8 can inline the
    // bound DataView methods. No borrowed view can escape into another call.
    fn transfer(&mut self, imports: &mut ImportSection, input: bool, first: u32) -> Result<()> {
        let mut f = Function::new([(1, I32)]);
        let view = I::LocalGet(0);
        let base = I::LocalGet(1);
        let length = I::LocalGet(2);
        let state = I::LocalGet(3);
        let i = I::LocalGet(4);
        // Validate the entire range (including empty frames) before copying.
        emit(
            &mut f,
            &[
                state.clone(),
                self.get(ARENA),
                I::ArrayLen,
                I::I64ExtendI32U,
                base.clone(),
                I::I64ExtendI32U,
                length.clone(),
                I::I64ExtendI32U,
                I::I64Add,
                I::I64LtU,
                I::If(BlockType::Empty),
                I::Unreachable,
                I::End,
            ],
        );
        for width in [4, 1] {
            let word = width == 4;
            let op = match (input, word) {
                (true, true) => 0x36,
                (true, false) => 0x3a,
                (false, true) => 0x28,
                (false, false) => 0x2d,
            };
            let access = self.access(op)?;
            let mut args = vec![ValType::EXTERNREF, I32];
            if !input {
                args.push(I32);
            }
            if word {
                args.push(I32); // littleEndian
            }
            let sig = self.signature(&args, if input { &[I32] } else { &[] });
            let import = first + (usize::from(!input) * 2 + usize::from(!word)) as u32;
            let name = VIEW[usize::from(!input) * 2 + usize::from(!word)];
            imports.import("chiburu:frame/v1", name, EntityType::Function(sig));
            emit(
                &mut f,
                &[
                    I::Block(BlockType::Empty),
                    I::Loop(BlockType::Empty),
                    length.clone(),
                    i.clone(),
                    I::I32Sub,
                    I::I32Const(width),
                    I::I32LtU,
                    I::BrIf(1),
                ],
            );
            if !input {
                emit(&mut f, &[view.clone(), i.clone()]);
            }
            emit(&mut f, &[base.clone(), i.clone(), I::I32Add]);
            if input {
                emit(&mut f, &[view.clone(), i.clone()]);
                if word {
                    f.instruction(&I::I32Const(1));
                }
                f.instruction(&I::Call(import));
            }
            emit(&mut f, &[I::I32Const(0), state.clone(), I::Call(access)]);
            if !input {
                if word {
                    f.instruction(&I::I32Const(1));
                }
                f.instruction(&I::Call(import));
            }
            emit(
                &mut f,
                &[i.clone(), I::I32Const(width), I::I32Add, I::LocalSet(4), I::Br(0), I::End, I::End],
            );
        }
        let idx = self.helper(&[ValType::EXTERNREF, I32, I32, reference(self.request)], &[], f);
        self.exports.export(if input { "write_frame" } else { "read_frame" }, ExportKind::Func, idx);
        Ok(())
    }

    fn body(&mut self, m: &Module<'_>, id: usize, b: &Body<'_>, grow: u32) -> Result<Function> {
        let req = b.arity as u32;
        let mut locals = b.locals[b.arity..].iter().copied().map(ty).collect::<Result<Vec<_>>>()?;
        let tmp = b.locals.len() as u32 + 1;
        if b.ops.iter().any(|o| matches!(o.code, 0x11 | 0x24)) {
            locals.push(I32);
        }
        let mut f = Function::new_with_locals_types(locals);
        for op in &b.ops {
            let arg = op.arg as usize;
            let raw = b.bytes_for(op);
            match op.code {
                0x02..=0x04 if op.arg >= 0 => {
                    let ty = BlockType::FunctionType(self.remap_type(m, arg, None)?);
                    f.instruction(&match op.code {
                        0x02 => I::Block(ty),
                        0x03 => I::Loop(ty),
                        _ => I::If(ty),
                    });
                }
                0x10 => {
                    if self.needs[arg] {
                        f.instruction(&I::LocalGet(req));
                    }
                    if arg < m.imports && self.host[arg] {
                        f.instruction(&self.get(HOST));
                    }
                    f.instruction(&I::Call(self.mapped[arg]));
                }
                0xd2 => {
                    f.instruction(&I::RefFunc(self.mapped[arg]));
                }
                0x11 => {
                    let type_index = self.remap_type(m, arg, Some(reference(self.request)))?;
                    emit(
                        &mut f,
                        &[
                            I::LocalSet(tmp),
                            I::LocalGet(req),
                            I::LocalGet(tmp),
                            I::CallIndirect { type_index, table_index: 0 },
                        ],
                    );
                }
                0x20..=0x22 if self.needs[id] && arg >= b.arity => {
                    let n = arg as u32 + 1;
                    f.instruction(&match op.code {
                        0x20 => I::LocalGet(n),
                        0x21 => I::LocalSet(n),
                        _ => I::LocalTee(n),
                    });
                }
                0x23 if arg < m.imported_globals => {
                    f.instruction(&I::GlobalGet(arg as u32));
                }
                0x23 => {
                    if let Some(field) = self.fields[arg] {
                        emit(&mut f, &[I::LocalGet(req), self.get(field)]);
                    } else {
                        let init = &m.initializers[arg];
                        f.raw(init[2..init.len() - 1].iter().copied());
                    }
                }
                0x24 => {
                    let field = self.fields[arg].ok_or("write to immutable global")?;
                    emit(&mut f, &[I::LocalSet(tmp), I::LocalGet(req), I::LocalGet(tmp), self.set(field)]);
                }
                0x28..=0x3e => {
                    let access = if let Some(&idx) = self.fixed.get(&(op.code, op.arg)) {
                        idx
                    } else {
                        f.instruction(&I::I32Const(op.arg as i32));
                        self.accesses[&op.code]
                    };
                    emit(&mut f, &[I::LocalGet(req), I::Call(access)]);
                }
                0x3f => emit(
                    &mut f,
                    &[I::LocalGet(req), self.get(ARENA), I::ArrayLen, I::I32Const(PAGE_SHIFT), I::I32ShrU],
                ),
                0x40 => emit(&mut f, &[I::LocalGet(req), I::Call(grow)]),
                0xfc => {
                    let mut operand = BinaryReader::new(&raw[1..], 0);
                    read(operand.read_var_u32())?;
                    let segment = if op.arg == 8 { read(operand.read_var_u32())? } else { 0 };
                    let helper = self.bulk(op.arg, segment)?;
                    emit(&mut f, &[I::LocalGet(req), I::Call(helper)]);
                }
                _ => {
                    f.raw(raw.iter().copied());
                }
            }
        }
        Ok(f)
    }

    fn constructor(&mut self, m: &Module<'_>, initial: i32) -> Result<DataSection> {
        let mut f = Function::new([(1, reference(self.array))]);
        emit(&mut f, &[I::I32Const(initial), I::ArrayNewDefault(self.array), I::LocalSet(1)]);
        let mut data = DataSection::new();
        if let Some(section) = m.section(11) {
            for item in read(DataSectionReader::new(BinaryReader::new(section, 0)))? {
                let item = read(item)?;
                self.passive.push(matches!(item.kind, DataKind::Passive));
                if let DataKind::Active { memory_index, offset_expr } = item.kind {
                    let mut ops = offset_expr.get_operators_reader();
                    let Operator::I32Const { value } = read(ops.read())? else {
                        return Err("nonconstant request initializer".into());
                    };
                    if memory_index != 0
                        || !matches!(read(ops.read())?, Operator::End)
                        || !ops.eof()
                        || (value as u32 as usize + item.data.len()) > initial as usize
                    {
                        return Err("invalid request data initializer".into());
                    }
                    emit(
                        &mut f,
                        &[
                            I::LocalGet(1),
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
        emit(&mut f, &[I::LocalGet(0), I::LocalGet(1)]);
        if let Some(text) = self.text {
            text.init(&mut f, initial);
        }
        for init in &m.initializers {
            if init[1] == 1 {
                f.raw(init[2..init.len() - 1].iter().copied());
            }
        }
        f.instruction(&I::StructNew(self.request));
        let new = self.helper(&[ValType::EXTERNREF], &[reference(self.request)], f);
        self.exports.export("new_request", ExportKind::Func, new);
        Ok(data)
    }
}

pub(super) fn lower(m: &Module<'_>) -> Result<Vec<u8>> {
    if m.start.is_some() || m.opaque_table {
        return Err("request GC requires a closed static module without a start function".into());
    }
    let mut memory = BinaryReader::new(m.section(5).ok_or("missing allocator memory")?, 0);
    if read(memory.read_var_u32())? != 1 || read(memory.read_var_u32())? != 1 {
        return Err("expected one bounded memory".into());
    }
    let min = read(memory.read_var_u32())?;
    let max = read(memory.read_var_u32())?;
    if min > max || max > MAX_PAGES as u32 {
        return Err("invalid request memory limit".into());
    }
    // Declare only signatures still used after adding the request
    // parameter. Multi-value block types also go through remap_type.
    let mut types = TypeSection::new();
    let array = types.len();
    types.ty().array(&StorageType::I8, true);
    let Incoming { functions: incoming, constants } = imports_of(m)?;
    let mut layout = vec![field(ValType::EXTERNREF, false), field(reference(array), true)];
    let text = incoming
        .iter()
        .any(|&(module, _)| module == FIELD)
        .then(|| text::Text::declare(&mut types, &mut layout));
    let request = types.len();
    let mut fields = Vec::new();
    for init in &m.initializers {
        if init[1] == 0 {
            fields.push(None);
            continue;
        }
        if init[0] != 0x7f {
            return Err("unexpected mutable request global".into());
        }
        fields.push(Some(layout.len() as u32));
        layout.push(field(I32, true));
    }
    types.ty().struct_(layout);
    let mut lower = Lower {
        array,
        request,
        fields,
        types,
        needs: effects(m, &incoming)?,
        text,
        mapped: vec![0; m.ids.len()],
        host: vec![false; m.imports],
        signatures: BTreeMap::new(),
        functions: FunctionSection::new(),
        exports: ExportSection::new(),
        helpers: Vec::new(),
        first_helper: 0,
        accesses: BTreeMap::new(),
        fixed: BTreeMap::new(),
        bulk: BTreeMap::new(),
        passive: vec![],
    };
    let mut imports = ImportSection::new();
    let mut first_view = 0;
    let mut intrinsics = Vec::new();
    for (id, &(module, name)) in incoming.iter().enumerate() {
        if module == FIELD {
            intrinsics.push((id, name));
            continue;
        }
        let signature = if module == BUILTIN {
            lower.remap_type(m, m.ids[id], None)?
        } else {
            if module == "chiburu:text/v2" || module.starts_with("wasm:") {
                return Err("request GC cannot import text handles".into());
            }
            lower.host[id] = true;
            lower.remap_type(m, m.ids[id], Some(ValType::EXTERNREF))?
        };
        lower.mapped[id] = first_view;
        first_view += 1;
        imports.import(module, name, EntityType::Function(signature));
    }
    // Immutable string globals have a separate index space. Preserve their
    // order, including duplicate literal names supplied by the engine.
    for name in constants {
        imports.import(
            "wasm:js/string-constants",
            name,
            EntityType::Global(wasm_encoder::GlobalType {
                val_type: ValType::EXTERNREF,
                mutable: false,
                shared: false,
            }),
        );
    }
    lower.first_helper = first_view + VIEW.len() as u32;
    lower.plan_accesses(m)?;
    let mut code = CodeSection::new();
    for f in lower.helpers.drain(..) {
        code.function(&f);
    }
    lower.first_helper += code.len();
    for id in m.imports..m.ids.len() {
        let extra = lower.needs[id].then(|| reference(lower.request));
        let signature = lower.remap_type(m, m.ids[id], extra)?;
        lower.mapped[id] = lower.first_helper;
        lower.first_helper += 1;
        lower.functions.function(signature);
    }
    for (name, kind, index) in &m.export_items {
        match (*kind, name.as_str()) {
            (0, "alloc_input" | "wit_call") => {
                lower.exports.export(name, ExportKind::Func, lower.mapped[*index]);
            }
            (2, "memory") => (),
            _ => return Err(format!("unexpected request export {name}")),
        }
    }
    let data = lower.constructor(m, (min as i32) << PAGE_SHIFT)?;
    if let Some(text) = text {
        let helpers = text.helpers(&mut lower);
        for (id, name) in intrinsics {
            let (_, target) = helpers.iter().find(|(op, _)| *op == name).ok_or("unknown GC text field")?;
            lower.mapped[id] = *target;
        }
    }
    let grow = lower.grow(max as i32);
    for (i, body) in m.bodies.iter().enumerate() {
        code.function(&lower.body(m, i + m.imports, body, grow)?);
    }
    lower.transfer(&mut imports, true, first_view)?;
    lower.transfer(&mut imports, false, first_view)?;
    for f in lower.helpers {
        code.function(&f);
    }
    let mut output = wasm_encoder::Module::new();
    output.section(&lower.types);
    if !imports.is_empty() {
        output.section(&imports);
    }
    output.section(&lower.functions);
    // The closed function table is private and has no mutation instructions.
    if let Some(data) = m.section(4) {
        output.section(&RawSection { id: 4, data });
    }
    output.section(&lower.exports);
    if !m.elements.is_empty() {
        let mut elements = vec![];
        super::binary::push_leb(&mut elements, m.elements.len());
        for (prefix, items) in &m.elements {
            elements.extend(prefix);
            for &item in items {
                super::binary::push_leb(&mut elements, lower.mapped[item] as usize);
            }
        }
        output.section(&RawSection { id: 9, data: &elements });
    }
    output.section(&DataCountSection { count: data.len() }).section(&code).section(&data);
    Ok(output.finish())
}

#[cfg(test)]
mod tests {
    use super::*;
    use wasmparser::{Parser, Payload, Validator};

    #[test]
    fn request_transitivity_and_immutable_data() {
        let bytes = wat::parse_str(
            r#"(module
            (import "test" "service" (func $service))
            (memory (export "memory") 1 1024)
            (data (i32.const 8) "abc")
            (data $later "def")
            (global $p (mut i32) (i32.const 100))
            (func $pure (result i32) i32.const 42)
            (func $effect (call $service))
            (func $wrapper (call $effect))
            (func (export "alloc_input") (param i32) (result i32)
              (global.set $p (i32.add (global.get $p) (local.get 0))) (global.get $p))
            (func (export "wit_call") (param i32 i32) (result i32 i32 i32)
              (memory.init $later (local.get 0) (i32.const 0) (i32.const 3))
              (memory.copy (local.get 1) (local.get 0) (i32.const 3))
              (call $wrapper) (call $pure) (local.get 0) (local.get 1)))"#,
        )
        .unwrap();
        let module = Module::parse(&bytes).unwrap();
        assert_eq!(
            effects(&module, &imports_of(&module).unwrap().functions).unwrap(),
            [true, false, true, true, true, true]
        );
        let gc = lower(&module).unwrap();
        Validator::new().validate_all(&gc).unwrap();
        for item in Parser::new(0).parse_all(&gc) {
            match item.unwrap() {
                Payload::MemorySection(_) | Payload::GlobalSection(_) | Payload::StartSection { .. } => {
                    panic!("shared state in request module");
                }
                Payload::DataSection(data) => {
                    assert_eq!(data.count(), 2);
                    for item in data {
                        assert!(matches!(item.unwrap().kind, DataKind::Passive));
                    }
                }
                _ => (),
            }
        }
    }

    #[test]
    fn remaps_block_signatures_and_shares_frequent_address_offsets() {
        let repeated = "(drop (i32.load offset=4 (local.get 0)))".repeat(24);
        let bytes = wat::parse_str(format!(
            r#"(module
                (type $unused (func (param i64)))
                (type $pair (func (result i32 i32)))
                (memory 1 1024)
                (func (export "wit_call") (param i32 i32) (result i32 i32 i32)
                  {repeated}
                  (i32.const 0)
                  (block (type $pair)
                    (i32.load offset=4 (local.get 0))
                    (i32.load offset=129 (local.get 0)))))"#
        ))
        .unwrap();
        let module = Module::parse(&bytes).unwrap();
        let gc = lower(&module).unwrap();
        Validator::new().validate_all(&gc).unwrap();
        // The hot offset belongs to one wrapper. Keep the rare one
        // as a parameter to the same checked access implementation.
        let mut offsets = Vec::new();
        for payload in Parser::new(0).parse_all(&gc) {
            if let Payload::CodeSectionEntry(body) = payload.unwrap() {
                for op in body.get_operators_reader().unwrap() {
                    if let Operator::I32Const { value } = op.unwrap() {
                        if value == 4 || value == 129 {
                            offsets.push(value);
                        }
                    }
                }
            }
        }
        assert_eq!(offsets.iter().filter(|&&n| n == 129).count(), 1);
        assert!(offsets.contains(&4) && offsets.len() < 24);
    }

    #[test]
    fn text_fields_lower_to_gc_and_builtins_keep_their_abi() {
        let bytes = wat::parse_str(
            r#"(module
            (import "chiburu:field/v1" "get" (func $get (param i32) (result externref)))
            (import "wasm:js/string-constants" "🍓" (global $berry externref))
            (import "wasm:js-string" "concat" (func $join (param externref externref) (result (ref extern))))
            (import "chiburu:field/v1" "put" (func $put (param i32 externref i32 i32)))
            (import "wasm:js-string" "length" (func $len (param externref) (result i32)))
            (memory 1 1024)
            (func $pure (result i32) (call $len (global.get $berry)))
            (func (export "wit_call") (param i32 i32) (result i32 i32 i32)
              (call $put (local.get 0) (global.get $berry) (i32.const 4) (i32.const 1))
              (call $pure) (local.get 0)
              (call $len (call $join (call $get (local.get 0)) (global.get $berry)))))"#,
        )
        .unwrap();
        let module = Module::parse(&bytes).unwrap();
        let imports = imports_of(&module).unwrap();
        assert_eq!(effects(&module, &imports.functions).unwrap(), [true, false, true, false, false, true]);
        let gc = lower(&module).unwrap();
        Validator::new().validate_all(&gc).unwrap();
        assert!(!gc.windows(FIELD.len()).any(|w| w == FIELD.as_bytes()));
    }

    #[test]
    fn refuses_shared_segment_lifetime_and_string_tables() {
        for body in [
            r#"(data $d "abc") (func (data.drop $d))"#,
            r#"(import "chiburu:text/v2" "size" (func (param i32) (result i32)))"#,
            r#"(func $startup) (start $startup)"#,
        ] {
            let bytes = wat::parse_str(format!("(module {body} (memory 1 1024))")).unwrap();
            let module = Module::parse(&bytes).unwrap();
            assert!(lower(&module).is_err());
        }
    }
}
