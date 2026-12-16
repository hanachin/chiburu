//! The single-memory core Wasm subset used by the size passes.
use std::{borrow::Cow, collections::BTreeMap, ops::Range, sync::Arc};
use wasmparser::BinaryReader;

pub(super) type Result<T> = std::result::Result<T, String>;
pub(super) type Signature = (Vec<u8>, Vec<u8>);
pub(super) const STRING_CONSTANTS: &str = "wasm:js/string-constants";
const HEADER: &[u8] = b"\0asm\x01\0\0\0";

#[derive(Clone)]
pub(super) struct Op {
    pub code: u8,
    pub arg: i64,
    pub targets: Vec<usize>,
    pub range: Range<usize>,
}

impl Op {
    pub fn uses_data(&self) -> bool {
        self.code == 0xfc && matches!(self.arg, 8 | 9)
    }

    pub fn local(&self) -> Option<usize> {
        matches!(self.code, 0x20..=0x22).then_some(self.arg as usize)
    }

    pub fn constant_type(&self) -> Option<u8> {
        (0x41..=0x44).contains(&self.code).then(|| 0x7f - (self.code - 0x41))
    }

    pub fn branches(&self) -> &[usize] {
        &self.targets
    }
}

pub(super) struct Body<'a> {
    pub bytes: Cow<'a, [u8]>,
    pub locals: Vec<u8>,
    pub arity: usize,
    pub ops: Vec<Op>,
}

impl Body<'_> {
    pub fn bytes_for(&self, op: &Op) -> &[u8] {
        &self.bytes[op.range.clone()]
    }
}

#[derive(Clone, Default)]
pub(super) struct Module<'a> {
    pub sections: Vec<(u8, Cow<'a, [u8]>)>,
    pub types: Vec<Signature>,
    pub ids: Vec<usize>,
    pub imports: usize,
    pub exports: Vec<usize>,
    pub export_items: Vec<(String, u8, usize)>,
    // The prefix has type/mutability only. It is encoded by the import
    // section and stays pinned while numeric globals are reordered.
    pub imported_globals: usize,
    pub initializers: Vec<Vec<u8>>,
    pub start: Option<usize>,
    pub elements: Vec<(Vec<u8>, Vec<usize>)>,
    pub opaque_table: bool,
    pub globals: Vec<u8>,
    pub data: Vec<(usize, Arc<[u8]>)>,
    pub fixed_data_layout: bool,
    pub memory_minimum: Option<usize>,
    pub bodies: Vec<Arc<Body<'a>>>,
}

fn read<T>(value: wasmparser::Result<T>) -> Result<T> {
    value.map_err(|error| error.to_string())
}

fn number(r: &mut BinaryReader<'_>) -> Result<usize> {
    Ok(read(r.read_var_u32())? as usize)
}

fn byte(r: &mut BinaryReader<'_>) -> Result<u8> {
    read(r.read_u8())
}

fn vector<'a>(r: &mut BinaryReader<'a>) -> Result<&'a [u8]> {
    let size = number(r)?;
    read(r.read_bytes(size))
}

fn val(ty: u8) -> Result<u8> {
    if matches!(ty, 0x7c..=0x7f) {
        Ok(ty)
    } else {
        Err("non-numeric value type".into())
    }
}

fn local_type(ty: u8) -> Result<u8> {
    if ty == 0x6f {
        Ok(ty)
    } else {
        val(ty)
    }
}

fn result_types(r: &mut BinaryReader<'_>) -> Result<Vec<u8>> {
    let mut types = Vec::new();
    for _ in 0..number(r)? {
        let ty = byte(r)?;
        if ty == NON_NULL_EXTERN {
            if byte(r)? != 0x6f {
                return Err("unsupported non-null result type".into());
            }
        } else {
            local_type(ty)?;
        }
        types.push(ty);
    }
    Ok(types)
}

