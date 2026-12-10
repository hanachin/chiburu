//! Give specializations one body and pass the varying operands in a small frame.
//! The private slots and frames go between the reserved ABI area and the heap.
use super::{read, Module, Result};
#[path = "frame.rs"]
mod frame;
use frame::{Column, Encoding};
use crate::wasm_compact::binary::{indexed, push_leb, push_vec, type_entry, type_id, Signature};
use indexmap::IndexMap;
use serde::Serialize;
use std::collections::{BTreeMap, HashMap};
use wasmparser::{DataKind, ExternalKind, FunctionBody, Operator, Parser, Payload, ValType};

const PAGE_SIZE: usize = 65_536;
const GLOBAL_ZERO: &[u8] = &[0x7f, 1, 0x41, 0, 0x0b];

#[derive(Serialize)]
pub(super) struct Report {
    input_bytes: usize,
    output_bytes: usize,
    shared_bodies: usize,
    specialized_entries: usize,
    indirect_callees: usize,
    direct_family_columns: usize,
    dispatch_targets: usize,
    dispatch_functions: usize,
    private_global_slots: usize,
    operand_data_bytes: usize,
    operand_slots: usize,
    #[serde(skip_serializing_if = "is_zero")]
    literal_columns: usize,
    #[serde(skip_serializing_if = "is_zero")]
    computed_columns: usize,
    #[serde(skip_serializing_if = "is_zero")]
    reused_columns: usize,
    #[serde(skip_serializing_if = "is_zero")]
    shared_table_bytes: usize,
    #[serde(skip_serializing_if = "is_zero")]
    row_context_width: usize,
    reserved_memory_bytes: usize,
    initial_memory_pages_before: usize,
    initial_memory_pages_after: usize,
    maximum_memory_pages_after: usize,
}

fn is_zero(value: &usize) -> bool {
    *value == 0
}

fn i32_const(out: &mut Vec<u8>, value: usize) {
    integer(out, 0x41, i64::from(value as i32));
}

fn integer(out: &mut Vec<u8>, opcode: u8, mut value: i64) {
    out.push(opcode);
    loop {
        let byte = (value & 127) as u8;
        value >>= 7;
        if (value == 0 && byte & 64 == 0) || (value == -1 && byte & 64 != 0) {
            out.push(byte);
            return;
        }
        out.push(byte | 128);
    }
}

fn init(expr: wasmparser::ConstExpr<'_>) -> Option<usize> {
    let mut ops = expr.get_operators_reader();
    let Operator::I32Const { value } = ops.read().ok()? else { return None };
    if value < 0 || !matches!(ops.read().ok()?, Operator::End) || !ops.eof() {
        return None;
    }
    Some(value as usize)
}

struct Memory {
    allocator: usize,
    heap: usize,
    start: usize,
    initial: usize,
    maximum: usize,
    data: Vec<std::ops::Range<usize>>,
}

fn allocator_shape(module: &[u8], body: &FunctionBody<'_>) -> Result<Option<(usize, Vec<u8>)>> {
    let mut ops = read(body.get_operators_reader())?;
    let mut shape = module[body.range().start as usize..ops.original_position() as usize].to_vec();
    let mut heap = None;
    while !ops.eof() {
        let start = ops.original_position() as usize;
        let op = read(ops.read())?;
        match op {
            Operator::GlobalGet { global_index } | Operator::GlobalSet { global_index } => {
                if heap.replace(global_index).is_some_and(|index| index != global_index) {
                    return Ok(None);
                }
                indexed(&mut shape, module[start], 0);
            }
            _ => shape.extend_from_slice(&module[start..ops.original_position() as usize]),
        }
    }
    Ok(heap.map(|index| (index as usize, shape)))
}

