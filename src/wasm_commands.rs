//! Build Wasm from typed fragments. Static templates are compiled by the
//! proc macro. Only symbols outlive a fragment, in the module’s name arena.
use bumpalo::Bump;
pub(crate) mod fragments;
#[path = "../compiler/wasm-templates/src/ops.rs"]
mod ops;
pub(crate) use ops::Op;
use wast::core::Instruction as I;
use wast::{
    core::*,
    token::{Id, Index, Span},
    Wat,
};
type R<T> = Result<T, String>;

// Typed template fragments. A fragment owns its dynamic symbols and raw
// data. Numeric operands stay numeric, including across nested templates.
use std::borrow::Cow;
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Part {
    // Closed leaves need neither a pending action nor a group delimiter.
    I32(i32),
    I64(i64),
    LocalGet(Cow<'static, str>),
    GlobalGet(Cow<'static, str>),
    Frame(usize),
    Table(usize),
    Open(Op),
    End,
    Word(Cow<'static, str>),
    Number(i64),
    Data(Box<(Option<String>, usize, Vec<u8>)>),
    Functions,
    Arg(usize),
    Join,
    Hook(&'static str),
}
impl Part {
    pub const fn word(s: &'static str) -> Self {
        Self::Word(Cow::Borrowed(s))
    }
}
#[derive(Default, Clone, Debug, PartialEq, Eq)]
pub(crate) struct Code {
    pub parts: Vec<Part>,
}
pub(crate) trait Argument {
    fn append(&self, out: &mut Vec<Part>);
}
impl<T: Argument + ?Sized> Argument for &T {
    fn append(&self, out: &mut Vec<Part>) {
        (**self).append(out)
    }
}
impl<T: Argument + ?Sized> Argument for &mut T {
    fn append(&self, out: &mut Vec<Part>) {
        (**self).append(out)
    }
}
impl Argument for Code {
    fn append(&self, out: &mut Vec<Part>) {
        out.extend_from_slice(&self.parts)
    }
}
impl Argument for str {
    fn append(&self, out: &mut Vec<Part>) {
        if !self.trim().is_empty() {
            out.push(Part::Word(self.trim().to_owned().into()))
        }
    }
}
impl Argument for String {
    fn append(&self, out: &mut Vec<Part>) {
        self.as_str().append(out)
    }
}
macro_rules! numbers {
    ($($t:ty),*) => {$(
        impl Argument for $t {
            fn append(&self, out: &mut Vec<Part>) { out.push(Part::Number(*self as i64)); }
        }
    )*}
}
numbers!(u8, u16, u32, u64, usize, i8, i16, i32, i64, isize);
impl Argument for Cow<'_, Code> {
    fn append(&self, out: &mut Vec<Part>) {
        self.as_ref().append(out)
    }
}
impl From<&str> for Code {
    fn from(s: &str) -> Self {
        let mut c = Self::new();
        c.push_str(s);
        c
    }
}
impl From<String> for Code {
    fn from(s: String) -> Self {
        Self::from(s.as_str())
    }
}
impl FromIterator<Code> for Code {
    fn from_iter<T: IntoIterator<Item = Code>>(iter: T) -> Self {
        let mut c = Code::new();
        for item in iter {
            c.push_str(item)
        }
        c
    }
}
impl Code {
    pub fn has_constructor(&self) -> bool {
        self.contains("$copy") || self.contains("$reencode")
    }
    pub fn new() -> Self {
        Self::default()
    }
    pub fn address(part: Part) -> Self {
        Self {
            parts: vec![part],
        }
    }
    fn close(&mut self) {
        // Bind operands while the template is filled, including dynamic names.
        let leaf = match self.parts.as_slice() {
            [.., Part::Open(Op::I32Const), Part::Number(n)] => Part::I32(*n as i32),
            [.., Part::Open(Op::I64Const), Part::Number(n)] => Part::I64(*n),
            [.., Part::Open(Op::LocalGet), Part::Word(_)] => {
                let Some(Part::Word(s)) = self.parts.pop() else {
                    unreachable!()
                };
                *self.parts.last_mut().unwrap() = Part::LocalGet(s);
                return;
            }
            [.., Part::Open(Op::GlobalGet), Part::Word(_)] => {
                let Some(Part::Word(s)) = self.parts.pop() else {
                    unreachable!()
                };
                *self.parts.last_mut().unwrap() = Part::GlobalGet(s);
                return;
            }
            _ => {
                self.parts.push(Part::End);
                return;
            }
        };
        self.parts.pop();
        *self.parts.last_mut().unwrap() = leaf;
    }
    pub fn build(parts: &[Part], args: &[&dyn Argument]) -> Self {
        let mut c = Self::new();
        c.parts.reserve(parts.len());
        let mut join = false;
        for p in parts {
            if matches!(p, Part::Join) {
                join = true;
                continue;
            }
            if matches!(p, Part::End) {
                c.close();
                continue;
            }
            let before = c.parts.len();
            if let Part::Arg(i) = p {
                args[*i].append(&mut c.parts);
            } else {
                c.parts.push(p.clone());
            }
            if join && before < c.parts.len() {
                let suffix = c.parts.pop().unwrap();
                let Some(Part::Word(name)) = c.parts.last_mut() else {
                    panic!("invalid symbol prefix")
                };
                match suffix {
                    Part::Word(s) => name.to_mut().push_str(&s),
                    Part::Number(i) => {
                        use std::fmt::Write;
                        write!(name.to_mut(), "{i}").unwrap()
                    }
                    _ => panic!("invalid symbol component {suffix:?}"),
                }
            }
            join = false;
        }
        c
    }
    pub fn push_str(&mut self, s: impl Argument) {
        s.append(&mut self.parts);
    }
    pub fn append_code(&mut self, mut other: Self) -> std::fmt::Result {
        self.parts.append(&mut other.parts);
        Ok(())
    }
    pub fn is_empty(&self) -> bool {
        self.parts.is_empty()
    }
    pub fn contains(&self, word: &str) -> bool {
        self
                .parts
                .iter()
                .any(|p| matches!(p,Part::Word(s)|Part::GlobalGet(s)|Part::LocalGet(s) if s.contains(word)))
    }
    pub fn replace(&self, from: impl Argument, to: impl Argument) -> Self {
        let mut c = Self::new();
        if !self.parts.is_empty() {
            let mut key = vec![];
            from.append(&mut key);
            assert!(!key.is_empty());
            let mut input = self.parts.as_slice();
            while !input.is_empty() {
                if let Some(rest) = input.strip_prefix(key.as_slice()) {
                    to.append(&mut c.parts);
                    input = rest
                } else {
                    c.parts.push(input[0].clone());
                    input = &input[1..]
                }
            }
        }
        c
    }
    pub fn split_once(&self, key: impl Argument) -> Option<(Self, Self)> {
        let mut k = vec![];
        key.append(&mut k);
        let i = self.parts.windows(k.len()).position(|w| w == k)?;
        let code = |slice: &[Part]| Self {
            parts: slice.to_vec(),
        };
        Some((code(&self.parts[..i]), code(&self.parts[i + k.len()..])))
    }
}
pub fn data(out: &mut Code, name: Option<&str>, address: usize, bytes: &[u8]) {
    out.parts
        .push(Part::Data(Box::new((name.map(str::to_owned), address, bytes.to_vec()))));
}
fn val(s: &str) -> R<ValType<'static>> {
    match s {
        "i32" => Ok(ValType::I32),
        "i64" => Ok(ValType::I64),
        "externref" => Ok(ValType::Ref(RefType::r#extern())),
        _ => Err(format!("unsupported value type {s:?}")),
    }
}

fn id<'a>(arena: &'a Bump, s: &str, span: Span) -> R<Id<'a>> {
    s.strip_prefix('$')
        .filter(|name| !name.is_empty() && !name.contains(char::is_whitespace))
        .map(|name| Id::new(arena.alloc_str(name), span))
        .ok_or_else(|| format!("invalid template symbol {s:?}"))
}

fn word<'a>(p: Option<&'a Part>) -> R<&'a str> {
    match p {
        Some(Part::Word(s)) => Ok(s),
        _ => Err(format!("expected symbol, got {p:?}")),
    }
}
fn number(p: Option<&Part>) -> R<i64> {
    match p {
        Some(Part::Number(n)) => Ok(*n),
        _ => Err(format!("expected number, got {p:?}")),
    }
}
fn index<'a>(arena: &'a Bump, p: &Part, span: Span) -> R<Index<'a>> {
    if let Part::Number(i) = p {
        Ok(Index::Num(*i as u32, span))
    } else {
        id(arena, word(Some(p))?, span).map(Index::Id)
    }
}
fn memory_arg(args: &[Part], width: u64, span: Span) -> R<MemArg<'static>> {
    let mut align = width;
    let mut offset = 0;
    for pair in args.chunks(2) {
        let n = number(pair.get(1))? as u64;
        match word(pair.first())? {
            "align" => align = n,
            "offset" => offset = n,
            _ => return Err("memory operand".into()),
        }
    }
    Ok(MemArg {
        align,
        offset,
        target: MemArgTarget::Memory(Index::Num(0, span)),
        ordering: None,
    })
}