pub(super) fn instructions(bytes: &[u8], start: usize) -> Result<Vec<Op>> {
    let tail = bytes.get(start..).ok_or("invalid code offset")?;
    let mut reader = BinaryReader::new(tail, start as u64);
    let mut instructions = Vec::new();
    while !reader.eof() {
        let start = reader.original_position() as usize;
        let code = byte(&mut reader)?;
        let mut arg = 0;
        let mut targets = vec![];
        match code {
            0x02..=0x04 => arg = read(reader.read_var_s33())?,
            0x41 => arg = i64::from(read(reader.read_var_i32())?),
            0x42 => arg = read(reader.read_var_i64())?,
            0x0c | 0x0d => targets.push(number(&mut reader)?),
            0x0e => {
                let count = number(&mut reader)?;
                for _ in 0..=count {
                    targets.push(number(&mut reader)?);
                }
            }
            0x10 | 0x20..=0x24 | 0xd0 | 0xd2 => arg = number(&mut reader)? as i64,
            0x3f | 0x40 => {
                if number(&mut reader)? != 0 {
                    return Err("non-default memory index".into());
                }
            }
            0x11 => {
                arg = number(&mut reader)? as i64;
                number(&mut reader)?;
            }
            0x28..=0x3e => {
                if number(&mut reader)? >= 64 {
                    return Err("non-default load or store".into());
                }
                arg = number(&mut reader)? as i64;
            }
            0x43 => {
                read(reader.read_bytes(4))?;
            }
            0x44 => {
                read(reader.read_bytes(8))?;
            }
            0xfc => {
                arg = number(&mut reader)? as i64;
                let count = match arg {
                    8 | 9 => {
                        number(&mut reader)?; // Data index
                        usize::from(arg == 8)
                    }
                    10 => 2,
                    11 => 1,
                    _ => return Err(format!("extended opcode {arg}")),
                };
                for _ in 0..count {
                    if number(&mut reader)? != 0 {
                        return Err("non-default memory index".into());
                    }
                }
            }
            0x00 | 0x01 | 0x05 | 0x0b | 0x0f | 0x1a | 0x1b | 0x45..=0xc4 => (),
            _ => return Err(format!("opcode {code:#x}")),
        }
        instructions.push(Op {
            code,
            arg,
            targets,
            range: start..reader.original_position() as usize,
        });
    }
    Ok(instructions)
}

impl<'a> Module<'a> {
    pub fn parse(bytes: &'a [u8]) -> Result<Self> {
        Self::read_module(bytes, false)
    }

    // Binaryen without the GC proposal lowers (ref extern) to externref.
    // Reapply the required builtin signatures while reading the optimizer
    // output. Never change a shared type in place: ordinary imports and
    // functions with the same nullable signature must stay nullable.
    pub fn optimizer_output(bytes: &'a [u8]) -> Result<Self> {
        Self::read_module(bytes, true)
    }