fn memory(module: &Module<'_>) -> Result<Option<Memory>> {
    let Some(allocator) = module.exports.iter().find_map(|export| {
        (export.name == "alloc_input" && export.kind == ExternalKind::Func)
            .then(|| (export.index as usize).checked_sub(module.imports)).flatten()
    }) else { return Ok(None) };
    if !module.exports.iter().any(|export| {
        export.name == "memory" && export.kind == ExternalKind::Memory && export.index == 0
    }) {
        return Ok(None);
    }

    // Reserve the new frame area only for the native bump allocator. Other
    // Wasm modules may allocate in or make assumptions about this address range.
    let Some((heap, shape)) = allocator_shape(module.bytes, &module.bodies[allocator])? else {
        return Ok(None);
    };
    let template = include_str!("../scalar_runtime.wat").split("\n(func $truth ").next().unwrap();
    let reference = wat::parse_str(format!(
        "(module (memory 1 1024) (global $heap (mut i32) (i32.const 8)) {template})"
    )).map_err(|error| error.to_string())?;
    let mut reference_shape = None;
    for payload in Parser::new(0).parse_all(&reference) {
        if let Payload::CodeSectionEntry(body) = read(payload)? {
            reference_shape = allocator_shape(&reference, &body)?.map(|(_, shape)| shape);
            break;
        }
    }
    if reference_shape.as_ref() != Some(&shape)
        || module.exports.iter().any(|export| export.kind == ExternalKind::Global && export.index as usize == heap)
    {
        return Ok(None);
    }

    let global = module.globals[heap].clone();
    let bytes = &module.bytes[global.clone()];
    if !bytes.starts_with(&[0x7f, 1]) {
        return Ok(None);
    }
    let expr = wasmparser::ConstExpr::new(wasmparser::BinaryReader::new(
        &bytes[2..], global.start as u64 + 2,
    ));
    let Some(start) = init(expr).filter(|start| *start > 0) else { return Ok(None) };
    let mut limits = None;
    let mut data = Vec::new();
    for payload in Parser::new(0).parse_all(module.bytes) {
        match read(payload)? {
            Payload::MemorySection(reader) if reader.count() == 1 => {
                let ty = read(reader.into_iter().next().unwrap())?;
                if ty.memory64 || ty.shared || ty.page_size_log2.is_some() {
                    return Ok(None);
                }
                limits = ty.maximum.map(|max| (ty.initial as usize, max as usize));
            }
            Payload::DataSection(reader) => {
                let mut entries = reader.into_iter();
                loop {
                    let begin = entries.original_position() as usize;
                    let Some(entry) = entries.next() else { break };
                    let entry = read(entry)?;
                    let DataKind::Active { memory_index: 0, offset_expr } = entry.kind else {
                        return Ok(None);
                    };
                    if init(offset_expr).is_none_or(|offset| offset + entry.data.len() > start) {
                        return Ok(None);
                    }
                    data.push(begin..entries.original_position() as usize);
                }
            }
            _ => (),
        }
    }
    let Some((initial, 1024)) = limits else { return Ok(None) };
    if start > initial * PAGE_SIZE {
        return Ok(None);
    }
    Ok(Some(Memory { allocator, heap, start, initial, maximum: 1024, data }))
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum Kind {
    Callee(u32),
    Read,
    Write,
    I32,
    I64,
}

impl Kind {
    fn opcode(self) -> u8 {
        match self {
            Self::Callee(_) => 0x10,
            Self::Read => 0x23,
            Self::Write => 0x24,
            Self::I32 => 0x41,
            Self::I64 => 0x42,
        }
    }

    fn storage(self) -> Self {
        match self {
            Self::Callee(_) => Self::Callee(0),
            Self::Write => Self::Read,
            _ => self,
        }
    }

    fn literal(self) -> bool {
        matches!(self, Self::I32 | Self::I64)
    }
}

struct Member {
    function: usize,
    operands: Vec<u64>,
}

#[derive(Default)]
struct Family {
    kinds: Vec<Kind>,
    members: Vec<Member>,
}

#[derive(Clone, Copy)]
enum Field {
    Fixed,
    Frame(usize),
}

struct Plan {
    signature: usize,
    family: Family,
    fields: Vec<Field>,
    columns: Vec<usize>,
    literals: bool,
}

fn operand(
    op: &Operator<'_>, module: &Module<'_>, eligible: &[bool], literals: bool,
) -> Option<(Kind, u64)> {
    match *op {
        Operator::Call { function_index } => {
            let index = function_index as usize;
            let ty = index.checked_sub(module.imports).map_or_else(
                || module.imported_signatures[index],
                |defined| module.signatures[defined],
            );
            Some((Kind::Callee(ty), u64::from(function_index)))
        }
        Operator::GlobalGet { global_index } if eligible[global_index as usize] => {
            Some((Kind::Read, u64::from(global_index)))
        }
        Operator::GlobalSet { global_index } if eligible[global_index as usize] => {
            Some((Kind::Write, u64::from(global_index)))
        }
        Operator::I32Const { value } if literals => Some((Kind::I32, u64::from(value as u32))),
        Operator::I64Const { value } if literals => Some((Kind::I64, value as u64)),
        _ => None,
    }
}

fn host_bounds_template() -> Result<Vec<u8>> {
    let source = include_str!("../host_frames.wat");
    let wasm = wat::parse_str(format!("(module (memory 1) {source})"))
        .map_err(|error| error.to_string())?;
    for payload in Parser::new(0).parse_all(&wasm) {
        if let Payload::CodeSectionEntry(body) = read(payload)? {
            return Ok(body.as_bytes().to_vec());
        }
    }
    Err("missing native host bounds check".into())
}

fn collect(
    module: &Module<'_>, eligible: &[bool], memory: &Memory, literals: bool, claimed: &[bool],
) -> Result<Vec<Plan>> {
    let host_bounds = host_bounds_template()?;
    let mut public = vec![false; module.bodies.len()];
    for export in &module.exports {
        if export.kind == ExternalKind::Func && export.index as usize >= module.imports {
            public[export.index as usize - module.imports] = true;
        }
    }
    let mut groups = IndexMap::<(usize, Vec<u8>), Family>::new();
    for (function, body) in module.bodies.iter().enumerate() {
        let mut ops = read(body.get_operators_reader())?;
        let start = ops.original_position() as usize;
        let declarations = &module.bytes[body.range().start as usize..start];
        let signature = module.signatures[function] as usize;
        let allocator = function == memory.allocator;
        let candidate = !public[function] && !allocator && body.as_bytes().len() >= 24
            && !claimed.get(function).copied().unwrap_or(false);
        let bounds_check = function + module.imports == module.entry || body.as_bytes() == host_bounds;
        let mut shape = Vec::new();
        push_vec(&mut shape, declarations);
        let mut kinds = Vec::new();
        let mut operands = Vec::new();
        while !ops.eof() {
            let start = ops.original_position() as usize;
            let op = read(ops.read())?;
            if matches!(op, Operator::ReturnCall { .. } | Operator::RefFunc { .. }
                | Operator::ReturnCallIndirect { .. } | Operator::CallIndirect { .. }
                | Operator::CallRef { .. } | Operator::ReturnCallRef { .. })
            {
                return Ok(Vec::new());
            }
            if !allocator
                && (matches!(op, Operator::GlobalGet { global_index } | Operator::GlobalSet { global_index }
                    if global_index as usize == memory.heap)
                    || matches!(op, Operator::MemoryGrow { .. })
                    || matches!(op, Operator::MemorySize { .. } if !bounds_check))
            {
                return Ok(Vec::new());
            }
            if !candidate {
                continue;
            }
            if let Some((kind, value)) = operand(&op, module, eligible, literals) {
                shape.extend_from_slice(&[0, kind.opcode()]);
                if let Kind::Callee(ty) = kind {
                    push_leb(&mut shape, ty as usize);
                }
                kinds.push(kind);
                operands.push(value);
            } else {
                push_vec(&mut shape, &module.bytes[start..ops.original_position() as usize]);
            }
        }
        if !operands.is_empty() {
            let family = groups.entry((signature, shape)).or_insert_with(|| Family {
                kinds, members: Vec::new(),
            });
            family.members.push(Member { function, operands });
        }
    }

    let mut plans = Vec::new();
    for ((signature, _), family) in groups {
        if family.members.len() < 2 {
            continue;
        }
        let mut columns = Vec::new();
        let mut seen = HashMap::new();
        let mut fields = Vec::new();
        for (column, kind) in family.kinds.iter().enumerate() {
            let values: Vec<_> = family.members.iter().map(|row| row.operands[column]).collect();
            if values.iter().all(|value| *value == values[0]) {
                fields.push(Field::Fixed);
            } else {
                // A slot often occurs both as a read and a write. Store its
                // address once, keeping the value access at its original site.
                let slot = *seen.entry((kind.storage(), values)).or_insert_with(|| {
                    columns.push(column);
                    columns.len() - 1
                });
                fields.push(Field::Frame(slot));
            }
        }
        if columns.is_empty() {
            continue;
        }

        let body = |index: usize| module.bodies[index].as_bytes().len();
        let old: usize = family.members.iter().map(|member| body(member.function) + 2).sum();
        let params = module.types[signature].params().len();
        let adapter = 11 + params * 2 + columns.len() * 4;
        let helper = body(family.members[0].function)
            + fields.iter().filter(|field| matches!(field, Field::Frame(_))).count() * 8;
        if old > adapter * family.members.len() + helper + 32 {
            plans.push(Plan { signature, family, fields, columns, literals });
        }
    }
    Ok(plans)
}

fn load(out: &mut Vec<u8>, width: usize, offset: usize) {
    let (opcode, align) = match width {
        1 => (0x2d, 0),
        2 => (0x2f, 0),
        4 => (0x28, 0),
        _ => unreachable!(),
    };
    out.extend_from_slice(&[opcode, align]);
    push_leb(out, offset);
}

struct Globals {
    ids: Vec<usize>,
    slots: Vec<Option<usize>>,
    writer: usize,
}

impl Globals {
    fn address(&self, out: &mut Vec<u8>, id: usize) {
        i32_const(out, self.slots[id].unwrap());
    }

    fn access(&self, out: &mut Vec<u8>, id: usize, write: bool) {
        if self.slots[id].is_some() {
            self.address(out, id);
            self.access_address(out, write);
        } else {
            indexed(out, if write { 0x24 } else { 0x23 }, self.ids[id]);
        }
    }

    fn access_address(&self, out: &mut Vec<u8>, write: bool) {
        if write {
            indexed(out, 0x10, self.writer);
        } else {
            load(out, 4, 0);
        }
    }
}

pub(super) fn type_byte(ty: ValType) -> u8 {
    match ty {
        ValType::I32 => 0x7f,
        ValType::I64 => 0x7e,
        ValType::F32 => 0x7d,
        ValType::F64 => 0x7c,
        ValType::V128 => 0x7b,
        ValType::Ref(_) => unreachable!(),
    }
}

#[derive(Clone, Copy)]
struct Variant {
    family: usize,
    row: usize,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Route {
    Slot,
    Literal,
    Plain,
    Family(usize),
    Dispatch(u32),
}

struct Frame {
    base: usize,
    stride: usize,
    columns: Vec<Column>,
}

impl Frame {
    fn address(&self, out: &mut Vec<u8>) {
        if self.stride != 1 {
            i32_const(out, self.stride);
            out.push(0x6c); // i32.mul
        }
        i32_const(out, self.base);
        out.push(0x6a); // i32.add
    }
}

struct Calls<'a> {
    variants: &'a [Option<Variant>],
    ids: &'a [usize],
    frames: &'a [Frame],
    family_start: usize,
    dispatchers: &'a IndexMap<u32, usize>,
    indexed_rows: bool,
}

impl Calls<'_> {
    fn context(&self, variant: Variant) -> usize {
        if self.indexed_rows {
            return variant.row;
        }
        let frame = &self.frames[variant.family];
        frame.base + frame.stride * variant.row
    }

    fn direct(&self, out: &mut Vec<u8>, target: usize) {
        if let Some(variant) = self.variants[target] {
            i32_const(out, self.context(variant));
            indexed(out, 0x10, self.family_start + variant.family);
        } else {
            indexed(out, 0x10, self.ids[target]);
        }
    }

    fn routed(&self, out: &mut Vec<u8>, route: Route, signature: u32) {
        match route {
            Route::Family(family) => {
                if !self.indexed_rows {
                    self.frames[family].address(out);
                }
                indexed(out, 0x10, self.family_start + family);
            }
            Route::Plain => indirect(out, signature as usize),
            Route::Dispatch(ty) => indexed(out, 0x10, self.dispatchers[&ty]),
            Route::Slot | Route::Literal => unreachable!("call operand must have a route"),
        }
    }
}

