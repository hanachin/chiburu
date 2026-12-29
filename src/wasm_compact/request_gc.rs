//! Final lowering of a sealed static application to a reentrant core Wasm module.
//! A Ruby state owns guest data. A separate host argument carries the services
//! for this invocation. Neither the instance nor the Ruby state retains a
//! service binding. Only functions that need a context receive it.
mod frames;
mod state;
mod text;
use super::binary::{Body, Module, Result};
use state::{RubyState, ARENA};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use wasm_encoder::{
    BlockType, CodeSection, DataCountSection, DataSection, EntityType, ExportKind, ExportSection, FieldType,
    Function, FunctionSection, HeapType, ImportSection, Instruction as I, RawSection, RefType, StorageType,
    TypeSection,
    ValType::{self, I32, I64},
};
use wasmparser::{BinaryReader, DataKind, DataSectionReader, Operator};

const VIEW: [&str; 4] = ["getInt32", "getUint8", "setInt32", "setUint8"];
const EDIT_GUARD: &str = "chiburu:edit/guard";
const STORAGE: &str = "chiburu:arena/v1";
const FIELD: &str = "chiburu:field/v1";
const BUILTIN: &str = "wasm:js-string";
const BRIDGE: &str = "chiburu:bridge/v1";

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

const PAGE_SHIFT: i32 = 16;
const MAX_PAGES: i32 = 1024;

fn read<T>(r: wasmparser::Result<T>) -> Result<T> {
    r.map_err(|e| e.to_string())
}