    fn read_module(bytes: &'a [u8], optimizer: bool) -> Result<Self> {
        let mut builtin_types = Vec::new();
        let tail = bytes.strip_prefix(HEADER).ok_or("expected core Wasm module")?;
        let mut r = BinaryReader::new(tail, 8);
        let mut m = Self::default();
        while !r.eof() {
            let id = byte(&mut r)?;
            let payload = vector(&mut r)?;
            if id != 10 {
                m.sections.push((id, payload.into()));
            }
            let mut s = BinaryReader::new(payload, 0);
            match id {
                0 => {
                    let name = read(s.read_string())?;
                    if name == "linking" || name.starts_with("reloc.") {
                        return Err("relocatable module".into());
                    }
                    continue;
                }
                1 => {
                    for _ in 0..number(&mut s)? {
                        if byte(&mut s)? != 0x60 {
                            return Err("non-function type".into());
                        }
                        let params = vector(&mut s)?;
                        for &ty in params {
                            local_type(ty)?;
                        }
                        m.types.push((params.to_vec(), result_types(&mut s)?));
                    }
                }
                2 => {
                    for _ in 0..number(&mut s)? {
                        let namespace = read(s.read_string())?;
                        let name = read(s.read_string())?;
                        let kind = byte(&mut s)?;
                        if kind == 3 && namespace == STRING_CONSTANTS && byte(&mut s)? == 0x6f && byte(&mut s)? == 0 {
                            m.imported_globals += 1;
                            m.initializers.push(vec![0x6f, 0]);
                            m.globals.push(0x6f);
                            continue;
                        }
                        if kind != 0 {
                            return Err("non-function import".into());
                        }
                        let index = m.imports;
                        m.imports += 1;
                        let start = s.original_position() as usize;
                        m.ids.push(number(&mut s)?);
                        if optimizer && namespace == "wasm:js-string" && matches!(name, "concat" | "substring") {
                            builtin_types.push((index, start..s.original_position() as usize));
                        }
                    }
                }
                3 => {
                    for _ in 0..number(&mut s)? {
                        m.ids.push(number(&mut s)?);
                    }
                }
                5 => {
                    if number(&mut s)? != 1 || byte(&mut s)? > 1 {
                        return Err("requires one unshared wasm32 memory".into());
                    }
                    m.memory_minimum = Some(number(&mut s)?);
                    if !s.eof() {
                        number(&mut s)?;
                    }
                }
                6 => {
                    for _ in 0..number(&mut s)? {
                        let begin = s.original_position() as usize;
                        m.globals.push(val(byte(&mut s)?)?);
                        byte(&mut s)?;
                        match byte(&mut s)? {
                            0x41 => {
                                read(s.read_var_i32())?;
                            }
                            0x42 => {
                                read(s.read_var_i64())?;
                            }
                            _ => return Err("global initializer".into()),
                        }
                        if byte(&mut s)? != 0x0b {
                            return Err("global initializer".into());
                        }
                        m.initializers
                            .push(payload[begin..s.original_position() as usize].to_vec());
                    }
                }
                7 => {
                    for _ in 0..number(&mut s)? {
                        let name = read(s.read_string())?.to_owned();
                        let kind = byte(&mut s)?;
                        let index = number(&mut s)?;
                        m.export_items.push((name, kind, index));
                        if kind == 0 {
                            m.exports.push(index);
                        }
                    }
                }
                10 => {
                    for f in m.imports..m.imports + number(&mut s)? {
                        let body = vector(&mut s)?;
                        let (locals, start) = Body::locals(body, &m.signature(f).0)?;
                        let ops = instructions(body, start)?;
                        m.fixed_data_layout |= ops.iter().any(Op::uses_data);
                        m.bodies.push(Arc::new(Body {
                            bytes: body.into(),
                            locals,
                            ops,
                            arity: m.signature(f).0.len(),
                        }));
                    }
                }
                11 => {
                    let sections = read(wasmparser::DataSectionReader::new(s))?;
                    for segment in sections {
                        let segment = read(segment)?;
                        if let wasmparser::DataKind::Active {
                            memory_index: 0,
                            offset_expr,
                        } = segment.kind
                        {
                            let mut ops = offset_expr.get_operators_reader();
                            if let wasmparser::Operator::I32Const { value } = read(ops.read())? {
                                if matches!(read(ops.read())?, wasmparser::Operator::End) && ops.eof() {
                                    m.data.push((value as u32 as usize, segment.data.into()));
                                    continue;
                                }
                            }
                        }
                        m.fixed_data_layout = true;
                    }
                    continue;
                }
                4 => {
                    for table in read(wasmparser::TableSectionReader::new(s))? {
                        m.opaque_table |= !matches!(read(table)?.init, wasmparser::TableInit::RefNull);
                    }
                    continue;
                }
                8 => m.start = Some(number(&mut s)?),
                9 => {
                    for element in read(wasmparser::ElementSectionReader::new(s))? {
                        let e = read(element)?;
                        let wasmparser::ElementItems::Functions(items) = e.items else {
                            m.opaque_table = true;
                            break;
                        };
                        let prefix = payload[e.range.start as usize..items.original_position() as usize].to_vec();
                        let functions = items
                            .into_iter()
                            .map(|v| read(v).map(|i| i as usize))
                            .collect::<Result<_>>()?;
                        m.elements.push((prefix, functions));
                    }
                    continue;
                }
                12 => continue,
                _ => return Err(format!("section {id}")),
            }
            if !s.eof() {
                return Err(format!("unsupported section {id} encoding"));
            }
        }
        if optimizer && (m.bodies.is_empty() || m.size() != bytes.len()) {
            return Err("empty or noncanonical module".into());
        }
        if !builtin_types.is_empty() {
            let mut imports = None;
            for (index, range) in builtin_types.into_iter().rev() {
                let (params, results) = m.signature(index);
                if results == &[0x6f] {
                    let signature = (params.clone(), vec![NON_NULL_EXTERN]);
                    let id = type_id(&mut m.types, signature);
                    let mut encoded = Vec::new();
                    push_leb(&mut encoded, id);
                    imports.get_or_insert_with(|| m.section(2).unwrap().to_vec()).splice(range, encoded);
                    m.ids[index] = id;
                }
            }
            if let Some(imports) = imports {
                m.set_section(2, imports);
                let mut types = Vec::new();
                push_leb(&mut types, m.types.len());
                for ty in &m.types {
                    type_entry(&mut types, ty);
                }
                m.set_section(1, types);
            }
        }
        Ok(m)
    }