fn indirect(out: &mut Vec<u8>, signature: usize) {
    indexed(out, 0x11, signature);
    out.push(0);
}

fn route(plan: &Plan, column: usize, variants: &[Option<Variant>]) -> Route {
    let kind = plan.family.kinds[column];
    let Kind::Callee(signature) = kind else {
        return if kind.literal() { Route::Literal } else { Route::Slot };
    };
    let mut families = plan.family.members.iter().map(|member| {
        variants[member.operands[column] as usize].map(|target| target.family)
    });
    let first = families.next().unwrap();
    if families.all(|family| family == first) {
        first.map_or(Route::Plain, Route::Family)
    } else {
        Route::Dispatch(signature)
    }
}

fn frame_signature(types: &mut Vec<Signature>, original: usize) -> usize {
    let mut signature = types[original].clone();
    signature.0.push(0x7f);
    type_id(types, signature)
}

// The token is a raw table index or a reference to an instance of a shared
// body. A shared instance supplies its frame as the last Wasm argument.
fn dispatch_body(
    signature: usize, extended: usize, params: usize, plain: usize, registry: usize,
    index_width: usize, context_width: usize,
) -> Vec<u8> {
    let token = params;
    let record = params + 1;
    let mut out = vec![1, 1, 0x7f]; // one i32 local
    indexed(&mut out, 0x20, token);
    i32_const(&mut out, plain);
    out.extend_from_slice(&[0x49, 0x04, 0x40]); // i32.lt_u, if with no result
    for local in 0..params {
        indexed(&mut out, 0x20, local);
    }
    indexed(&mut out, 0x20, token);
    indirect(&mut out, signature);
    out.extend_from_slice(&[0x0f, 0x0b]); // return, end if

    indexed(&mut out, 0x20, token);
    i32_const(&mut out, plain);
    out.push(0x6b); // i32.sub
    i32_const(&mut out, index_width + context_width);
    out.push(0x6c); // i32.mul
    i32_const(&mut out, registry);
    out.push(0x6a); // i32.add
    indexed(&mut out, 0x21, record);
    for local in 0..params {
        indexed(&mut out, 0x20, local);
    }
    indexed(&mut out, 0x20, record);
    load(&mut out, context_width, index_width);
    indexed(&mut out, 0x20, record);
    load(&mut out, index_width, 0); // table index
    indirect(&mut out, extended);
    out.push(0x0b);
    out
}