fn instruction<'a>(arena: &'a Bump, op: Op, s: &[Part], span: Span) -> R<I<'a>> {
    use Op::*;
    let zero = Index::Num(0, span);
    Ok(match op {
        Br => I::br(index(arena, s.first().ok_or("missing index")?, span)?),
        BrIf => I::br_if(index(arena, s.first().ok_or("missing index")?, span)?),
        BrTable => {
            let mut labels = s.iter().map(|x| index(arena, x, span)).collect::<R<Vec<_>>>()?;
            let default = labels.pop().ok_or("empty branch table")?;
            I::br_table(BrTableIndices { labels, default })
        }
        Select => I::select(SelectTypes { tys: None }),
        Return => I::return_,
        Drop => I::drop,
        Unreachable => I::unreachable,
        Call => I::call(index(arena, s.first().ok_or("missing index")?, span)?),
        ReturnCall => I::return_call(index(arena, s.first().ok_or("missing index")?, span)?),
        GlobalGet => I::global_get(index(arena, s.first().ok_or("missing index")?, span)?),
        GlobalSet => I::global_set(index(arena, s.first().ok_or("missing index")?, span)?),
        LocalGet => I::local_get(index(arena, s.first().ok_or("missing index")?, span)?),
        LocalSet => I::local_set(index(arena, s.first().ok_or("missing index")?, span)?),
        LocalTee => I::local_tee(index(arena, s.first().ok_or("missing index")?, span)?),
        DataDrop => I::data_drop(index(arena, s.first().ok_or("missing index")?, span)?),
        MemoryCopy => I::memory_copy(wast::core::MemoryCopy { src: zero, dst: zero }),
        MemoryFill => I::memory_fill(MemoryArg { mem: zero }),
        MemorySize => I::memory_size(MemoryArg { mem: zero }),
        MemoryGrow => I::memory_grow(MemoryArg { mem: zero }),
        MemoryInit => I::memory_init(wast::core::MemoryInit {
            data: index(arena, s.first().ok_or("missing index")?, span)?,
            mem: zero,
        }),
        I32Const => I::i32_const(number(s.first())? as i32),
        I64Const => I::i64_const(number(s.first())?),
        I32Add => I::i32_add,
        I32And => I::i32_and,
        I32DivS => I::i32_div_s,
        I32DivU => I::i32_div_u,
        I32Eq => I::i32_eq,
        I32Eqz => I::i32_eqz,
        I32GeS => I::i32_ge_s,
        I32GeU => I::i32_ge_u,
        I32GtS => I::i32_gt_s,
        I32GtU => I::i32_gt_u,
        I32LeU => I::i32_le_u,
        I32Load => I::i32_load(memory_arg(s, 4, span)?),
        I32Load16S => I::i32_load16_s(memory_arg(s, 2, span)?),
        I32Load16U => I::i32_load16_u(memory_arg(s, 2, span)?),
        I32Load8U => I::i32_load8_u(memory_arg(s, 1, span)?),
        I32LtS => I::i32_lt_s,
        I32LtU => I::i32_lt_u,
        I32Mul => I::i32_mul,
        I32Ne => I::i32_ne,
        I32Or => I::i32_or,
        I32RemU => I::i32_rem_u,
        I32Rotr => I::i32_rotr,
        I32Shl => I::i32_shl,
        I32ShrS => I::i32_shr_s,
        I32ShrU => I::i32_shr_u,
        I32Store => I::i32_store(memory_arg(s, 4, span)?),
        I32Store16 => I::i32_store16(memory_arg(s, 2, span)?),
        I32Store8 => I::i32_store8(memory_arg(s, 1, span)?),
        I32Sub => I::i32_sub,
        I32WrapI64 => I::i32_wrap_i64,
        I32Xor => I::i32_xor,
        I64Add => I::i64_add,
        I64And => I::i64_and,
        I64Ctz => I::i64_ctz,
        I64Popcnt => I::i64_popcnt,
        I64DivS => I::i64_div_s,
        I64DivU => I::i64_div_u,
        I64Eq => I::i64_eq,
        I64Eqz => I::i64_eqz,
        I64ExtendI32S => I::i64_extend_i32_s,
        I64ExtendI32U => I::i64_extend_i32_u,
        I64GeS => I::i64_ge_s,
        I64GeU => I::i64_ge_u,
        I64GtS => I::i64_gt_s,
        I64GtU => I::i64_gt_u,
        I64LeS => I::i64_le_s,
        I64LeU => I::i64_le_u,
        I64Load => I::i64_load(memory_arg(s, 8, span)?),
        I64Load32S => I::i64_load32_s(memory_arg(s, 4, span)?),
        I64Load32U => I::i64_load32_u(memory_arg(s, 4, span)?),
        I64Load8S => I::i64_load8_s(memory_arg(s, 1, span)?),
        I64Load8U => I::i64_load8_u(memory_arg(s, 1, span)?),
        I64LtS => I::i64_lt_s,
        I64LtU => I::i64_lt_u,
        I64Mul => I::i64_mul,
        I64Ne => I::i64_ne,
        I64Or => I::i64_or,
        I64RemS => I::i64_rem_s,
        I64RemU => I::i64_rem_u,
        I64Shl => I::i64_shl,
        I64ShrS => I::i64_shr_s,
        I64ShrU => I::i64_shr_u,
        I64Store => I::i64_store(memory_arg(s, 8, span)?),
        I64Store32 => I::i64_store32(memory_arg(s, 4, span)?),
        I64Store8 => I::i64_store8(memory_arg(s, 1, span)?),
        I64Sub => I::i64_sub,
        I64Xor => I::i64_xor,
        _ => return Err(format!("unexpected instruction {op:?}")),
    })
}

