//! The numeric, single-memory core Wasm subset used by the size passes.
use std::{collections::BTreeMap, ops::Range};
use wasmparser::BinaryReader;

pub(super) type Result<T> = std::result::Result<T, String>;
pub(super) type Signature = (Vec<u8>, Vec<u8>);
const HEADER: &[u8] = b"\0asm\x01\0\0\0";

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
        (0x41..=0x44)
            .contains(&self.code)
            .then(|| 0x7f - (self.code - 0x41))
    }

    pub fn branches(&self) -> &[usize] {
        &self.targets
    }
}

pub(super) struct Body<'a> {
    pub bytes: &'a [u8],
    pub locals: Vec<u8>,
    pub ops: Vec<Op>,
}

impl Body<'_> {
    pub fn bytes_for(&self, op: &Op) -> &[u8] {
        &self.bytes[op.range.clone()]
    }
}

pub(super) struct Module<'a> {
    pub sections: Vec<(u8, &'a [u8])>,
    pub types: Vec<Signature>,
    pub ids: Vec<usize>,
    pub imports: usize,
    pub exports: Vec<usize>,
    pub globals: Vec<u8>,
    pub data: Vec<(usize, &'a [u8])>,
    pub fixed_data_layout: bool,
    pub memory_minimum: Option<usize>,
    pub bodies: Vec<Body<'a>>,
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
            0x10 | 0x20..=0x24 | 0xd2 => arg = number(&mut reader)? as i64,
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
                number(&mut reader)?;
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
        let tail = bytes
            .strip_prefix(HEADER)
            .ok_or("expected core Wasm module")?;
        let mut r = BinaryReader::new(tail, 8);
        let mut m = Self {
            sections: vec![],
            types: vec![],
            ids: vec![],
            imports: 0,
            exports: vec![],
            globals: vec![],
            data: vec![],
            fixed_data_layout: false,
            memory_minimum: None,
            bodies: vec![],
        };
        while !r.eof() {
            let id = byte(&mut r)?;
            let payload = vector(&mut r)?;
            m.sections.push((id, payload));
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
                        let results = vector(&mut s)?;
                        for &ty in params.iter().chain(results) {
                            val(ty)?;
                        }
                        m.types.push((params.to_vec(), results.to_vec()));
                    }
                }
                2 => {
                    m.imports = number(&mut s)?;
                    for _ in 0..m.imports {
                        read(s.read_string())?;
                        read(s.read_string())?;
                        if byte(&mut s)? != 0 {
                            return Err("non-function import".into());
                        }
                        m.ids.push(number(&mut s)?);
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
                    }
                }
                7 => {
                    for _ in 0..number(&mut s)? {
                        read(s.read_string())?;
                        let kind = byte(&mut s)?;
                        let index = number(&mut s)?;
                        if kind == 0 {
                            m.exports.push(index);
                        }
                    }
                }
                10 => {
                    for f in m.imports..m.imports + number(&mut s)? {
                        let body = vector(&mut s)?;
                        let mut b = BinaryReader::new(body, 0);
                        let mut locals = m.signature(f).0.clone();
                        for _ in 0..number(&mut b)? {
                            let n = number(&mut b)?;
                            let ty = val(byte(&mut b)?)?;
                            if n > 100_000 || locals.len() + n > 100_000 {
                                return Err(
                                    "function local count exceeds optimization bound".into()
                                );
                            }
                            locals.resize(locals.len() + n, ty);
                        }
                        let start = b.original_position() as usize;
                        let ops = instructions(body, start)?;
                        m.fixed_data_layout |= ops.iter().any(Op::uses_data);
                        m.bodies.push(Body { bytes: body, locals, ops });
                    }
                }
                11 => {
                    let sections = read(wasmparser::DataSectionReader::new(s))?;
                    for segment in sections {
                        let segment = read(segment)?;
                        if let wasmparser::DataKind::Active { memory_index: 0, offset_expr } = segment.kind {
                            let mut ops = offset_expr.get_operators_reader();
                            if let wasmparser::Operator::I32Const { value } = read(ops.read())? {
                                if matches!(read(ops.read())?, wasmparser::Operator::End) && ops.eof() {
                                    m.data.push((value as u32 as usize, segment.data));
                                    continue;
                                }
                            }
                        }
                        m.fixed_data_layout = true;
                    }
                    continue;
                }
                4 | 8 | 9 | 12 => continue,
                _ => return Err(format!("section {id}")),
            }
            if !s.eof() {
                return Err(format!("unsupported section {id} encoding"));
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
        if let Some(start) = self.section(8) {
            pinned[number(&mut BinaryReader::new(start, 0))?] = true;
        }
        if let Some(tables) = self.section(4) {
            for table in read(wasmparser::TableSectionReader::new(BinaryReader::new(tables, 0)))? {
                if !matches!(read(table)?.init, wasmparser::TableInit::RefNull) {
                    return Ok(None);
                }
            }
        }
        if let Some(elements) = self.section(9) {
            let reader = read(wasmparser::ElementSectionReader::new(BinaryReader::new(elements, 0)))?;
            for element in reader {
                let wasmparser::ElementItems::Functions(functions) = read(element)?.items else {
                    return Ok(None);
                };
                for function in functions {
                    pinned[read(function)? as usize] = true;
                }
            }
        }
        for op in self.bodies.iter().flat_map(|body| &body.ops) {
            if op.code == 0xd2 {
                pinned[op.arg as usize] = true;
            }
        }
        Ok(Some(pinned))
    }

    pub fn section(&self, id: u8) -> Option<&'a [u8]> {
        self.sections
            .iter()
            .find_map(|(index, bytes)| (*index == id).then_some(*bytes))
    }

    pub fn replace(&self, mut replacements: BTreeMap<u8, Vec<u8>>) -> Vec<u8> {
        let mut output = HEADER.to_vec();
        // DataCount precedes code although its section ID follows data.
        for id in [1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 10, 11] {
            if let Some(payload) = replacements.remove(&id) {
                output.push(id);
                push_vec(&mut output, &payload);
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

pub(super) fn type_entry(out: &mut Vec<u8>, signature: &Signature) {
    out.push(0x60);
    push_vec(out, &signature.0);
    push_vec(out, &signature.1);
}

pub(super) fn type_id(types: &mut Vec<Signature>, signature: Signature) -> usize {
    if let Some(index) = types.iter().position(|t| *t == signature) {
        return index;
    }
    let index = types.len();
    types.push(signature);
    index
}

pub(super) type Edit = (Range<usize>, Vec<u8>);

pub(super) struct Rewrite {
    pub types: Vec<Signature>,
    pub ids: Vec<usize>,
    pub edits: Vec<Vec<Edit>>,
    pub helpers: Vec<Vec<u8>>,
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

    pub fn push_helper(&mut self, signature: Signature, body: Vec<u8>) {
        self.ids.push(type_id(&mut self.types, signature));
        self.helpers.push(body);
    }

    pub fn finish(self, module: &Module<'_>) -> Result<Vec<u8>> {
        self.finish_with_sections(module, BTreeMap::new())
    }

    pub(super) fn finish_with_sections(
        mut self,
        module: &Module<'_>,
        mut sections: BTreeMap<u8, Vec<u8>>,
    ) -> Result<Vec<u8>> {
        let mut codes = Vec::new();
        push_leb(&mut codes, module.bodies.len() + self.helpers.len());
        for (body, edits) in module.bodies.iter().zip(&mut self.edits) {
            if edits.is_empty() {
                push_vec(&mut codes, body.bytes);
                continue;
            }
            edits.sort_unstable_by_key(|(range, _)| range.start);
            let mut rewritten = Vec::new();
            let mut cursor = 0;
            for (range, new) in edits {
                if cursor > range.start || range.end > body.bytes.len() {
                    return Err("overlapping Wasm edits".into());
                }
                rewritten.extend_from_slice(&body.bytes[cursor..range.start]);
                rewritten.extend_from_slice(new);
                cursor = range.end;
            }
            rewritten.extend_from_slice(&body.bytes[cursor..]);
            push_vec(&mut codes, &rewritten);
        }
        for helper in &self.helpers {
            push_vec(&mut codes, helper);
        }
        sections.insert(10, codes);
        if self.types != module.types {
            let mut types = vec![];
            push_leb(&mut types, self.types.len());
            for signature in &self.types {
                type_entry(&mut types, signature);
            }
            sections.insert(1, types);
        }
        if self.ids != module.ids[module.imports..] {
            let mut ids = vec![];
            push_leb(&mut ids, self.ids.len());
            for id in self.ids {
                push_leb(&mut ids, id);
            }
            sections.insert(3, ids);
        }
        Ok(module.replace(sections))
    }
}