    pub fn signature(&self, function: usize) -> &Signature {
        &self.types[self.ids[function]]
    }

    pub fn pinned_signatures(&self) -> Result<Option<Vec<bool>>> {
        let mut pinned = vec![false; self.ids.len()];
        pinned[..self.imports].fill(true);
        for &function in &self.exports {
            pinned[function] = true;
        }
        if self.opaque_table {
            return Ok(None);
        }
        if let Some(start) = self.start {
            pinned[start] = true;
        }
        for (_, items) in &self.elements {
            for &id in items {
                pinned[id] = true;
            }
        }
        for op in self.bodies.iter().flat_map(|body| &body.ops) {
            if op.code == 0xd2 {
                pinned[op.arg as usize] = true;
            }
        }
        Ok(Some(pinned))
    }

    pub fn section(&self, id: u8) -> Option<&[u8]> {
        self.sections
            .iter()
            .find_map(|(index, bytes)| (*index == id).then_some(bytes.as_ref()))
    }

    pub fn size(&self) -> usize {
        let section = |n: usize| 1 + leb_size(n) + n;
        let mut total = HEADER.len() + self.sections.iter().map(|(_, s)| section(s.len())).sum::<usize>();
        if !self.bodies.is_empty() {
            total += section(
                leb_size(self.bodies.len())
                    + self
                        .bodies
                        .iter()
                        .map(|b| leb_size(b.bytes.len()) + b.bytes.len())
                        .sum::<usize>(),
            );
        }
        total
    }

    pub fn set_section(&mut self, id: u8, bytes: Vec<u8>) {
        if let Some((_, s)) = self.sections.iter_mut().find(|(i, _)| *i == id) {
            *s = bytes.into();
        } else {
            self.sections.push((id, bytes.into()));
        }
    }

    pub fn encode(&self) -> Vec<u8> {
        let bytes = self.replace(BTreeMap::new());
        debug_assert_eq!(bytes.len(), self.size());
        bytes
    }

    pub fn replace(&self, mut replacements: BTreeMap<u8, Vec<u8>>) -> Vec<u8> {
        let mut output = HEADER.to_vec();
        // DataCount precedes code although its section ID follows data.
        for id in [1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 10, 11] {
            if let Some(payload) = replacements.remove(&id) {
                output.push(id);
                push_vec(&mut output, &payload);
            } else if id == 10 && !self.bodies.is_empty() {
                let mut code = vec![];
                push_leb(&mut code, self.bodies.len());
                for b in &self.bodies {
                    push_vec(&mut code, &b.bytes);
                }
                output.push(id);
                push_vec(&mut output, &code);
            } else if let Some(payload) = self.section(id) {
                output.push(id);
                push_vec(&mut output, payload);
            }
        }
        for (_, payload) in self.sections.iter().filter(|(id, _)| *id == 0) {
            output.push(0);
            push_vec(&mut output, payload);
        }
        output
    }
}