fn frame_body(
    module: &Module<'_>,
    plan: &Plan,
    frame: &Frame,
    routes: &[Route],
    eligible: &[bool],
    globals: &Globals,
    calls: &Calls<'_>,
) -> Result<Vec<u8>> {
    use Operator::*;
    let body = &module.bodies[plan.family.members[0].function];
    let context = module.types[plan.signature].params().len();
    let mut ops = read(body.get_operators_reader())?;
    let operators_start = ops.original_position() as usize;
    let mut output = Vec::new();
    let address = if calls.indexed_rows && frame.stride != 0 {
        let locals = read(body.get_locals_reader())?;
        push_leb(&mut output, locals.get_count() as usize + 1);
        output.extend_from_slice(&module.bytes[locals.original_position() as usize..operators_start]);
        output.extend_from_slice(&[1, 0x7f]); // append the computed address
        let mut address = context + 1;
        for entry in locals {
            address += read(entry)?.0 as usize;
        }
        indexed(&mut output, 0x20, context);
        frame.address(&mut output);
        indexed(&mut output, 0x21, address);
        address
    } else {
        output.extend_from_slice(&module.bytes[body.range().start as usize..operators_start]);
        context
    };
    let mut field = plan.fields.iter();
    while !ops.eof() {
        let start = ops.original_position() as usize;
        let op = read(ops.read())?;
        if let Some((kind, _)) = operand(&op, module, eligible, plan.literals) {
            if let Field::Frame(index) = *field.next().unwrap() {
                frame.columns[index].read(&mut output, context, address);
                match kind {
                    Kind::Callee(signature) => calls.routed(&mut output, routes[index], signature),
                    Kind::Read => globals.access_address(&mut output, false),
                    Kind::Write => globals.access_address(&mut output, true),
                    Kind::I32 | Kind::I64 => (),
                }
                continue;
            }
        }
        match op {
            Call { function_index } => calls.direct(&mut output, function_index as usize),
            LocalGet { local_index } | LocalSet { local_index } | LocalTee { local_index }
                if local_index as usize >= context => {
                indexed(&mut output, module.bytes[start], local_index as usize + 1);
            }
            GlobalGet { global_index } | GlobalSet { global_index } => {
                globals.access(&mut output, global_index as usize, module.bytes[start] == 0x24);
            }
            _ => output.extend_from_slice(&module.bytes[start..ops.original_position() as usize]),
        }
    }
    Ok(output)
}