fn ty(t: u8) -> Result<ValType> {
    match t {
        0x7f => Ok(I32),
        0x7e => Ok(I64),
        0x7c => Ok(ValType::F64),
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

// The state owns guest data. A host reference grants access to external
// services. A WIT frame by itself requires only the state.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Context {
    state: bool,
    host: bool,
}

impl Context {
    const PURE: Self = Self { state: false, host: false };
    const STATE: Self = Self { state: true, host: false };
    const HOST: Self = Self { state: false, host: true };
    const BOTH: Self = Self { state: true, host: true };

    fn width(self) -> u32 {
        u32::from(self.state) + u32::from(self.host)
    }

    fn pass(self, f: &mut Function, state: u32, host: u32) {
        if self.state {
            f.instruction(&I::LocalGet(state));
        }
        if self.host {
            f.instruction(&I::LocalGet(host));
        }
    }
}

// These WIT implementations operate on their inputs alone. Unrecognized
// services, including clocks and local time zone queries, stay external.
fn library(module: &str) -> bool {
    matches!(
        module.split_once('@').map(|(name, _)| name),
        Some(
            "chiburu:host/regexp"
                | "chiburu:host/json"
                | "chiburu:json-values/json"
                | "chiburu:uri/uri"
                | "chiburu:query/query"
                | "chiburu:multipart/multipart"
        )
    )
}

struct Effects {
    direct: Vec<Context>,
    indirect: Vec<Context>,
    library_modules: BTreeSet<String>,
}

fn effects(m: &Module<'_>, imports: &[(&str, &str)]) -> Result<Effects> {
    let mut users = vec![Vec::new(); m.ids.len()];
    let mut needs = vec![Context::PURE; m.ids.len()];
    let mut library_modules = BTreeSet::new();
    for (id, &(module, name)) in imports.iter().enumerate() {
        needs[id] = match (module, name) {
            (BUILTIN | EDIT_GUARD, _) | (BRIDGE, "measure" | "trim-ref") => Context::PURE,
            (STORAGE | FIELD, _) | (BRIDGE, "decode-ref" | "write" | "substitute-ascii" | "offer" | "materialize-body" | "borrow-body" | "fetch-body" | "request-header") => {
                Context::STATE
            }
            (BRIDGE, _) => return Err(format!("unknown text bridge operation {name}")),
            _ => {
                // A WIT result operation takes (p, n) and returns (status, p, n).
                // A scalar operation such as time.now has no frame.
                let (params, results) = &m.types[m.ids[id]];
                let frame = params.as_slice() == [0x7f; 2] && results.as_slice() == [0x7f; 3];
                if library(module) {
                    if !frame {
                        return Err(format!("expected a WIT frame for {module}.{name}"));
                    }
                    library_modules.insert(module.to_owned());
                    Context::STATE
                } else if frame {
                    Context::BOTH
                } else {
                    Context::HOST
                }
            }
        };
    }
    for (name, kind, id) in &m.export_items {
        if *kind == 0 {
            if *id < m.imports {
                return Err("cannot re-export an imported function as a Ruby entry".into());
            }
            needs[*id].state = true;
            needs[*id].host |= name == "wit_call";
        }
    }
    // The table is closed. Connect targets of each structural signature to
    // one representative so the fixed point also unifies their calling ABI.
    // An indirect caller consumes the group's effects, never the reverse.
    let mut targets = BTreeMap::new();
    for (_, items) in &m.elements {
        for &id in items {
            if id < m.imports {
                return Err("indirect host call in request module".into());
            }
            needs[id].state = true;
            let first = *targets.entry(&m.types[m.ids[id]]).or_insert(id);
            if first != id {
                users[first].push(id);
                users[id].push(first);
            }
        }
    }
    for (i, body) in m.bodies.iter().enumerate() {
        let caller = i + m.imports;
        for op in &body.ops {
            match op.code {
                0x10 => users[op.arg as usize].push(caller),
                0x23 if m.initializers[op.arg as usize][1] == 0 => (),
                0x11 => {
                    needs[caller].state = true;
                    if let Some(&target) = targets.get(&m.types[op.arg as usize]) {
                        users[target].push(caller);
                    }
                }
                0x23 | 0x24 | 0x28..=0x40 | 0xfc => needs[caller].state = true,
                _ => (),
            }
        }
    }
    let mut work: VecDeque<_> = (0..needs.len()).filter(|&i| needs[i] != Context::PURE).collect();
    while let Some(id) = work.pop_front() {
        for &caller in &users[id] {
            let before = needs[caller];
            needs[caller].state |= needs[id].state;
            needs[caller].host |= needs[id].host;
            if needs[caller] != before {
                work.push_back(caller);
            }
        }
    }
    // Keep a typed state argument even for a missing target. A bad
    // signature must still trap instead of matching a different group.
    let indirect = m.types.iter().map(|ty| targets.get(ty).map_or(Context::STATE, |&id| needs[id])).collect();
    Ok(Effects { direct: needs, indirect, library_modules })
}

struct Lower {
    state: RubyState,
    mapped: Vec<u32>,
    effects: Effects,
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
    capacity: Option<usize>,
}

impl Lower {
    fn signature(&mut self, params: &[ValType], results: &[ValType]) -> u32 {
        let key = (params.to_vec(), results.to_vec());
        *self.signatures.entry(key).or_insert_with(|| {
            let index = self.types.len();
            self.types.ty().function(params.iter().copied(), results.iter().copied());
            index
        })
    }

    fn remap_type(&mut self, m: &Module<'_>, id: usize, context: Context) -> Result<u32> {
        self.projected_type(m, id, context, None)
    }

    fn projected_type(
        &mut self,
        m: &Module<'_>,
        id: usize,
        context: Context,
        storage: Option<(&frames::Frame, u32)>,
    ) -> Result<u32> {
        let (params, results) = &m.types[id];
        let retain = |types: &[u8]| {
            types
                .iter()
                .enumerate()
                .filter(|(i, _)| storage.is_none_or(|(frame, _)| frame.slot(*i, types.len()).is_none()))
                .map(|(_, t)| ty(*t))
                .collect::<Result<Vec<_>>>()
        };
        let mut args = retain(params)?;
        if context.state {
            args.push(self.state.reference());
        }
        if context.host {
            args.push(ValType::EXTERNREF);
        }
        if let Some((_, array)) = storage {
            args.push(reference(array));
        }
        Ok(self.signature(&args, &retain(results)?))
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
        params.extend([I32, self.state.reference()]);
        let array = offset + 2;
        let mut f = Function::new([(1, reference(self.state.array))]);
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
                self.state.get(ARENA),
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
                f.instruction(&I::ArraySet(self.state.array));
            } else {
                f.instruction(&I::ArrayGetU(self.state.array));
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
            params.push(self.state.reference());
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
        emit(&mut f, &[I::LocalGet(3), self.state.get(ARENA), I::LocalGet(0)]);
        if op == 10 {
            emit(&mut f, &[I::LocalGet(3), self.state.get(ARENA)]);
        }
        emit(&mut f, &[I::LocalGet(1), I::LocalGet(2)]);
        f.instruction(&match op {
            8 if self.passive.get(segment as usize) == Some(&true) => {
                I::ArrayInitData { array_type_index: self.state.array, array_data_index: segment }
            }
            10 => I::ArrayCopy {
                array_type_index_dst: self.state.array,
                array_type_index_src: self.state.array,
            },
            11 => I::ArrayFill(self.state.array),
            _ => return Err("request modules require immutable passive data".into()),
        });
        let index = self.helper(&[I32, I32, I32, self.state.reference()], &[], f);
        self.bulk.insert((op, segment), index);
        Ok(index)
    }

    // The arena allocator supplies an absolute byte end. Modules with native
    // memory.grow still use deltas and must return the previous page count.
    fn grow(&mut self, max: i32) -> u32 {
        let bytes = self.capacity.is_some();
        let a = self.state.array;
        let mut f = Function::new([(2, I32), (1, reference(a))]);
        emit(&mut f, &[I::LocalGet(1), self.state.get(ARENA), I::ArrayLen, I::LocalSet(2)]);
        if bytes {
            // Leave room for follow-up allocations after a large input.
            // Geometric growth bounds repeated copies for long sequences.
            const STEP: i32 = 16 * 1024;
            let limit = max << PAGE_SHIFT;
            emit(&mut f, &[
                I::LocalGet(0), I::I32Const(limit), I::I32GtU,
                I::If(BlockType::Empty), I::Unreachable, I::End,
                I::LocalGet(0), I::I32Const(STEP / 2), I::I32Add, I::LocalSet(3),
                I::LocalGet(2), I::LocalGet(2), I::I32Const(1), I::I32ShrU, I::I32Add, I::LocalTee(0),
                I::LocalGet(3), I::I32GtU,
                I::If(BlockType::Empty), I::LocalGet(0), I::LocalSet(3), I::End,
                I::LocalGet(3), I::I32Const(STEP - 1), I::I32Add, I::I32Const(-STEP), I::I32And,
                I::LocalTee(3), I::I32Const(limit), I::I32GtU,
                I::If(BlockType::Empty), I::I32Const(limit), I::LocalSet(3), I::End,
            ]);
        } else {
            emit(&mut f, &[
                I::LocalGet(0), I::I32Const(max), I::LocalGet(2), I::I32Const(PAGE_SHIFT), I::I32ShrU,
                I::I32Sub, I::I32GtU,
                I::If(BlockType::Empty), I::I32Const(-1), I::Return, I::End,
                I::LocalGet(0), I::I32Const(PAGE_SHIFT), I::I32Shl, I::LocalGet(2), I::I32Add, I::LocalSet(3),
            ]);
        }
        emit(&mut f, &[
            I::LocalGet(3), I::ArrayNewDefault(a), I::LocalTee(4), I::I32Const(0),
            I::LocalGet(1), self.state.get(ARENA), I::I32Const(0), I::LocalGet(2),
            I::ArrayCopy { array_type_index_dst: a, array_type_index_src: a },
        ]);
        if let Some(text) = self.state.text {
            let resize = text.grow(self);
            emit(&mut f, &[I::LocalGet(3), I::LocalGet(1), I::Call(resize)]);
        }
        emit(&mut f, &[I::LocalGet(1), I::LocalGet(4), self.state.set(ARENA)]);
        if !bytes {
            emit(&mut f, &[I::LocalGet(2), I::I32Const(PAGE_SHIFT), I::I32ShrU]);
        }
        self.helper(&[I32, self.state.reference()], if bytes { &[] } else { &[I32] }, f)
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
                self.state.get(ARENA),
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
        let idx = self.helper(&[ValType::EXTERNREF, I32, I32, self.state.reference()], &[], f);
        self.exports.export(if input { "write_frame" } else { "read_frame" }, ExportKind::Func, idx);
        Ok(())
    }

    fn body(
        &mut self,
        m: &Module<'_>,
        id: usize,
        b: &Body<'_>,
        grow: u32,
        frames: &[frames::Frame],
        array: u32,
    ) -> Result<Function> {
        let context = self.effects.direct[id];
        let frame = &frames[id];
        // Hidden arguments follow the retained scalar parameters in this
        // order: guest state, host capability, activation-local storage.
        let count = frame.count();
        let state = b.arity as u32 - count;
        let storage = state + context.width();
        let local_base = storage + u32::from(frame.active());
        let host = state + u32::from(context.state);
        let mut locals = b.locals[b.arity..]
            .iter()
            .copied()
            .map(ty)
            .collect::<Result<Vec<_>>>()?;
        let tmp = (b.locals.len() - b.arity) as u32 + local_base;
        if frame.active() || b.ops.iter().any(|o| matches!(o.code, 0x11 | 0x24)) {
            locals.push(I32);
        }
        let mut f = Function::new_with_locals_types(locals);
        for (pos, op) in b.ops.iter().enumerate() {
            if frame.ignored.contains(&pos) {
                continue;
            }
            if let Some(&transfer) = frame.transfers.get(&pos) {
                emit(&mut f, &[I::LocalGet(storage), I::Call(transfer)]);
                continue;
            }
            let arg = op.arg as usize;
            let raw = b.bytes_for(op);
            match op.code {
                0x02..=0x04 if op.arg >= 0 => {
                    let ty = BlockType::FunctionType(self.remap_type(m, arg, Context::PURE)?);
                    f.instruction(&match op.code {
                        0x02 => I::Block(ty),
                        0x03 => I::Loop(ty),
                        _ => I::If(ty),
                    });
                }
                0x10 if self.capacity == Some(arg) => {
                    emit(&mut f, &[I::LocalGet(state), self.state.get(ARENA), I::ArrayLen]);
                }
                0x10 => {
                    self.effects.direct[arg].pass(&mut f, state, host);
                    if frames[arg].active() {
                        if frames::fresh(b, pos) {
                            emit(
                                &mut f,
                                &[I::I32Const(frames[arg].width as i32), I::ArrayNewDefault(array)],
                            );
                        } else {
                            debug_assert!(frame.width >= frames[arg].width);
                            f.instruction(&I::LocalGet(storage));
                        }
                    }
                    f.instruction(&I::Call(self.mapped[arg]));
                }
                0xd2 => {
                    f.instruction(&I::RefFunc(self.mapped[arg]));
                }
                0x11 => {
                    let target = self.effects.indirect[arg];
                    let type_index = self.remap_type(m, arg, target)?;
                    f.instruction(&I::LocalSet(tmp));
                    target.pass(&mut f, state, host);
                    emit(
                        &mut f,
                        &[
                            I::LocalGet(tmp),
                            I::CallIndirect {
                                type_index,
                                table_index: 0,
                            },
                        ],
                    );
                }
                0x20..=0x22 if frame.active() || (context != Context::PURE && arg >= b.arity) => {
                    let n = if arg >= b.arity {
                        local_base + (arg - b.arity) as u32
                    } else if let Some(slot) = frame.slot(arg, b.arity) {
                        if op.code == 0x20 {
                            emit(
                                &mut f,
                                &[I::LocalGet(storage), I::I32Const(slot as i32), I::ArrayGet(array)],
                            );
                        } else {
                            emit(
                                &mut f,
                                &[
                                    I::LocalSet(tmp),
                                    I::LocalGet(storage),
                                    I::I32Const(slot as i32),
                                    I::LocalGet(tmp),
                                    I::ArraySet(array),
                                ],
                            );
                            if op.code == 0x22 {
                                f.instruction(&I::LocalGet(tmp));
                            }
                        }
                        continue;
                    } else {
                        frame.locals[arg]
                    };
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
                    if let Some(field) = self.state.fields[arg] {
                        emit(&mut f, &[I::LocalGet(state), self.state.get(field)]);
                    } else {
                        let init = &m.initializers[arg];
                        f.raw(init[2..init.len() - 1].iter().copied());
                    }
                }
                0x24 => {
                    let field = self.state.fields[arg].ok_or("write to immutable global")?;
                    emit(
                        &mut f,
                        &[I::LocalSet(tmp), I::LocalGet(state), I::LocalGet(tmp), self.state.set(field)],
                    );
                }
                0x28..=0x3e => {
                    let access = if let Some(&idx) = self.fixed.get(&(op.code, op.arg)) {
                        idx
                    } else {
                        f.instruction(&I::I32Const(op.arg as i32));
                        self.accesses[&op.code]
                    };
                    emit(&mut f, &[I::LocalGet(state), I::Call(access)]);
                }
                0x3f | 0x40 if self.capacity.is_some() => {
                    return Err("mixed arena and linear memory sizing".into());
                }
                0x3f => emit(
                    &mut f,
                    &[
                        I::LocalGet(state),
                        self.state.get(ARENA),
                        I::ArrayLen,
                        I::I32Const(PAGE_SHIFT),
                        I::I32ShrU,
                    ],
                ),
                0x40 => emit(&mut f, &[I::LocalGet(state), I::Call(grow)]),
                0xfc => {
                    let mut operand = BinaryReader::new(&raw[1..], 0);
                    read(operand.read_var_u32())?;
                    let segment = if op.arg == 8 { read(operand.read_var_u32())? } else { 0 };
                    let helper = self.bulk(op.arg, segment)?;
                    emit(&mut f, &[I::LocalGet(state), I::Call(helper)]);
                }
                _ => {
                    f.raw(raw.iter().copied());
                }
            }
        }
        Ok(f)
    }
}

#[derive(Debug)]
pub(super) struct Lowered {
    pub wasm: Vec<u8>,
    pub library_modules: BTreeSet<String>,
    pub frame_report: Option<serde_json::Value>,
}

pub(super) fn lower(m: &Module<'_>, heap: Option<u32>) -> Result<Lowered> {
    let mut frames = frames::plan(m)?;
    let functions = frames.iter().filter(|f| f.active()).count();
    if functions == 0 {
        return lower_with(m, heap, &mut frames);
    }
    // Wide tuples can still be cheaper as scalars when their fields
    // are accessed frequently. Both lowerings use the same numeric IR.
    let mut empty = Vec::new();
    empty.resize_with(m.ids.len(), frames::Frame::default);
    let original = lower_with(m, heap, &mut empty)?;
    let packed = lower_with(m, heap, &mut frames)?;
    let accepted = packed.wasm.len() < original.wasm.len();
    let report = serde_json::json!({
        "functions":functions,
        "transfer_sites":frames.iter().map(|f|f.transfers.len()).sum::<usize>(),
        "projected_parameters":frames.iter().map(|f|f.count() as usize).sum::<usize>(),
        "input_bytes":original.wasm.len(),
        "output_bytes":packed.wasm.len(),
        "accepted":accepted,
    });
    let mut result = if accepted { packed } else { original };
    result.frame_report = Some(report);
    Ok(result)
}

fn lower_with(m: &Module<'_>, heap: Option<u32>, frames: &mut [frames::Frame]) -> Result<Lowered> {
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
    let Incoming { functions: incoming, constants } = imports_of(m)?;
    let capacity = incoming.iter().position(|&entry| entry == (STORAGE, "capacity"));
    let mut types = TypeSection::new();
    let state = RubyState::declare(&mut types, m, incoming.iter().any(|&(module, _)| module == FIELD))?;
    let mut lower = Lower {
        state,
        types,
        effects: effects(m, &incoming)?,
        mapped: vec![0; m.ids.len()],
        signatures: BTreeMap::new(),
        functions: FunctionSection::new(),
        exports: ExportSection::new(),
        helpers: Vec::new(),
        first_helper: 0,
        accesses: BTreeMap::new(),
        fixed: BTreeMap::new(),
        bulk: BTreeMap::new(),
        passive: vec![],
        capacity,
    };
    let mut imports = ImportSection::new();
    let mut first_view = 0;
    let mut intrinsics = Vec::new();
    let mut predicates = Vec::new();
    let mut resize = None;
    for (id, &(module, name)) in incoming.iter().enumerate() {
        if module == STORAGE {
            let (params, results) = &m.types[m.ids[id]];
            match (name, params.as_slice(), results.as_slice()) {
                ("capacity", [], [0x7f]) if Some(id) == capacity => (),
                ("grow", [0x7f], []) if resize.is_none() => resize = Some(id),
                _ => return Err("invalid request arena operation".into()),
            }
            continue;
        }
        if module == EDIT_GUARD {
            let (params, result) = &m.types[m.ids[id]];
            if params.as_slice() != [0x7e, 0x7e] || result.as_slice() != [0x7f] {
                return Err("invalid predicate signature".into());
            }
            predicates.push((id, name));
            continue;
        }
        if module == FIELD {
            intrinsics.push((id, name));
            continue;
        }
        if module == "chiburu:text/v2" || (module != BUILTIN && module.starts_with("wasm:")) {
            return Err("request GC cannot import text handles".into());
        }
        let signature = lower.remap_type(m, m.ids[id], lower.effects.direct[id])?;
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
    // Bind the private imports to fixed function indices after optimization.
    // Preserve the code-section ordinal even when a site is cloned or dropped.
    let mut links = Vec::new();
    for (id, name) in predicates {
        let mut body = Function::new([]);
        body.instruction(&I::Unreachable);
        let index = lower.helper(&[I64, I64], &[I32], body);
        lower.mapped[id] = index;
        links.push((index - lower.first_helper, name));
    }
    lower.plan_accesses(m)?;
    let mut code = CodeSection::new();
    for f in lower.helpers.drain(..) {
        code.function(&f);
    }
    lower.first_helper += code.len();

    let array = lower.types.len();
    if frames.iter().any(|f| f.active()) {
        lower.types.ty().array(&StorageType::Val(I32), true);
    }
    for id in m.imports..m.ids.len() {
        let frame = &frames[id];
        let context = lower.effects.direct[id];
        let signature = lower.projected_type(m, m.ids[id], context, frame.active().then_some((frame, array)))?;
        lower.mapped[id] = lower.first_helper;
        lower.first_helper += 1;
        lower.functions.function(signature);
    }
    for (name, kind, index) in &m.export_items {
        match (*kind, name.as_str()) {
            (0, "alloc_input" | "alloc_request") if lower.effects.direct[*index].host => {
                return Err("Ruby state allocation must not depend on host bindings".into());
            }
            (0, "alloc_input" | "alloc_request" | "wit_call" | "defer_body" | "defer_stream") => {
                lower.exports.export(name, ExportKind::Func, lower.mapped[*index]);
            }
            (2, "memory") => (),
            _ => return Err(format!("unexpected request export {name}")),
        }
    }
    let mut initial = min << PAGE_SHIFT;
    if capacity.is_some() {
        let start = heap.ok_or("missing request arena heap marker")?;
        if start > initial || resize.is_none() {
            return Err("invalid request arena layout".into());
        }
        // Allow space for the first frame and small allocations. All
        // capacities are multiples of the reference index leaf width.
        initial = initial.min((start + 2048).next_multiple_of(4096));
    } else if resize.is_some() {
        return Err("missing request arena capacity".into());
    }
    let (constructor, data) = lower.state.constructor(m, initial as i32, &mut lower.passive)?;
    let new = lower.helper(&[], &[lower.state.reference()], constructor);
    lower.exports.export("new_ruby_state", ExportKind::Func, new);
    if let Some(text) = lower.state.text {
        let helpers = text.helpers(&mut lower);
        for (id, name) in intrinsics {
            let (_, target) = helpers.iter().find(|(op, _)| *op == name).ok_or("unknown GC text field")?;
            lower.mapped[id] = *target;
        }
    }
    let grow = lower.grow(max as i32);
    if let Some(id) = resize {
        lower.mapped[id] = grow;
    }
    frames::share_transfers(m, frames, &mut lower, array);
    for (i, body) in m.bodies.iter().enumerate() {
        code.function(&lower.body(m, i + m.imports, body, grow, frames, array)?);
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
    if !links.is_empty() {
        let data = serde_json::to_vec(&links).map_err(|e| e.to_string())?;
        output.section(&wasm_encoder::CustomSection {
            name: "chiburu.edit".into(),
            data: data.into(),
        });
    }
    Ok(Lowered {
        wasm: output.finish(),
        library_modules: lower.effects.library_modules,
        frame_report: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use wasmparser::{Parser, Payload, Validator};

    // Check the final GC graph at the public boundary, not just the plan.
    // With text enabled the root points to typed arrays of immutable strings.
    // No root has a slot for an arbitrary host binding.
    fn check_state_abi(bytes: &[u8]) {
        use wasmparser::{types::EntityType, StorageType, ValType};
        let types = Validator::new().validate_all(bytes).unwrap();
        let exports: BTreeMap<_, _> = types.as_ref().core_exports().unwrap().collect();
        let function = |name: &str| {
            let EntityType::Func(id) = exports[name] else { panic!("expected function") };
            types[id].unwrap_func()
        };
        let constructor = function("new_ruby_state");
        assert!(constructor.params().is_empty());
        let [state] = constructor.results() else { panic!("expected one state") };
        let root = state.as_reference_type().unwrap();
        assert!(!root.is_nullable());
        let id = root.type_index().unwrap().as_core_type_id().unwrap();
        let fields = &types[id].unwrap_struct().fields;
        assert!(fields.iter().all(|f| f.element_type != StorageType::Val(ValType::EXTERNREF)));
        assert_eq!(function("wit_call").params(), &[ValType::I32, ValType::I32, *state, ValType::EXTERNREF]);
        if exports.contains_key("alloc_input") {
            assert_eq!(function("alloc_input").params(), &[ValType::I32, *state]);
        }
    }

    #[test]
    fn arena_uses_the_marked_heap_after_zero_filled_scratch() {
        let bytes = wat::parse_str(
            r#"(module
            (import "chiburu:arena/v1" "capacity" (func $cap (result i32)))
            (import "chiburu:arena/v1" "grow" (func $grow (param i32)))
            (memory 2 1024)
            (data (i32.const 8) "abc")
            (global (export "__chiburu_global:used") (mut i32) (i32.const 0))
            (global (export "__chiburu_global:heap") (mut i32) (i32.const 70000))
            (func (export "alloc_input") (param i32) (result i32)
              (call $grow (local.get 0)) (call $cap))
            (func (export "wit_call") (param i32 i32) (result i32 i32 i32)
              (i32.const 0) (i32.const 0) (call $cap)))"#,
        ).unwrap();
        let mut m = Module::parse(&bytes).unwrap();
        let heap = super::super::release_globals::heap_start(&m).unwrap();
        assert_eq!(heap, Some(70000));
        super::super::release_globals::seal_plan(&mut m).unwrap();
        assert!(lower(&m, None).is_err());
        assert!(lower(&m, Some(131073)).is_err());
        let gc = lower(&m, heap).unwrap().wasm;
        check_state_abi(&gc);
        assert!(!gc.windows(STORAGE.len()).any(|w| w == STORAGE.as_bytes()));
        // Scratch extends well beyond the active segment. Capacity must
        // cover it and can still be smaller than two linear-memory pages.
        let mut allocations = Vec::new();
        for payload in Parser::new(0).parse_all(&gc) {
            if let Payload::CodeSectionEntry(body) = payload.unwrap() {
                let mut previous = None;
                for op in body.get_operators_reader().unwrap() {
                    let op = op.unwrap();
                    if let Operator::ArrayNewDefault { .. } = op {
                        if let Some(Operator::I32Const { value }) = previous {
                            allocations.push(value);
                        }
                    }
                    previous = Some(op);
                }
            }
        }
        assert_eq!(allocations.len(), 1);
        assert!((70000..131072).contains(&allocations[0]));
        assert_eq!(allocations[0] % 256, 0);
    }

    #[test]
    fn host_and_state_propagate_independently_through_cycles_and_tables() {
        let bytes = wat::parse_str(
            r#"(module
            (type $operation (func (param i32)))
            (import "test" "service" (func $service (param i32)))
            (memory 1 1024)
            (table 1 funcref)
            (elem (i32.const 0) $target)
            (func $read (param i32) (result i32) (i32.load (local.get 0)))
            (func $first (param i32) (call $second (local.get 0)))
            (func $second (param i32) (local i32)
              (local.set 1 (call $read (local.get 0)))
              (if (local.get 1) (then (call $first (local.get 1))))
              (call $service (local.get 1)))
            (func $target (type $operation) (call $service (local.get 0)))
            (func $dispatch (param i32)
              (call_indirect (type $operation) (local.get 0) (i32.const 0)))
            (func (export "wit_call") (param i32 i32) (result i32 i32 i32)
              (call $first (local.get 0)) (call $dispatch (local.get 1))
              (i32.const 0) (local.get 0) (local.get 1)))"#,
        )
        .unwrap();
        let m = Module::parse(&bytes).unwrap();
        assert_eq!(
            effects(&m, &imports_of(&m).unwrap().functions).unwrap().direct,
            [
                Context::HOST,
                Context::STATE,
                Context::BOTH,
                Context::BOTH,
                Context::BOTH,
                Context::BOTH,
                Context::BOTH
            ]
        );
        check_state_abi(&lower(&m, None).unwrap().wasm);
    }

    #[test]
    fn string_operations_do_not_propagate_a_service_binding() {
        let bytes = wat::parse_str(r#"(module
            (import "chiburu:bridge/v1" "measure" (func $size (param externref) (result i32)))
            (import "chiburu:bridge/v1" "decode-ref" (func $decode (param i32 i32) (result externref)))
            (import "chiburu:bridge/v1" "write" (func $write (param externref i32 i32)))
            (import "chiburu:bridge/v1" "substitute-ascii" (func $replace (param externref i32 i32) (result externref i32 i32)))
            (import "chiburu:bridge/v1" "borrow-body" (func $borrow (param i32 i32 i32)))
            (import "chiburu:bridge/v1" "offer" (func $offer (param externref i32 i32) (result i32)))
            (memory 1 1024)
            (func $length (param externref) (result i32) (call $size (local.get 0)))
            (func $materialize (param i32 i32) (local externref)
              (local.set 2 (call $decode (local.get 0) (local.get 1)))
              (call $write (local.get 2) (i32.const 64) (call $length (local.get 2))))
            (func $copy (param i32 i32) (call $materialize (local.get 0) (local.get 1)))
            (func (export "wit_call") (param i32 i32) (result i32 i32 i32)
              (call $copy (local.get 0) (local.get 1))
              (call $borrow (local.get 0) (local.get 0) (local.get 1))
              (i32.const 0) (local.get 0) (local.get 1)))"#).unwrap();
        let m = Module::parse(&bytes).unwrap();
        let needs = effects(&m, &imports_of(&m).unwrap().functions).unwrap().direct;
        use Context as C;
        assert_eq!(&needs[..6], &[C::PURE, C::STATE, C::STATE, C::STATE, C::STATE, C::STATE]);
        assert_eq!(&needs[6..], &[C::PURE, C::STATE, C::STATE, C::BOTH]);
        check_state_abi(&lower(&m, None).unwrap().wasm);
    }

    #[test]
    fn wit_libraries_need_the_state_and_external_calls_also_need_a_binding() {
        let bytes = wat::parse_str(
            r#"(module
            (type $frame (func (param i32 i32) (result i32 i32 i32)))
            (import "chiburu:json-values/json@0.1.0" "generate-value" (func $json (type $frame)))
            (import "chiburu:cloudflare/d1@0.1.0" "execute" (func $db (type $frame)))
            (import "chiburu:timestamp/timestamp@0.2.0" "now" (func (type $frame)))
            (import "chiburu:host/time@0.1.0" "now" (func (result f64)))
            (memory 1 1024)
            (func $encode (type $frame) (call $json (local.get 0) (local.get 1)))
            (func $query (type $frame) (call $db (local.get 0) (local.get 1)))
            (func (export "wit_call") (type $frame) (call $encode (local.get 0) (local.get 1))))"#,
        )
        .unwrap();
        let m = Module::parse(&bytes).unwrap();
        let needs = effects(&m, &imports_of(&m).unwrap().functions).unwrap();
        use Context as C;
        assert_eq!(needs.direct, [C::STATE, C::BOTH, C::BOTH, C::HOST, C::STATE, C::BOTH, C::BOTH]);
        let gc = lower(&m, None).unwrap();
        assert_eq!(gc.library_modules, BTreeSet::from(["chiburu:json-values/json@0.1.0".into()]));
        check_state_abi(&gc.wasm);
    }

    #[test]
    fn only_indirect_signatures_with_external_targets_propagate_a_binding() {
        let bytes = wat::parse_str(
            r#"(module
            (type $read (func (param i32) (result i32)))
            (type $alias (func (param i32) (result i32)))
            (type $write (func (param i32)))
            (import "test" "service" (func $service))
            (memory 1 1024)
            (table 4 funcref)
            (elem (i32.const 0) $a $b $c $d)
            (func $a (type $read) (i32.load (local.get 0)))
            (func $b (type $alias) (local.get 0))
            (func $c (type $write))
            (func $d (type $write) (call $service))
            (func $reader (param i32) (result i32)
              (call_indirect (type $alias) (local.get 0) (i32.const 0)))
            (func $writer (param i32)
              (call_indirect (type $write) (local.get 0) (i32.const 2)))
            (func (export "wit_call") (param i32 i32) (result i32 i32 i32)
              (call $writer (local.get 1)) (call $reader (local.get 0)) (local.get 0) (local.get 1)))"#,
        )
        .unwrap();
        let m = Module::parse(&bytes).unwrap();
        let needs = effects(&m, &imports_of(&m).unwrap().functions).unwrap();
        use Context as C;
        assert_eq!(needs.direct, [C::HOST, C::STATE, C::STATE, C::BOTH, C::BOTH, C::STATE, C::BOTH, C::BOTH]);
        assert_eq!(needs.indirect[..3], [C::STATE, C::STATE, C::BOTH]);
        check_state_abi(&lower(&m, None).unwrap().wasm);
    }

    #[test]
    fn allocation_cannot_require_a_host_binding() {
        let bytes = wat::parse_str(
            r#"(module
            (import "test" "service" (func $service))
            (memory 1 1024)
            (func $hook (call $service))
            (func (export "alloc_input") (param i32) (result i32)
              (call $hook) (local.get 0)))"#,
        )
        .unwrap();
        let m = Module::parse(&bytes).unwrap();
        assert!(lower(&m, None).unwrap_err().contains("must not depend on host"));
    }

    #[test]
    fn host_only_calls_and_immutable_data() {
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
            effects(&module, &imports_of(&module).unwrap().functions).unwrap().direct,
            [Context::HOST, Context::PURE, Context::HOST, Context::HOST, Context::STATE, Context::BOTH]
        );
        let gc = lower(&module, None).unwrap().wasm;
        check_state_abi(&gc);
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
        let gc = lower(&module, None).unwrap().wasm;
        check_state_abi(&gc);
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
        assert_eq!(
            effects(&module, &imports.functions).unwrap().direct,
            [Context::STATE, Context::PURE, Context::STATE, Context::PURE, Context::PURE, Context::BOTH]
        );
        let gc = lower(&module, None).unwrap().wasm;
        check_state_abi(&gc);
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
            assert!(lower(&module, None).is_err());
        }
    }
}