pub(super) fn push_leb(out: &mut Vec<u8>, mut value: usize) {
    while value >= 128 {
        out.push(128 | (value & 127) as u8);
        value >>= 7;
    }
    out.push(value as u8);
}

pub(super) fn leb_size(value: usize) -> usize {
    ((usize::BITS - value.leading_zeros()).max(1) as usize).div_ceil(7)
}

pub(super) fn push_vec(out: &mut Vec<u8>, bytes: &[u8]) {
    push_leb(out, bytes.len());
    out.extend_from_slice(bytes);
}

pub(super) fn write_locals(out: &mut Vec<u8>, types: &[u8]) {
    let runs = types.chunk_by(|left, right| left == right);
    push_leb(out, runs.clone().count());
    for run in runs {
        push_leb(out, run.len());
        out.push(run[0]);
    }
}

pub(super) fn indexed(out: &mut Vec<u8>, code: u8, index: usize) {
    out.push(code);
    push_leb(out, index);
}

pub(super) fn signed_constant(out: &mut Vec<u8>, code: u8, mut value: i64) {
    out.push(code);
    loop {
        let bits = (value & 127) as u8;
        value >>= 7;
        if (value == 0 && bits & 64 == 0) || (value == -1 && bits & 64 != 0) {
            out.push(bits);
            return;
        }
        out.push(bits | 128);
    }
}

// Keep a single slot per value in signatures. Only builtin results use
// the two-byte (ref extern) form. Locals use nullable externref.
pub(super) const NON_NULL_EXTERN: u8 = 0x64;

pub(super) fn type_entry(out: &mut Vec<u8>, signature: &Signature) {
    out.push(0x60);
    push_vec(out, &signature.0);
    push_leb(out, signature.1.len());
    for &ty in &signature.1 {
        out.push(ty);
        if ty == NON_NULL_EXTERN {
            out.push(0x6f);
        }
    }
}

pub(super) fn type_id(types: &mut Vec<Signature>, signature: Signature) -> usize {
    if let Some(index) = types.iter().position(|t| *t == signature) {
        return index;
    }
    let index = types.len();
    types.push(signature);
    index
}

use super::sequence::Sequence;
pub(super) type Edit = (Range<usize>, Sequence);

pub(super) struct Rewrite {
    pub types: Vec<Signature>,
    pub ids: Vec<usize>,
    pub edits: Vec<Vec<Edit>>,
    pub helpers: Vec<Sequence>,
}

impl Rewrite {
    pub fn new(module: &Module<'_>) -> Self {
        Self {
            types: module.types.clone(),
            ids: module.ids[module.imports..].to_vec(),
            edits: vec![vec![]; module.bodies.len()],
            helpers: vec![],
        }
    }

    pub fn push_helper(&mut self, signature: Signature, body: Sequence) {
        self.ids.push(type_id(&mut self.types, signature));
        self.helpers.push(body);
    }

    pub fn finish_with_sections(self, module: &Module<'_>, sections: BTreeMap<u8, Vec<u8>>) -> Result<Vec<u8>> {
        Ok(self.apply(module)?.replace(sections))
    }

    /// Apply edits transactionally. Untouched functions retain their decoded
    /// instructions, including branch targets. Only replacement spans are new.
    pub fn apply<'a>(mut self, module: &Module<'a>) -> Result<Module<'a>> {
        let mut next = module.clone();
        for (i, (body, edits)) in module.bodies.iter().zip(&mut self.edits).enumerate() {
            let params = &self.types[self.ids[i]].0;
            if edits.is_empty() && params == &module.signature(i + module.imports).0 {
                continue;
            }
            edits.sort_by_key(|(range, _)| range.start);
            next.bodies[i] = Arc::new(body.edited(params, edits)?);
        }
        for seq in self.helpers {
            let params = &self.types[self.ids[next.bodies.len()]].0;
            next.bodies.push(Arc::new(seq.body(params)));
        }
        if self.types != module.types {
            let mut bytes = vec![];
            push_leb(&mut bytes, self.types.len());
            for ty in &self.types {
                type_entry(&mut bytes, ty);
            }
            next.set_section(1, bytes);
            next.types = self.types;
        }
        if self.ids != module.ids[module.imports..] {
            let mut bytes = vec![];
            push_leb(&mut bytes, self.ids.len());
            for &id in &self.ids {
                push_leb(&mut bytes, id);
            }
            next.set_section(3, bytes);
            next.ids.truncate(module.imports);
            next.ids.extend(self.ids);
        }
        Ok(next)
    }
}