fn fixed_body(
    module: &Module<'_>,
    body: &FunctionBody<'_>,
    globals: &Globals,
    calls: &Calls<'_>,
    heap_limit: Option<(usize, usize)>,
    out: &mut Vec<u8>,
) -> Result<()> {
    let mut ops = read(body.get_operators_reader())?;
    let mut start = body.range().start as usize;
    while !ops.eof() {
        let offset = ops.original_position() as usize;
        match read(ops.read())? {
            Operator::Call { function_index } => {
                out.extend_from_slice(&module.bytes[start..offset]);
                calls.direct(out, function_index as usize);
            }
            Operator::GlobalGet { global_index } | Operator::GlobalSet { global_index } => {
                out.extend_from_slice(&module.bytes[start..offset]);
                globals.access(out, global_index as usize, module.bytes[offset] == 0x24);
            }
            Operator::I32Const { value } if heap_limit.is_some_and(|(old, _)| value as usize == old) => {
                out.extend_from_slice(&module.bytes[start..offset]);
                i32_const(out, heap_limit.unwrap().1);
            }
            _ => continue,
        }
        start = ops.original_position() as usize;
    }
    out.extend_from_slice(&module.bytes[start..body.range().end as usize]);
    Ok(())
}

pub(super) fn share(
    module: &Module<'_>, literals: bool, indexed_rows: bool, pack_tables: bool,
) -> Result<Option<(Vec<u8>, Report)>> {
    let Some(memory) = memory(module)? else { return Ok(None) };
    let mut eligible: Vec<_> = module.globals.iter()
        .map(|range| &module.bytes[range.clone()] == GLOBAL_ZERO).collect();
    for export in &module.exports {
        if export.kind == ExternalKind::Global {
            eligible[export.index as usize] = false;
        }
    }
    eligible[memory.heap] = false;
    let mut plans = collect(module, &eligible, &memory, literals, &[])?;
    if literals {
        let mut claimed = vec![false; module.bodies.len()];
        for member in plans.iter().flat_map(|plan| &plan.family.members) {
            claimed[member.function] = true;
        }
        // Some families are profitable only when literals remain in the
        // shape. Keep those exact groups among the unclaimed bodies.
        plans.extend(collect(module, &eligible, &memory, false, &claimed)?);
    }
    if plans.is_empty() {
        return Ok(None);
    }

    let mut variants = vec![None; module.imports + module.bodies.len()];
    for (family, plan) in plans.iter().enumerate() {
        for (row, member) in plan.family.members.iter().enumerate() {
            variants[module.imports + member.function] = Some(Variant { family, row });
        }
    }
    let mut ids: Vec<_> = (0..module.imports).collect();
    let mut functions = Vec::new();
    for (old, &signature) in module.signatures.iter().enumerate() {
        if variants[module.imports + old].is_none() {
            ids.push(module.imports + functions.len());
            functions.push(signature as usize);
        } else {
            ids.push(usize::MAX);
        }
    }
    let writer = module.imports + functions.len();
    let family_start = writer + 1;
    let mut globals = Globals {
        ids: vec![usize::MAX; module.globals.len()],
        slots: vec![None; module.globals.len()],
        writer,
    };
    let route_map: Vec<Vec<_>> = plans.iter().map(|plan| {
        plan.columns.iter().map(|&column| route(plan, column, &variants)).collect()
    }).collect();
    let mut plain_table = IndexMap::new();
    let mut family_table = IndexMap::new();
    let mut dispatch_targets = IndexMap::new();
    let mut dispatchers = IndexMap::new();
    let mut next = memory.start.next_multiple_of(8);
    for (plan, routes) in plans.iter().zip(&route_map) {
        for (&column, &route) in plan.columns.iter().zip(routes) {
            if matches!(route, Route::Family(_) | Route::Literal) {
                continue;
            }
            if let Route::Dispatch(ty) = route {
                let id = family_start + plans.len() + dispatchers.len();
                dispatchers.entry(ty).or_insert(id);
            }
            for member in &plan.family.members {
                let value = member.operands[column] as usize;
                if route == Route::Slot {
                    if globals.slots[value].is_none() {
                        globals.slots[value] = Some(next);
                        next += 4;
                    }
                } else if let Some(variant) = variants[value] {
                    let index = family_table.len();
                    family_table.entry(variant.family).or_insert(index);
                    let id = dispatch_targets.len();
                    dispatch_targets.entry(value).or_insert(id);
                } else {
                    let index = plain_table.len();
                    plain_table.entry(value).or_insert(index);
                }
            }
        }
    }

    let mut types: Vec<Signature> = module.types.iter().map(|ty| (
        ty.params().iter().copied().map(type_byte).collect(),
        ty.results().iter().copied().map(type_byte).collect(),
    )).collect();
    functions.push(type_id(&mut types, (vec![0x7f, 0x7f], Vec::new())));
    // The first operand is the value already on the stack, then its address.
    let mut helpers = vec![vec![0, 0x20, 1, 0x20, 0, 0x36, 2, 0, 0x0b]];
    let table_count = plain_table.len() + family_table.len();
    let index_width = if table_count <= 256 { 1 } else if table_count <= 65_536 { 2 } else { 4 };
    let greatest_row = dispatch_targets.keys().map(|&target| variants[target].unwrap().row).max().unwrap_or(0);
    let context_width = if !indexed_rows {
        4
    } else if greatest_row <= u8::MAX as usize {
        1
    } else if greatest_row <= u16::MAX as usize {
        2
    } else {
        4
    };
    let record_width = index_width + context_width;
    let dispatch_bytes = dispatch_targets.len() * record_width;
    let mut data = vec![0; dispatch_bytes];
    let mut operands = 0;
    let mut frames = Vec::with_capacity(plans.len());
    let mut adapters = 0;
    let mut computed_columns = 0;
    let mut reused_columns = 0;
    let mut table_ranges = Vec::with_capacity(plans.len());
    for (plan, routes) in plans.iter().zip(&route_map) {
        functions.push(frame_signature(&mut types, plan.signature));
        let values: Vec<Vec<u64>> = plan.columns.iter().zip(routes).map(|(&column, &route)| {
            plan.family.members.iter().map(|member| {
                let operand = member.operands[column];
                if route == Route::Literal {
                    return operand;
                }
                let value = operand as usize;
                (match route {
                    Route::Slot => globals.slots[value].unwrap(),
                    Route::Plain => plain_table[&value],
                    Route::Family(_) => variants[value].unwrap().row,
                    Route::Dispatch(_) if variants[value].is_some() =>
                        plain_table.len() + dispatch_targets[&value],
                    Route::Dispatch(_) => plain_table[&value],
                    Route::Literal => unreachable!(),
                }) as u64
            }).collect()
        }).collect();
        let start = data.len();
        let mut uses = vec![0; values.len()];
        for field in &plan.fields {
            if let Field::Frame(index) = *field {
                uses[index] += 1;
            }
        }
        let wide = plan.columns.iter().map(|&index| plan.family.kinds[index] == Kind::I64);
        let encoding = Encoding::append(values, wide, &uses, indexed_rows, &mut data);
        computed_columns += encoding.affine;
        reused_columns += encoding.reused;
        operands += (encoding.columns.len() - encoding.affine - encoding.reused) * plan.family.members.len();
        adapters += plan.family.members.len();
        table_ranges.push(start..data.len());
        frames.push(Frame { base: next + start, stride: encoding.stride, columns: encoding.columns });
        helpers.push(Vec::new());
    }
    let unpacked_bytes = data.len();
    if pack_tables {
        for (frame, offset) in frames.iter_mut().zip(frame::pack_tables(&mut data, dispatch_bytes, &table_ranges)) {
            frame.base = next + offset;
        }
    }
    for &signature in dispatchers.keys() {
        let extended = frame_signature(&mut types, signature as usize);
        functions.push(extended);
        helpers.push(dispatch_body(
            signature as usize, extended, types[signature as usize].0.len(), plain_table.len(), next,
            index_width, context_width,
        ));
    }
    let calls = Calls {
        variants: &variants, ids: &ids, frames: &frames, family_start,
        dispatchers: &dispatchers, indexed_rows,
    };
    for (&target, &record) in &dispatch_targets {
        let variant = variants[target].unwrap();
        let table_index = (plain_table.len() + family_table[&variant.family]) as u32;
        let context = calls.context(variant) as u32;
        let start = record * record_width;
        data[start..start + index_width].copy_from_slice(&table_index.to_le_bytes()[..index_width]);
        data[start + index_width..start + record_width]
            .copy_from_slice(&context.to_le_bytes()[..context_width]);
    }
    let table: Vec<_> = plain_table.keys().map(|&function| ids[function])
        .chain(family_table.keys().map(|&family| family_start + family)).collect();

    let new_heap = (next + data.len()).next_multiple_of(8);
    if new_heap >= memory.maximum * PAGE_SIZE {
        return Ok(None);
    }
    let new_pages = memory.initial.max(new_heap.div_ceil(PAGE_SIZE));
    let old_limit = memory.maximum * PAGE_SIZE;
    // Keep the original capacity for allocations, excluding private storage.
    let new_limit = old_limit + (new_heap - memory.start);
    let new_maximum = new_limit.div_ceil(PAGE_SIZE);
    let mut global_section = Vec::new();
    let retained = globals.slots.iter().filter(|slot| slot.is_none()).count();
    push_leb(&mut global_section, retained);
    let mut id = 0;
    for (i, range) in module.globals.iter().enumerate() {
        if globals.slots[i].is_some() {
            continue;
        }
        globals.ids[i] = id;
        id += 1;
        if i == memory.heap {
            global_section.extend_from_slice(&[0x7f, 1]);
            i32_const(&mut global_section, new_heap);
            global_section.push(0x0b);
        } else {
            global_section.extend_from_slice(&module.bytes[range.clone()]);
        }
    }

    for (family, plan) in plans.iter().enumerate() {
        helpers[family + 1] = frame_body(
            module, plan, &frames[family], &route_map[family], &eligible, &globals, &calls,
        )?;
    }

    let mut type_section = Vec::new();
    push_leb(&mut type_section, types.len());
    for ty in &types {
        type_entry(&mut type_section, ty);
    }
    let mut function_section = Vec::new();
    push_leb(&mut function_section, functions.len());
    for &signature in &functions {
        push_leb(&mut function_section, signature);
    }
    let mut memory_section = vec![1, 1];
    push_leb(&mut memory_section, new_pages);
    push_leb(&mut memory_section, new_maximum);
    let mut exports = Vec::new();
    push_leb(&mut exports, module.exports.len());
    for export in &module.exports {
        push_vec(&mut exports, export.name.as_bytes());
        let index = export.index as usize;
        match export.kind {
            ExternalKind::Func => indexed(&mut exports, 0, ids[index]),
            ExternalKind::Memory => indexed(&mut exports, 2, index),
            ExternalKind::Global => indexed(&mut exports, 3, globals.ids[index]),
            _ => return Err("unsupported export in shared body module".into()),
        }
    }
    let mut table_section = vec![1, 0x70, 1];
    push_leb(&mut table_section, table.len());
    push_leb(&mut table_section, table.len());
    let mut elements = vec![1, 0, 0x41, 0, 0x0b];
    push_leb(&mut elements, table.len());
    for &function in &table {
        push_leb(&mut elements, function);
    }
    let mut code = Vec::new();
    push_leb(&mut code, functions.len());
    let mut body = Vec::new();
    for (index, original) in module.bodies.iter().enumerate() {
        if variants[module.imports + index].is_some() {
            continue;
        }
        body.clear();
        let limit = (index == memory.allocator).then_some((old_limit, new_limit));
        fixed_body(module, original, &globals, &calls, limit, &mut body)?;
        push_vec(&mut code, &body);
    }
    for helper in helpers {
        push_vec(&mut code, &helper);
    }
    let mut data_section = Vec::new();
    let mut data_count = Vec::new();
    push_leb(&mut data_count, memory.data.len() + 1);
    data_section.extend_from_slice(&data_count);
    for range in memory.data {
        data_section.extend_from_slice(&module.bytes[range]);
    }
    data_section.push(0);
    i32_const(&mut data_section, next);
    data_section.push(0x0b);
    push_vec(&mut data_section, &data);

    let sections = BTreeMap::from([
        (1, type_section), (3, function_section), (4, table_section),
        (5, memory_section), (6, global_section), (7, exports), (9, elements),
        (10, code), (11, data_section), (12, data_count),
    ]);
    let mut output = module.bytes[..8].to_vec();
    for id in [1, 2, 3, 4, 5, 6, 7, 9, 12, 10, 11] {
        if ((id == 4 || id == 9) && table.is_empty())
            || (id == 12 && module.sections[12].is_none()) {
            continue;
        }
        if let Some(section) = sections.get(&id).map(Vec::as_slice).or(module.sections[id]) {
            indexed(&mut output, id as u8, section.len());
            output.extend_from_slice(section);
        }
    }
    let report = Report {
        input_bytes: module.bytes.len(),
        output_bytes: output.len(),
        shared_bodies: plans.len(),
        specialized_entries: adapters,
        indirect_callees: table.len(),
        direct_family_columns: route_map.iter().flatten().filter(|route| matches!(route, Route::Family(_))).count(),
        dispatch_targets: dispatch_targets.len(),
        dispatch_functions: dispatchers.len(),
        private_global_slots: globals.slots.len() - retained,
        operand_data_bytes: data.len(),
        operand_slots: operands,
        literal_columns: route_map.iter().flatten().filter(|&&route| route == Route::Literal).count(),
        computed_columns,
        reused_columns,
        shared_table_bytes: unpacked_bytes - data.len(),
        row_context_width: if indexed_rows { context_width } else { 0 },
        reserved_memory_bytes: new_heap - memory.start,
        initial_memory_pages_before: memory.initial,
        initial_memory_pages_after: new_pages,
        maximum_memory_pages_after: new_maximum,
    };
    Ok(Some((output, report)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shares_typed_calls_to_specializations_and_plain_targets() {
        let allocator = include_str!("../scalar_runtime.wat").split("\n(func $truth ").next().unwrap();
        let mut input = format!(
            r#"(module (memory (export "memory") 1 1024)
               (global $heap (mut i32) (i32.const 256))
               (data (i32.const 0) "Ruby") {allocator}
               (func $plain (param i32) (result i32 i32) (i32.const 50) (local.get 0))"#
        );
        for i in 0..8 {
            input.push_str(&format!(
                "(global $value{i} (mut i32) (i32.const 0))
                 (func $leaf{i} (param i32) (result i32 i32)"
            ));
            let step = format!("(global.set $value{i} (i32.add (global.get $value{i}) (local.get 0)))");
            input.push_str(&step.repeat(64));
            input.push_str(&format!("(global.get $value{i}) (local.get 0))"));
        }
        for group in ["direct", "mixed"] {
            for i in 0..8 {
                let target = if group == "mixed" && i % 2 == 1 {
                    "$plain".to_owned()
                } else {
                    format!("$leaf{i}")
                };
                input.push_str(&format!("(func ${group}{i} (param i32) (result i32)"));
                let step = format!("(call {target} (local.get 0)) (drop) (drop)");
                input.push_str(&step.repeat(if group == "direct" { 42 } else { 39 }));
                input.push_str(&format!("(call {target} (local.get 0)) (drop))"));
            }
        }
        input.push_str(r#"(func (export "wit_call") (result i32 i32 i32 i32)
            (call $direct0 (i32.const 1)) (call $direct1 (i32.const 2))
            (call $mixed2 (i32.const 3)) (call $mixed3 (i32.const 4))))"#);
        let input = wat::parse_str(input).unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let module = Module::parse(&input).unwrap();
        let (output, report) = share(&module, false, false, false).unwrap().unwrap();
        read(super::super::validator().validate_all(&output)).unwrap();
        assert!(output.len() < input.len());
        assert_eq!(report.specialized_entries, 24);
        assert_eq!(report.shared_bodies, 3);
        assert_eq!(report.direct_family_columns, 1);
        assert_eq!(report.dispatch_functions, 1);
        assert_eq!(report.dispatch_targets, 4);
        assert_eq!(report.indirect_callees, 2);
        let (indexed, rows) = share(&module, false, true, false).unwrap().unwrap();
        read(super::super::validator().validate_all(&indexed)).unwrap();
        assert!(rows.computed_columns > 0);
        assert_eq!(rows.row_context_width, 1);
        assert!(rows.operand_data_bytes < report.operand_data_bytes);
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("family-routes-input.wasm"), input).unwrap();
            std::fs::write(directory.join("family-routes-output.wasm"), output).unwrap();
            std::fs::write(directory.join("family-routes-indexed.wasm"), indexed).unwrap();
        }
    }

    #[test]
    fn shares_bodies_with_distinct_state_and_typed_callees() {
        let allocator = include_str!("../scalar_runtime.wat").split("\n(func $truth ").next().unwrap();
        let host_bounds = include_str!("../host_frames.wat");
        let step = |name, slot, target| {
            let statement = format!(
                "(global.set ${slot} (i32.add (call ${target} (global.get ${slot})) (local.get 1)))"
            );
            format!("(func ${name} (param i32) (result i32) (local i32)
                (local.set 1 (local.get 0)) {} (global.get ${slot}))", statement.repeat(64))
        };
        let variants = [
            ("first", "left", "one"), ("second", "right", "two"),
            ("third", "middle", "one"), ("fourth", "top", "two"), ("fifth", "bottom", "one"),
        ];
        let steps: String = variants.iter().map(|&(name, slot, target)| step(name, slot, target)).collect();
        let slots: String = variants.iter().map(|&(_, slot, _)|
            format!("(global ${slot} (mut i32) (i32.const 0))")
        ).collect();
        let input = wat::parse_str(format!(r#"(module
            (memory (export "memory") 1 1024)
            (global $heap (mut i32) (i32.const 256))
            {slots}
            (global $published (export "published") (mut i32) (i32.const 0))
            (data (i32.const 0) "Ruby")
            {allocator}
            {host_bounds}
            (func $one (param i32) (result i32) (i32.add (local.get 0) (i32.const 1)))
            (func $two (param i32) (result i32) (i32.add (local.get 0) (i32.const 2)))
            {steps}
            (func (export "wit_call") (result i32 i32 i32 i32 i32 i32)
                (drop (call $host_reply_in_bounds (i32.const 0) (i32.const 0) (i32.const 4)))
                (call $first (i32.const 3)) (call $second (i32.const 4)) (call $first (i32.const 3))
                (call $third (i32.const 3)) (call $fourth (i32.const 4)) (call $fifth (i32.const 3))))"#)).unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let module = Module::parse(&input).unwrap();
        let (output, report) = share(&module, false, false, false).unwrap().unwrap();
        read(super::super::validator().validate_all(&output)).unwrap();
        assert!(output.len() < input.len());
        assert_eq!(report.shared_bodies, 1);
        assert_eq!(report.specialized_entries, variants.len());
        assert_eq!(report.private_global_slots, variants.len());
        assert_eq!(report.indirect_callees, 2);
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("family-input.wasm"), input).unwrap();
            std::fs::write(directory.join("family-output.wasm"), output).unwrap();
        }
    }

    #[test]
    fn shares_bodies_with_different_scalar_literals() {
        let allocator = include_str!("../scalar_runtime.wat").split("\n(func $truth ").next().unwrap();
        let mut source = format!(r#"(module (memory (export "memory") 1 1024)
            (global $heap (mut i32) (i32.const 256))
            (data (i32.const 0) "Ruby") {allocator}"#);
        for (name, narrow, wide, around_zero) in [
            ("first", i32::MIN, i64::MIN, -20), ("second", i32::MIN + 53, i64::MAX, 33),
            ("third", i32::MIN + 81, -6_000_000_000, 61),
        ] {
            source.push_str(&format!("(func ${name} (result i32 i64 i32)"));
            let step = format!("(drop (i32.const {narrow})) (drop (i64.const {wide}))");
            source.push_str(&step.repeat(32));
            source.push_str(&format!("(i32.const {narrow})(i64.const {wide})(i32.const {around_zero}))"));
        }
        source.push_str(r#"(func (export "wit_call") (result i32 i64 i32 i32 i64 i32 i32 i64 i32)
            (call $first) (call $second) (call $third)))"#);
        let input = wat::parse_str(source).unwrap();
        let (input, _) = crate::wasm_prune::strip_debug_names(input).unwrap();
        let module = Module::parse(&input).unwrap();
        assert!(share(&module, false, false, false).unwrap().is_none());
        let (output, report) = share(&module, true, false, false).unwrap().unwrap();
        read(super::super::validator().validate_all(&output)).unwrap();
        assert_eq!((report.specialized_entries, report.literal_columns, report.operand_data_bytes), (3, 3, 30));
        assert!(output.len() < input.len());
        let (indexed, rows) = share(&module, true, true, false).unwrap().unwrap();
        read(super::super::validator().validate_all(&indexed)).unwrap();
        assert_eq!(rows.reused_columns, 1);
        assert_eq!(rows.operand_data_bytes, 27);
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("family-literals-input.wasm"), input).unwrap();
            std::fs::write(directory.join("family-literals-output.wasm"), output).unwrap();
            std::fs::write(directory.join("family-literals-indexed.wasm"), indexed).unwrap();
        }
    }
}