fn expression_of(instrs: Vec<I<'_>>) -> Expression<'_> {
    Expression {
        instrs: instrs.into_boxed_slice(),
        branch_hints: Box::new([]),
        instr_spans: None,
    }
}

enum Action<'a> {
    Emit(I<'a>),
    Result(Box<BlockType<'a>>),
    End,
    Function,
    FunctionResult,
    Global,
    Memory,
    Ignore,
}

/// Positions are relative to one function. Module field offsets stay stable
/// across pruning. This also covers unnamed functions and forward references.
pub(crate) type Records = std::collections::HashMap<usize, Sites>;
#[derive(Clone, Default)]
pub(crate) struct Sites {
    pub references: Vec<u32>,
    pub locals: Vec<u32>,
    pub control: Vec<u32>,
}
impl Sites {
    pub fn record(&mut self, pos: usize, i: &I<'_>) {
        let positions = match i {
            I::global_get(_) | I::global_set(_) | I::call(_) => &mut self.references,
            I::return_call(_) => {
                self.references.push(pos as u32);
                &mut self.control
            }
            I::local_get(_) | I::local_set(_) | I::local_tee(_) => &mut self.locals,
            I::block(_)
            | I::loop_(_)
            | I::if_(_)
            | I::else_(_)
            | I::end(_)
            | I::br(_)
            | I::br_if(_)
            | I::br_table(_)
            | I::return_
            | I::unreachable => &mut self.control,
            _ => return,
        };
        positions.push(pos as u32);
    }
}
/// Scan the entire body when a rewrite has invalidated recorded positions.
pub(crate) fn selected<'s, 'a, T>(body: &'s [T], positions: Option<&'a [u32]>) -> impl Iterator<Item = &'s T> + 'a
where
    's: 'a,
{
    (0..positions.map_or(body.len(), <[u32]>::len)).map(move |i| &body[positions.map_or(i, |p| p[i] as usize)])
}

#[derive(Default)]
pub(crate) struct Builder<'a> {
    // Layout is only known after all requests for shared literals have arrived.
    relocations: Vec<(usize, usize, Part)>,
    insertion: Option<usize>,
    sites: Sites,
    records: Records,
    fields: Vec<ModuleField<'a>>,
    instructions: Vec<I<'a>>,
    pending: Vec<Action<'a>>,
    name: Option<Id<'a>>,
    exports: Vec<&'a str>,
    import: Option<InlineImport<'a>>,
    params: Vec<(Option<Id<'a>>, Option<wast::token::NameAnnotation<'a>>, ValType<'a>)>,
    locals: Vec<Local<'a>>,
    results: Vec<ValType<'a>>,
    global_type: Option<GlobalType<'a>>,
    pages: Option<Limits>,
}

fn quoted(s: &str) -> R<&str> {
    s.strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .ok_or_else(|| format!("bad export or import {s:?}"))
}

fn memory_limits(args: &[Part]) -> R<Limits> {
    if !(1..=2).contains(&args.len()) {
        return Err(format!("expected memory minimum and optional maximum, got {args:?}"));
    }
    Ok(Limits {
        is64: false,
        min: number(args.first())? as u64,
        max: args.get(1).map(|value| number(Some(value)).map(|n| n as u64)).transpose()?,
    })
}

impl<'a> Builder<'a> {
    fn emit(&mut self, i: I<'a>) {
        self.sites.record(self.instructions.len(), &i);
        self.instructions.push(i);
    }
    fn finish(&mut self, span: Span, arg: &[Part]) -> R<()> {
        let action = self.pending.pop().ok_or("unbalanced template")?;
        if !arg.is_empty() {
            if !matches!(self.pending.last(), Some(Action::Memory)) {
                return Err(format!("unexpected trailing operand {arg:?}"));
            }

            self.pages = Some(memory_limits(arg)?);
        }
        let exports = |names: &mut Vec<_>| InlineExport {
            names: std::mem::take(names),
        };
        match action {
            Action::Ignore | Action::FunctionResult => (),
            Action::Result(_) => return Err("incomplete conditional".into()),
            Action::Emit(i) => self.emit(i),
            Action::End => self.emit(I::end(None)),
            Action::Function => {
                self.records.insert(span.offset(), std::mem::take(&mut self.sites));
                let ty = TypeUse {
                    index: None,
                    inline: Some(FunctionType {
                        params: std::mem::take(&mut self.params).into(),
                        results: std::mem::take(&mut self.results).into(),
                    }),
                };
                let kind = if let Some(import) = self.import.take() {
                    FuncKind::Import(import, false)
                } else {
                    FuncKind::Inline {
                        locals: std::mem::take(&mut self.locals).into(),
                        expression: expression_of(std::mem::take(&mut self.instructions)),
                    }
                };
                self.fields.push(ModuleField::Func(Func {
                    id: self.name.take(),
                    span,
                    name: None,
                    exports: exports(&mut self.exports),
                    ty,
                    kind,
                }));
            }
            Action::Global => {
                self.sites = Sites::default();
                self.fields.push(ModuleField::Global(Global {
                    id: self.name.take(),
                    span,
                    name: None,
                    exports: exports(&mut self.exports),
                    ty: self.global_type.take().ok_or("missing global type")?,
                    kind: match self.import.take() {
                        Some(import) => GlobalKind::Import(import),
                        None => GlobalKind::Inline(expression_of(std::mem::take(&mut self.instructions))),
                    },
                }));
            }
            Action::Memory => self.fields.push(ModuleField::Memory(Memory {
                id: None,
                name: None,
                span,
                exports: exports(&mut self.exports),
                kind: MemoryKind::Normal(MemoryType {
                    limits: self.pages.take().ok_or("missing memory limits")?,
                    shared: false,
                    page_size_log2: None,
                }),
            })),
        }
        Ok(())
    }

    fn open(&mut self, arena: &'a Bump, op: Op, args: &[Part], span: Span) -> R<()> {
        let first = || word(args.first());
        let action = match op {
            Op::Module => Action::Ignore,
            Op::Import => {
                let (module, field) = (first()?, word(args.get(1))?);
                self.import = Some(InlineImport {
                    module: arena.alloc_str(quoted(module)?),
                    field: arena.alloc_str(quoted(field)?),
                });
                Action::Ignore
            }
            Op::Export => {
                self.exports.push(arena.alloc_str(quoted(first()?)?));
                Action::Ignore
            }
            Op::Func => {
                if !args.is_empty() {
                    self.name = Some(id(arena, first()?, span)?);
                }
                Action::Function
            }
            Op::Memory => {
                if !args.is_empty() {
                    self.pages = Some(memory_limits(args)?);
                }
                Action::Memory
            }
            Op::Global => {
                let mut words = args.iter().map(|p| word(Some(p))).collect::<R<Vec<_>>>()?.into_iter();
                self.name = Some(id(arena, words.next().ok_or("missing global name")?, span)?);
                if let Some(t) = words.next() {
                    self.global_type = Some(GlobalType {
                        ty: val(t)?,
                        mutable: false,
                        shared: false,
                    });
                }
                Action::Global
            }
            Op::Mut => {
                self.global_type = Some(GlobalType {
                    ty: val(first()?)?,
                    mutable: true,
                    shared: false,
                });
                Action::Ignore
            }
            Op::Param | Op::Local => {
                let mut name = None;
                for part in args {
                    let word = word(Some(part))?;
                    if word.starts_with('$') {
                        name = Some(id(arena, word, span)?);
                        continue;
                    }
                    let ty = val(word)?;
                    if op == Op::Param {
                        self.params.push((name.take(), None, ty));
                    } else {
                        self.locals.push(Local {
                            id: name.take(),
                            name: None,
                            ty,
                        });
                    }
                }
                Action::Ignore
            }
            // String builtins return (ref extern), not nullable externref.
            Op::Ref if first()? == "extern" && matches!(self.pending.last(), Some(Action::FunctionResult)) => {
                self.results.push(ValType::Ref(RefType { nullable: false, ..RefType::r#extern() }));
                Action::Ignore
            }
            Op::Result => {
                let vals = args.iter().map(|p| val(word(Some(p))?)).collect::<R<Vec<_>>>()?;
                match self.pending.last_mut() {
                    Some(Action::Result(b)) => b.ty.inline.as_mut().unwrap().results = vals.into(),
                    Some(Action::End) => {
                        let Some(I::block(b) | I::loop_(b)) = self.instructions.last_mut() else {
                            return Err("missing block for result".into());
                        };
                        b.ty.inline.as_mut().unwrap().results = vals.into();
                    }
                    Some(Action::Function) => self.results.extend(vals),
                    _ => return Err("unexpected result".into()),
                }
                if matches!(self.pending.last(), Some(Action::Function)) {
                    Action::FunctionResult
                } else {
                    Action::Ignore
                }
            }
            Op::If | Op::Loop | Op::Block => {
                let label = if args.is_empty() {
                    None
                } else {
                    Some(id(arena, first()?, span)?)
                };
                let block = Box::new(BlockType {
                    label,
                    label_name: None,
                    ty: TypeUse {
                        index: None,
                        inline: Some(FunctionType {
                            params: Box::new([]),
                            results: Box::new([]),
                        }),
                    },
                });
                if op == Op::If {
                    Action::Result(block)
                } else {
                    self.emit(if op == Op::Loop {
                        I::loop_(block)
                    } else {
                        I::block(block)
                    });
                    Action::End
                }
            }
            Op::Then => {
                let Some(Action::Result(b)) = self.pending.pop() else {
                    return Err("missing if".into());
                };
                self.emit(I::if_(b));
                self.pending.push(Action::End);
                Action::Ignore
            }
            Op::Else => {
                self.emit(I::else_(None));
                Action::Ignore
            }
            _ => Action::Emit(instruction(arena, op, args, span)?),
        };
        self.pending.push(action);
        Ok(())
    }

    pub fn append(&mut self, arena: &'a Bump, code: &Code, base: &mut usize) -> R<()> {
        let mut input = code.parts.as_slice();
        while let Some((part, rest)) = input.split_first() {
            let span = Span::from_offset(*base);
            *base += 1;
            let n = rest
                .iter()
                .take_while(|p| matches!(p, Part::Word(_) | Part::Number(_)))
                .count();
            let args = &rest[..n];
            input = &rest[n..];
            *base += n;
            match part {
                Part::I32(n) => self.emit(I::i32_const(*n)),
                Part::I64(n) => self.emit(I::i64_const(*n)),
                Part::LocalGet(name) => self.emit(I::local_get(Index::Id(id(arena, name, span)?))),
                Part::GlobalGet(name) => self.emit(I::global_get(Index::Id(id(arena, name, span)?))),
                Part::Open(op) => self
                    .open(arena, *op, args, span)
                    .map_err(|e| format!("{op:?} {args:?} in {:?}: {e}", self.name))?,
                Part::Hook(_) => (),
                Part::End => self.finish(span, args)?,
                Part::Functions => {
                    if self.insertion.replace(self.fields.len()).is_some() {
                        return Err("duplicate function insertion".into());
                    }
                }
                Part::Frame(_) | Part::Table(_) => {
                    self.relocations
                        .push((self.fields.len(), self.instructions.len(), part.clone()));
                    self.emit(I::i32_const(0));
                }
                Part::Data(data) => {
                    let (name, address, bytes) = data.as_ref();
                    let id = name.as_ref().map(|n| Id::new(arena.alloc_str(n), span));
                    let kind = if id.is_some() {
                        DataKind::Passive
                    } else {
                        DataKind::Active {
                            memory: Index::Num(0, span),
                            offset: Expression::one(I::i32_const(*address as i32)),
                        }
                    };
                    self.fields.push(ModuleField::Data(Data {
                        span,
                        id,
                        name: None,
                        kind,
                        data: vec![DataVal::Integral(bytes.clone())],
                    }));
                }
                _ => return Err(format!("unbound template value {part:?}")),
            }
        }
        Ok(())
    }

    pub fn addresses(&self, layout: Option<&crate::frame_files::Layout>) -> R<Vec<i32>> {
        self.relocations.iter().map(|(_, _, part)| {
            Ok(layout.ok_or("unresolved literal address")?.address(part))
        }).collect()
    }

    fn complete(&mut self, layout: Option<&crate::frame_files::Layout>) -> R<()> {
        if !self.pending.is_empty() || !self.instructions.is_empty() {
            return Err("unfinished Wasm fragment".into());
        }
        for (field, pos, reference) in self.relocations.drain(..) {
            let Some(layout) = layout else {
                return Err("unresolved literal address".into());
            };
            let ModuleField::Func(f) = &mut self.fields[field] else {
                return Err("literal outside a function".into());
            };
            let FuncKind::Inline { expression, .. } = &mut f.kind else {
                unreachable!()
            };
            expression.instrs[pos] = I::i32_const(layout.address(&reference));
        }
        Ok(())
    }

    /// The module shell and the two groups of generated functions are emitted
    /// independently. Append fields in ABI order without replaying the bodies.
    pub fn module(
        mut self,
        mut functions: Self,
        mut expressions: Self,
        layout: Option<&crate::frame_files::Layout>,
    ) -> R<(Wat<'a>, Records)> {
        self.complete(layout)?;
        functions.complete(layout)?;
        expressions.complete(layout)?;
        if let Some(at) = self.insertion {
            self.fields.splice(at..at, functions.fields);
        } else if !functions.fields.is_empty() {
            return Err("missing function insertion point".into());
        }
        self.fields.extend(expressions.fields);
        self.records.extend(functions.records);
        self.records.extend(expressions.records);
        Ok((
            Wat::Module(Module {
                span: Span::from_offset(0),
                id: None,
                name: None,
                kind: ModuleKind::Text(self.fields),
            }),
            self.records,
        ))
    }
}

pub(crate) fn module<'a>(arena: &'a Bump, fragment: &Code) -> R<(Wat<'a>, Records)> {
    let mut builder = Builder::default();
    builder.append(arena, fragment, &mut 0)?;
    builder.module(Default::default(), Default::default(), None)
}

#[cfg(test)]
pub(crate) fn encode(fragment: &Code) -> R<Vec<u8>> {
    module(&Bump::new(), fragment)?
        .0
        .encode()
        .map_err(|err| err.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[chiburu_wasm_templates::lower]
    fn example(n: i32) -> Code {
        let condition = format!("(i32.lt_s (local.get $x) (i32.const {n}))");
        format!(
            r#"(module
            (func $choose (export "choose") (param $x i32) (result i32)
              (block $exit (result i32)
                (if (result i32) {condition}
                  (then (i32.add (local.get $x) (i32.const 1)))
                  (else (i32.sub (local.get $x) (i32.const 1)))))))"#
        )
    }

    #[test]
    fn typed_emission_preserves_operand_order_and_control_flow() {
        let code = example(-11);
        assert!(code.parts.contains(&Part::I32(-11)));
        let expected = wat::parse_str(r#"(module
            (func $choose (export "choose") (param $x i32) (result i32)
              (block $exit (result i32)
                (if (result i32) (i32.lt_s (local.get $x) (i32.const -11))
                  (then (i32.add (local.get $x) (i32.const 1)))
                  (else (i32.sub (local.get $x) (i32.const 1)))))))"#).unwrap();
        assert_eq!(encode(&code).unwrap(), expected);
    }

    #[test]
    fn runtime_patch_with_digits_is_applied_once() {
        #[chiburu_wasm_templates::lower]
        fn template() -> Code {
            "(module (func (result i32)
 ;; JS_VALID_UTF8
))"
            .replace(";; JS_VALID_UTF8", "(i32.const 1)")
        }
        let expected = wat::parse_str("(module (func (result i32) (i32.const 1)))").unwrap();
        assert_eq!(encode(&template()).unwrap(), expected);
    }

    #[test]
    fn raw_data_cannot_be_interpreted_as_commands() {
        #[chiburu_wasm_templates::lower]
        fn template(payload: &Code) -> Code {
            format!("(module (memory 1) {payload})")
        }
        let bytes: Vec<_> = (0..=255u8).collect();
        let mut payload = Code::new();
        data(&mut payload, None, 16, &bytes);
        data(&mut payload, Some("passive"), 0, &bytes);
        let escaped: String = bytes.iter().map(|b| format!("\\{b:02x}")).collect();
        let expected = wat::parse_str(format!(
            r#"(module (memory 1)
            (data (i32.const 16) "{escaped}") (data $passive "{escaped}"))"#
        ))
        .unwrap();
        assert_eq!(encode(&template(&payload)).unwrap(), expected);
    }

    #[test]
    fn records_forward_calls_reads_writes_and_control_in_execution_order() {
        #[chiburu_wasm_templates::lower]
        fn program(offset: u32) -> Code {
            format!(
                r#"(module
                (memory 1)
                (global $g (mut i32) (i32.const 0))
                (func $dead (drop (global.get $g)))
                (func $entry (export "entry") (local $x i32)
                    (local.set $x (call $later))
                    (if (local.get $x)
                        (then (global.set $g (call $later)))
                        (else (global.set $g (i32.load offset={offset} (i32.const 0))))))
                (func $later (result i32) (global.get $g)))"#
            )
        }
        let code = program(12);
        let arena = Bump::new();
        let (mut module, records) = module(&arena, &code).unwrap();
        let Wat::Module(m) = &mut module else { unreachable!() };
        let ModuleKind::Text(fields) = &mut m.kind else {
            unreachable!()
        };
        let ModuleField::Func(f) = &fields[3] else {
            unreachable!()
        };
        let sites = &records[&f.span.offset()];
        assert_eq!(sites.references, [0, 4, 5, 9]);
        assert_eq!(sites.locals, [1, 2]);
        assert_eq!(sites.control, [3, 6, 10]);
        let unused = crate::wasm_prune::unused(fields, Some(&records));
        assert_eq!(unused, crate::wasm_prune::unused(fields, None));
        assert_eq!(unused.unwrap().1, 1);
        crate::wasm_temporaries::placement::place(fields, &[], Some(records), None).unwrap();
        let wasm = module.encode().unwrap();
        wasmparser::Validator::new().validate_all(&wasm).unwrap();
    }

    #[test]
    fn never_falls_back_to_parsing_wat() {
        assert!(encode(&Code {
            parts: vec![Part::Open(Op::Module)],
            ..Default::default()
        })
        .is_err());
    }
}