impl Body<'_> {
    fn locals(bytes: &[u8], params: &[u8]) -> Result<(Vec<u8>, usize)> {
        let mut r = BinaryReader::new(bytes, 0);
        let mut locals = params.to_vec();
        for _ in 0..number(&mut r)? {
            let n = number(&mut r)?;
            let ty = local_type(byte(&mut r)?)?;
            if n > 100_000 || locals.len() + n > 100_000 {
                return Err("function local count exceeds optimization bound".into());
            }
            locals.resize(locals.len() + n, ty);
        }
        Ok((locals, r.original_position() as usize))
    }
    pub fn edited(&self, params: &[u8], edits: &[Edit]) -> Result<Self> {
        let mut bytes = Vec::with_capacity(self.bytes.len());
        let mut ops = Vec::with_capacity(self.ops.len());
        let mut cursor = 0;
        let mut from = 0;
        let mut locals = None;
        let end = (self.bytes.len()..self.bytes.len(), Sequence::default());
        for (range, insert) in edits.iter().chain([&end]) {
            if cursor > range.start || range.end > self.bytes.len() {
                return Err("overlapping Wasm edits".into());
            }
            let base = bytes.len();
            bytes.extend_from_slice(&self.bytes[cursor..range.start]);
            while from < self.ops.len() && self.ops[from].range.start < range.start {
                let mut op = self.ops[from].clone();
                if op.range.end > range.start {
                    return Err("edit splits an instruction".into());
                }
                op.range = base + (op.range.start - cursor)..base + (op.range.end - cursor);
                ops.push(op);
                from += 1;
            }
            while from < self.ops.len() && self.ops[from].range.start < range.end {
                if self.ops[from].range.end > range.end {
                    return Err("edit splits an instruction".into());
                }
                from += 1;
            }
            let base = bytes.len();
            bytes.extend_from_slice(&insert.bytes);
            if let Some(types) = &insert.locals {
                if range.start != 0 {
                    return Err("local declarations outside header".into());
                }
                let mut updated = params.to_vec();
                updated.extend(types);
                locals = Some(updated);
            }
            for op in &insert.ops {
                let mut op = op.clone();
                op.range = op.range.start + base..op.range.end + base;
                ops.push(op);
            }
            cursor = range.end;
        }
        let locals = match locals {
            Some(l) => l,
            None => {
                let mut types = params.to_vec();
                types.extend(&self.locals[self.arity..]);
                types
            }
        };
        Ok(Self {
            bytes: bytes.into(),
            locals,
            ops,
            arity: params.len(),
        })
    }
}

impl Module<'static> {
    pub fn generated(
        types: Vec<Signature>,
        imports: impl Iterator<Item = u32>,
        functions: impl Iterator<Item = usize>,
    ) -> Self {
        let mut ids: Vec<_> = imports.map(|id| id as usize).collect();
        let count = ids.len();
        ids.extend(functions);
        let mut m = Self {
            types,
            ids,
            imports: count,
            ..Self::default()
        };
        let mut section = vec![];
        push_leb(&mut section, m.types.len());
        for t in &m.types {
            type_entry(&mut section, t);
        }
        m.set_section(1, section);
        let mut section = vec![];
        push_leb(&mut section, m.ids.len() - count);
        for &id in &m.ids[count..] {
            push_leb(&mut section, id);
        }
        m.set_section(3, section);
        m
    }
}

impl Module<'_> {
    pub fn update_exports(&mut self) {
        let mut section = vec![];
        self.exports.clear();
        push_leb(&mut section, self.export_items.len());
        for (name, kind, id) in &self.export_items {
            push_vec(&mut section, name.as_bytes());
            indexed(&mut section, *kind, *id);
            if *kind == 0 {
                self.exports.push(*id);
            }
        }
        self.set_section(7, section);
    }
    pub fn update_globals(&mut self) {
        let mut section = vec![];
        self.globals = self.initializers.iter().map(|g| g[0]).collect();
        let definitions = &self.initializers[self.imported_globals..];
        if definitions.is_empty() && self.imported_globals != 0 {
            self.sections.retain(|(id, _)| *id != 6);
            return;
        }
        push_leb(&mut section, definitions.len());
        for g in definitions {
            section.extend(g);
        }
        self.set_section(6, section);
    }
    pub fn update_elements(&mut self) {
        let mut section = vec![];
        push_leb(&mut section, self.elements.len());
        for (prefix, items) in &self.elements {
            section.extend(prefix);
            for &id in items {
                push_leb(&mut section, id);
            }
        }
        self.set_section(9, section);
    }
    pub fn install_table(&mut self, entries: Vec<usize>) {
        let mut table = vec![1, 0x70, 1];
        push_leb(&mut table, entries.len());
        push_leb(&mut table, entries.len());
        self.set_section(4, table);
        let mut prefix = vec![0, 0x41, 0, 0x0b];
        push_leb(&mut prefix, entries.len());
        self.elements = vec![(prefix, entries)];
        self.update_elements();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn string_imports_keep_global_indices_separate_from_function_indices() {
        let bytes = wat::parse_str(r#"(module
          (import "wasm:js/string-constants" "🍓" (global externref))
          (import "wasm:js-string" "length" (func (param externref) (result i32)))
          (global i32 (i32.const 2))
          (func (export "test") (result i32) global.get 0 call 0 global.get 1 i32.eq))"#).unwrap();
        let mut module = Module::parse(&bytes).unwrap();
        assert_eq!((module.imports, module.imported_globals), (1, 1));
        assert_eq!(module.globals, [0x6f, 0x7f]);
        module.update_globals();
        let output = module.encode();
        wasmparser::Validator::new().validate_all(&output).unwrap();
        assert_eq!(Module::parse(&output).unwrap().initializers, module.initializers);
    }

    #[test]
    fn optimizer_restores_builtin_result_without_changing_shared_nullable_types() {
        let bytes = wat::parse_str(r#"(module
          (import "wasm:js-string" "concat" (func (param externref externref) (result externref)))
          (func (param externref externref) (result externref) local.get 0 local.get 1 call 0))"#).unwrap();
        let module = Module::optimizer_output(&bytes).unwrap();
        let output = module.encode();
        wasmparser::Validator::new().validate_all(&output).unwrap();
        let parsed = Module::parse(&output).unwrap();
        assert_eq!(parsed.signature(0).1, [NON_NULL_EXTERN]);
        assert_eq!(parsed.signature(1).1, [0x6f]);
        assert_eq!(Module::optimizer_output(&output).unwrap().encode(), output);
    }

    #[test]
    fn js_string_result_is_one_value_and_retains_its_non_null_type() {
        let bytes = wat::parse_str(r#"(module
          (import "wasm:js-string" "concat" (func (param externref externref) (result (ref extern))))
          (func (export "twice") (param externref) (result externref)
            (local externref) local.get 0 local.tee 1 local.get 1 call 0))"#).unwrap();
        let module = Module::parse(&bytes).unwrap();
        assert_eq!(module.signature(0).1, [NON_NULL_EXTERN]);
        assert_eq!(module.bodies[0].locals, [0x6f, 0x6f]);
        let mut section = Vec::new();
        push_leb(&mut section, module.types.len());
        for signature in &module.types {
            type_entry(&mut section, signature);
        }
        assert_eq!(module.section(1), Some(section.as_slice()));
    }
}
