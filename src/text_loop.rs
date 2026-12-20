//! Typed lowering for Ruby loops over private strings and collections.
//! Join register types on CFG edges, including backedges. Keep the original
//! branches, early returns and nested loops. A failed proof leaves the method
//! to ordinary symbolic dispatch.
use crate::{
    builtins::Failure, dynamic, expr::{self, Encoding, Expr, Types},
    flow::{Flow, Record}, machine::{Machine, Step}, opcode::Opcode,
    regexp_binary_atoms::{self as atoms, Language, Mask}, value::Value,
};
use serde::{Deserialize, Serialize};
use std::{collections::{BTreeMap, VecDeque}, rc::Rc};

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Program {
    pub(crate) registers: usize,
    pub(crate) code: Vec<(usize, Op)>,
    pub(crate) symbols: Vec<String>,
    pub(crate) loops: BTreeMap<usize, usize>,
    pub(crate) projected: bool,
    pub(crate) binary: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub(crate) enum Op {
    Skip, Copy(usize), Const(u32), NewString, EmptyLiteral,
    Jump(usize), Branch(usize, bool, bool),
    ReturnNil, ReturnArray, ReturnMap,
    Translate(u8,u8), Index(Mask, bool, bool), ByteIndex(u8, u8, bool, bool), Consume, TakeBytes, First, Capture,
    CompareByte(u8), Empty, Trim(Mask, bool, bool, bool), Chomp(u8), DropLast, Lower,
    Append, Add, NextByte, Greater, NewArray, Push, NewMap, Lookup, Store,
    Intern(Vec<(Vec<u8>, u32)>,bool),
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Kind {
    Unknown, Nil, Input, OptionalInput, Text, Fresh, Folded, StringClass, Literal(Vec<u8>),
    Origin, Indexed(usize), Offset(usize, bool),
    Natural(Option<u32>), Position(usize), Boolean, Byte,
    Pattern(Vec<u8>), Table(Vec<(Vec<u8>, u32)>), Symbol, OptionalSymbol(usize),
    Map, Array, OptionalArray(usize),
}

impl Kind {
    fn join(&self, other: &Self) -> Self {
        use Kind::*;
        if self == other { return self.clone() }
        match (self, other) {
            (Text | Fresh | Origin | Indexed(_), Text | Fresh | Origin | Indexed(_)) => Text,
            (Natural(_), Natural(_)) => Natural(None),
            _ => Unknown,
        }
    }

    fn refine(&mut self, condition: &Kind, truth: bool, byte_indices: bool) {
        if self != condition { return; }
        *self = match self {
            Self::OptionalInput if truth => Self::Input,
            Self::OptionalSymbol(_) if truth => Self::Symbol,
            Self::OptionalArray(_) if truth => Self::Array,
            Self::Position(site) if truth && byte_indices => Self::Offset(*site, false),
            Self::Position(_) if truth => Self::Natural(None),
            Self::OptionalInput | Self::OptionalSymbol(_) | Self::OptionalArray(_) => Self::Nil,
            _ => return,
        };
    }
}

fn atom(source: &[u8]) -> Option<Mask> {
    let mut rest = source;
    let mask = atoms::atom(&mut rest, Language::Scanner)?;
    (rest.is_empty() && mask[16..].iter().all(|b| *b == 0)).then_some(mask)
}

fn trim(source: &[u8]) -> Option<Op> {
    if let Some(s) = source.strip_prefix(br"\A") {
        Some(Op::Trim(atom(s.strip_suffix(b"+")?)?, true, false, true))
    } else {
        Some(Op::Trim(atom(source.strip_suffix(br"+\z")?)?, false, true, true))
    }
}

fn byte(bytes: &[u8]) -> Option<u8> {
    let [ch] = bytes else { return None };
    ch.is_ascii().then_some(*ch)
}

fn table(m: &mut Machine, constant: Value, symbols: &mut Vec<String>) -> Option<Kind> {
    if constant == Value::Class("String".into()) { return Some(Kind::StringClass) }
    let value = m.materialize(&constant).ok()?;
    let obj = m.state.object(&value).ok()?;
    if obj.kind != "Hash" || obj.class != "Hash" || obj.default != Value::Nil
        || !m.state.frozen.contains(&value.local().ok()?) || obj.pairs.len() > 64
        || !obj.site.is_empty()
    { return None; }
    let mut pairs = Vec::new();
    for (key, val) in obj.pairs.clone() {
        let Value::Symbol(name) = val else { return None };
        let key = m.materialize(&key).ok()?;
        let bytes = m.expressions.borrow().literal_bytes(&key)?;
        if !bytes.is_ascii() { return None; }
        let id = match symbols.iter().position(|s| s == name.as_ref()) {
            Some(i) => i,
            None => { symbols.push(name.to_string()); symbols.len() - 1 }
        };
        pairs.push((bytes, 1 + id as u32));
    }
    Some(Kind::Table(pairs))
}

fn call(m: &mut Machine, receiver: &Kind, name: &str, args: &[Kind], pc: usize) -> Option<(Kind, Op)> {
    use Kind::*;
    let receiver = match receiver {
        Origin | Indexed(_) if !matches!(args, [_, Offset(..)]) => &Text,
        ty => ty,
    };
    let class = match receiver {
        Text | Fresh | Input | Indexed(_) => "String",
        Natural(_) | Offset(..) => "Integer",
        Byte => "String",
        Table(_) | Map => "Hash",
        Array => "Array",
        StringClass => {
            let owner = m.world.owner(&Value::Class("String".into()), &m.state).ok()?;
            dynamic::verify(m, &owner, "new", false).ok()?;
            dynamic::verify(m, "String", "initialize", true).ok()?;
            return (name == "new" && args.is_empty()).then(|| (Text, Op::NewString));
        }
        _ => return None,
    };
    dynamic::verify(m, class, name, false).ok()?;
    Some(match (receiver, name, args) {
        (Input, "to_s", []) => (Input, Op::Skip),
        (Input | Text | Fresh, "tr", [Literal(from), Literal(to)]) =>
            (Text, Op::Translate(byte(from)?, byte(to)?)),
        (Text | Fresh, "empty?", []) => (Boolean, Op::Empty),
        (Indexed(site), "slice!", [Natural(Some(0)), Offset(index, _)]) if site == index =>
            (Fresh, Op::TakeBytes),
        (Offset(site, false), "+", [Natural(Some(1))]) => (Offset(*site, true), Op::NextByte),
        (Text | Fresh, "slice!", [Natural(Some(0)), Natural(_)]) => (Fresh, Op::Consume),
        (Text | Fresh, "index", [Literal(s)]) => {
            let needle = byte(s)?;
            (Position(pc), Op::Index(atoms::mask(|b| b == needle), false, false))
        }
        (Text | Fresh, "index", [Pattern(s)]) => {
            let capture = s.strip_prefix(b"(").and_then(|s| s.strip_suffix(b")"));
            (Position(pc), Op::Index(atom(capture.unwrap_or(s))?, true, capture.is_some()))
        }
        (Text | Fresh, "[]", [Natural(Some(0))]) => (Byte, Op::First),
        (Byte, "==", [Literal(c)]) => (Boolean, Op::CompareByte(byte(c)?)),
        (Text | Fresh, "sub!", [Pattern(pat), Literal(replacement)]) if replacement.is_empty() =>
            (Unknown, trim(pat)?),
        (Text | Fresh, "chomp!", [Literal(s)]) if !matches!(s.as_slice(), b"\n" | b"\r") =>
            (Unknown, Op::Chomp(byte(s)?)),
        (Text | Fresh, "strip!" | "lstrip!" | "rstrip!", []) => (
            Unknown, Op::Trim(atoms::mask(|b| matches!(b, 0 | 9..=13 | 32)), name != "rstrip!", name != "lstrip!",false)),
        (Fresh, "downcase!", []) => {
            for helper in ["downcase", "__core_ruby_string_case", "__core_string_unicode_case"] {
                dynamic::verify(m, "String", helper, true).ok()?;
            }
            (Unknown, Op::Lower)
        }
        (Text | Fresh, "<<", [Text | Fresh | Origin | Indexed(_)]) => (Text, Op::Append),
        (Natural(_), "+", [Natural(_)]) => (Natural(None), Op::Add),
        (Natural(_), ">", [Natural(Some(_))]) => (Boolean, Op::Greater),
        (Table(pairs), "[]", [Text | Fresh | Origin | Indexed(_)]) => (OptionalSymbol(pc), Op::Intern(pairs.clone(), false)),
        // The only non-ASCII code point with an all-ASCII lowercase
        // mapping in the pinned table is U+212A (Kelvin sign) -> k.
        (Table(pairs), "[]", [Folded]) if pairs.iter().all(|(k, _)| !k.contains(&b'k')) =>
            (OptionalSymbol(pc), Op::Intern(pairs.clone(), true)),
        (Map, "[]", [Symbol]) => (OptionalArray(pc), Op::Lookup),
        (Map, "[]=", [Symbol, Array]) => (Array, Op::Store),
        (Array, "<<", [Text | Fresh | Origin | Indexed(_)]) => (Array, Op::Push),
        _ => return None,
    })
}

fn transfer(m: &mut Machine, r: &Record, owner: &str, flow: &Flow, pc: usize,
            regs: &mut [Kind], symbols: &mut Vec<String>, byte_indices: bool) -> Option<(usize, Op)> {
    use Opcode::*;
    let row = &r.instructions[pc];
    let q = row.args.as_ref();
    let a = *q.first().unwrap_or(&0) as usize;
    let b = *q.get(1).unwrap_or(&0) as usize;
    let name = || r.symbols.get(b).map(String::as_str);
    let (mut kind, mut action) = match row.op {
        Enter if pc == 0 && q == [1 << 18] => return Some((0, Op::Skip)),
        Nop => return Some((0, Op::Skip)),
        LoadNil => (Kind::Nil, Op::Const(0)),
        LoadI0 | LoadI1 | LoadI2 | LoadI3 | LoadI4 | LoadI5 | LoadI6 | LoadI7 | LoadI8 | LoadI16 => {
            let n = match row.op {
                LoadI0 => 0, LoadI1 => 1, LoadI2 => 2, LoadI3 => 3,
                LoadI4 => 4, LoadI5 => 5, LoadI6 => 6, LoadI7 => 7,
                _ if b < 32768 => b as u32, _ => return None,
            };
            (Kind::Natural(Some(n)), Op::Const(n))
        }
        Move => match regs.get(b)? {
            Kind::Unknown => return None,
            Kind::Literal(bytes) if bytes.is_empty() => {
                // Materialize a literal only when moved to a text local.
                // A second read from the same temporary would need an alias.
                regs[b] = Kind::Unknown;
                (Kind::Text, Op::EmptyLiteral)
            }
            ty => (ty.clone(), Op::Copy(b)),
        },
        StringLiteral => {
            let bytes = crate::value::unhex(r.pool.get(b)?.get("bytes")?.as_str()?).ok()?;
            (Kind::Literal(bytes), Op::Skip)
        }
        GetConstant => {
            let value = crate::application::lexical(&mut m.world, r.id, name()?).ok()?;
            (table(m, value, symbols)?, Op::Skip)
        }
        GetGlobal => {
            dynamic::verify(m, "MatchData", "__group", true).ok()?;
            *regs.get_mut(a+1)? = Kind::Unknown;
            (Kind::Byte, Op::Capture)
        }
        Hash if b == 0 => (Kind::Map, Op::NewMap),
        Array if b == 0 => (Kind::Array, Op::NewArray),
        Add => call(m, regs.get(a)?, "+", regs.get(a+1..a+2)?, pc)?,
        SendSelf if q.get(2) == Some(&3) => {
            let [Kind::Literal(source), Kind::Natural(Some(0)), Kind::Literal(token)] = regs.get(a+1..a+4)? else { return None };
            let selector = name()?;
            let id = selector.strip_prefix("__chiburu_regexp_literal_")?.strip_suffix("__")?;
            if id.as_bytes() != token || m.world.lookup(owner, selector, true, true, false, None).ok()?.is_some() {
                return None;
            }
            crate::queries::check_regexp_site(m, r, pc, selector, 0, id).ok()?;
            (Kind::Pattern(source.clone()), Op::Skip)
        }
        Send | SendZero => {
            let end = a.checked_add(1)?.checked_add(*q.get(2).unwrap_or(&0) as usize)?;
            call(m, regs.get(a)?, name()?, regs.get(a+1..end)?, pc)?
        }
        Jump | JumpUnwind => return Some((0, Op::Jump(flow.targets[pc]?))),
        JumpIf | JumpNot => {
            let position = match regs.get(a)? {
                Kind::Boolean | Kind::OptionalArray(_) | Kind::OptionalSymbol(_) | Kind::OptionalInput | Kind::Input => false,
                Kind::Position(_) => true,
                _ => return None,
            };
            return Some((a, Op::Branch(flow.targets[pc]?, row.op == JumpIf, position)));
        }
        Return | ReturnBlock => return Some((a, match regs.get(a)? {
            Kind::Nil => Op::ReturnNil,
            Kind::Map => Op::ReturnMap,
            Kind::Array => Op::ReturnArray,
            _ => return None,
        })),
        ReturnNil => return Some((0, Op::ReturnNil)),
        _ => return None,
    };
    // A byte offset is valid only on the very same unmodified receiver.
    // Track copies of a single origin within each straight-line region.
    // A successful ASCII search can feed slice!(0, i) or slice!(0, i+1).
    // Other observations fail this proof and use character indices instead.
    if byte_indices {
        match action {
            Op::Copy(src) if kind == Kind::Text => {
                for ty in regs.iter_mut() {
                    if *ty == Kind::Origin { *ty = Kind::Text; }
                }
                regs[src] = Kind::Origin;
                kind = Kind::Origin;
            }
            Op::Index(mask, regex, capture) => {
                let mut bytes = (0u8..128).filter(|&b| atoms::contains(&mask, b));
                let first = bytes.next()?;
                let second = bytes.next().unwrap_or(first);
                if bytes.next().is_some() { return None; }
                action = Op::ByteIndex(first, second, regex, capture);
                if regs[a] == Kind::Origin {
                    for ty in regs.iter_mut() {
                        if *ty == Kind::Origin { *ty = Kind::Indexed(pc); }
                    }
                }
            }
            Op::Consume | Op::TakeBytes | Op::Append | Op::Trim(..) | Op::Chomp(_) | Op::Lower => {
                for ty in regs.iter_mut() {
                    if matches!(ty, Kind::Indexed(_)) { *ty = Kind::Text; }
                }
            }
            _ => {}
        }
    }
    // Fresh denotes all aliases of the most recent private slice in a
    // straight-line region. Once stored, it can be read via an Array too.
    // Defer downcase! only for unescaped slices. Folded is accepted solely
    // by a proven ASCII lookup, never by append, output, or a byte operation.
    if matches!(action, Op::Consume | Op::TakeBytes | Op::Push | Op::Append | Op::Lower) {
        for ty in regs.iter_mut() {
            if *ty == Kind::Fresh {
                *ty = if matches!(action, Op::Lower) { Kind::Folded } else { Kind::Text };
            }
        }
    }
    *regs.get_mut(a)? = kind;
    Some((a, action))
}

fn analyze(m: &mut Machine, r: &Rc<Record>, owner: &str, optional: bool, byte_indices: bool) -> Option<Program> {
    let flow = m.flow_for(r);
    if !flow.valid || !r.children.is_empty() || !r.catch_handlers.is_empty()
        || !(2..=128).contains(&r.nregs) || r.instructions.len() > 1024
    { return None; }
    // Only natural loops with a single unconditional latch. No branch
    // can enter the interior or skip a loop's initial register setup.
    let mut loops = BTreeMap::new();
    for (pc, row) in r.instructions.iter().enumerate() {
        if row.core_fixed.is_some() || row.core_operation.is_some() || row.aot_jump_target.is_some() {
            return None;
        }
        if let Some(to) = flow.targets[pc] {
            if to >= r.instructions.len() { return None; }
            if to <= pc && (to == 0 || to == pc || row.op != Opcode::Jump || loops.insert(to, pc).is_some()) {
                return None;
            }
        }
    }
    if loops.is_empty() || loops.len() > 16 { return None; }
    for (&head, &end) in &loops {
        for (pc, target) in flow.targets.iter().enumerate() {
            if target.is_some_and(|to| to > head && to <= end && !(head..=end).contains(&pc)) {
                return None;
            }
        }
    }

    let targets: std::collections::BTreeSet<_> = flow.targets.iter().flatten().copied().collect();
    let n = r.instructions.len();
    // Contract each verified $1 read into one capture. Keep the original
    // instruction offsets, and reject jumps into the contracted sequence.
    let mut skip = vec![false; n];
    for (pc, row) in r.instructions.iter().enumerate() {
        if row.op != Opcode::GetGlobal { continue; }
        crate::regexp::match_group(r, pc, 1)?;
        if flow.targets[pc + 1] != Some(pc + 4)
            || (pc + 1..pc + 4).any(|i| targets.contains(&i)) { return None; }
        skip[pc + 1..pc + 4].fill(true);
    }
    let mut code = vec![(0, Op::Skip); n];
    let mut states = vec![None; n];
    let mut start = vec![Kind::Unknown; r.nregs];
    start[1] = if optional { Kind::OptionalInput } else { Kind::Input };
    states[0] = Some(start);
    let mut pending = VecDeque::from([0]);
    let mut symbols = Vec::new();
    let mut visits = 0;
    while let Some(pc) = pending.pop_front() {
        visits += 1;
        if visits > n * 12 { return None; }
        let mut state = states[pc].clone()?;
        let (a, op) = if skip[pc] { (0, Op::Skip) } else {
            transfer(m, r, owner, &flow, pc, &mut state, &mut symbols, byte_indices)?
        };
        let mut edge = |to: usize, mut next: Vec<Kind>| -> Option<()> {
            if matches!(op, Op::Jump(_) | Op::Branch(..)) || targets.contains(&to) {
                for ty in &mut next {
                    if matches!(ty, Kind::Fresh | Kind::Origin) { *ty = Kind::Text; }
                }
            }
            // An optional result is correlated with copies made on this
            // iteration, never with a result on a previous iteration.
            if to <= pc {
                for ty in &mut next {
                    if matches!(ty, Kind::Indexed(_) | Kind::Offset(..) | Kind::Position(_) | Kind::OptionalArray(_) | Kind::OptionalSymbol(_)) {
                        *ty = Kind::Unknown;
                    }
                }
            }
            let entry = states.get_mut(to)?;
            if let Some(old) = entry {
                let mut changed = false;
                for (previous, incoming) in old.iter_mut().zip(next) {
                    let joined = previous.join(&incoming);
                    changed |= *previous != joined;
                    *previous = joined;
                }
                if !changed { return Some(()); }
            } else { *entry = Some(next); }
            pending.push_back(to);
            Some(())
        };
        match op {
            Op::Jump(to) => edge(to, state)?,
            Op::Branch(to, truth, _) => {
                let test = state[a].clone();
                let mut taken = state.clone();
                for ty in &mut taken { ty.refine(&test, truth, byte_indices); }
                for ty in &mut state { ty.refine(&test, !truth, byte_indices); }
                edge(to, taken)?;
                edge(pc + 1, state)?;
            }
            Op::ReturnMap | Op::ReturnArray | Op::ReturnNil => {}
            _ => edge(pc + 1, state)?,
        }
        code[pc] = (a, op);
    }
    if states.iter().any(Option::is_none) { return None; }
    // For a fresh prefix ending at index(literal) + 1, chomp!(literal)
    // always succeeds. Only copies and literal setup may intervene. Fresh
    // is invalidated on every control-flow boundary and on publication.
    for pc in 0..n {
        let (a, Op::Chomp(ch)) = code[pc] else { continue };
        if states[pc].as_ref()?[a] != Kind::Fresh { continue; }
        let Some(prefix) = (0..pc).rev().find(|&i| !matches!(code[i].1, Op::Copy(_) | Op::Skip)) else {
            continue;
        };
        let (src, Op::TakeBytes) = code[prefix] else { continue };
        let Kind::Offset(site, true) = states[prefix].as_ref()?[src + 2] else { continue };
        if matches!(code[site].1, Op::ByteIndex(x, y, ..) if x == ch && y == ch) {
            code[pc].1 = Op::DropLast;
        }
    }
    let projected = code.iter().any(|(_, op)| matches!(op, Op::ReturnMap));
    let array = code.iter().any(|(_, op)| matches!(op, Op::ReturnArray));
    if projected == array || symbols.len() > 256 { return None; }
    for (class, names) in [
        ("String", &["hash","eql?"][..]), ("Symbol", &["hash","eql?"][..]),
        ("NilClass", &["=="][..]), ("Hash", &["default"][..]),
    ] {
        for name in names { dynamic::verify(m, class, name, false).ok()?; }
    }
    Some(Program { registers: r.nregs, code, symbols, loops, projected, binary: false })
}

impl Program {
    // String.new and all substrings of binary input are binary. The one
    // exception is an empty source literal. Follow copies of these literals
    // separately: a nonempty needle cannot match one, so the successful
    // edge of an index test cannot publish such a value.
    fn binary_results(&self) -> bool {
        use Op::*;
        let mut pending = Vec::new();
        for (i, (a, op)) in self.code.iter().enumerate() {
            if matches!(op, EmptyLiteral) { pending.push((i + 1, 1u128 << a, 0u128)); }
        }
        let mut seen = std::collections::BTreeSet::new();
        while let Some((pc, mut empty, mut missing)) = pending.pop() {
            if empty == 0 || !seen.insert((pc, empty, missing)) { continue; }
            if seen.len() > self.code.len() * 4 { return false; }
            let (a, ref op) = self.code[pc];
            let dest = 1u128 << a;
            match op {
                ReturnMap | ReturnArray | ReturnNil => continue,
                Jump(to) => { pending.push((*to, empty, missing)); continue; }
                Branch(to, truth, _) => {
                    if missing & dest == 0 || !truth { pending.push((*to, empty, missing)); }
                    if missing & dest != 0 && !truth { continue; }
                }
                Copy(src) => {
                    empty = (empty & !dest) | ((empty >> src & 1) << a);
                    missing = (missing & !dest) | ((missing >> src & 1) << a);
                }
                Push | Append if empty & (dest | (dest << 1)) != 0 => return false,
                Index(..) | ByteIndex(..) => {
                    missing = (missing & !dest) | (empty & dest);
                    empty &= !dest;
                }
                Skip | Translate(..) | Consume | TakeBytes => {}
                _ => { empty &= !dest; missing &= !dest; }
            }
            pending.push((pc + 1, empty, missing));
        }
        true
    }

    fn demanded_translation(&self) -> bool {
        let mut pc = 0;
        // Before any producer other than moves and literals, the only
        // branchable value is the original input, known non-nil here.
        while let Some((_, op)) = self.code.get(pc) {
            match op {
                Op::Translate(..) => return true,
                Op::Skip | Op::Const(_) | Op::Copy(_) | Op::NewMap | Op::NewArray => pc += 1,
                Op::Branch(to, true, false) | Op::Jump(to) if *to > pc => pc = *to,
                Op::Branch(_, false, false) => pc += 1,
                _ => return false,
            }
        }
        false
    }
}

pub(crate) fn send(
    m: &mut Machine, rid: u64, owner: &str, input: &Value, destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some(types) = expr::types(input) else { return Ok(None) };
    if m.contracts.is_none() || m.world.request_dispatch_changed
        || !types.subset(Types::OPTIONAL_BYTES) || !types.contains(Types::BYTES)
    { return Ok(None); }
    let Some(record) = m.records.get(&rid).cloned() else { return Ok(None) };
    if !record.symbols.iter().any(|s| s == "slice!" || s == "sub!") { return Ok(None); }
    let optional = types.contains(Types::NIL);
    let Some(mut program) = analyze(m, &record, owner, optional, true)
        .or_else(|| analyze(m, &record, owner, optional, false)) else {
        return Ok(None);
    };
    let binary = m.expressions.borrow().encoding(input) == Some(Encoding::Binary);
    program.binary = binary && program.binary_results();
    let validate = !binary && !m.expressions.borrow().known_valid(input);
    // An eager invalid-encoding exception is only sound when the non-nil
    // path must translate the input before any observable result.
    if validate && !program.demanded_translation() { return Ok(None); }
    let projection = if program.projected {
        let Some(Value::Symbol(name)) = crate::hash_keys::optional_lookup_key(m, destination)
            else { return Ok(None) };
        Some(name)
    } else { None };
    let key = projection.as_ref().and_then(|name|
        program.symbols.iter().position(|s| s == name.as_ref())).map_or(0, |i| i as u32 + 1);
    let result = m.expressions.borrow_mut().fresh(
        Expr::TextLoop { input: input.clone(), program: Rc::new(program), key },
        Types::ARRAY.union(Types::NIL),
    );
    let result = if let Some(name) = projection {
        crate::hash_keys::build_scalar_literal(m, vec![(Value::Symbol(name), result)])?
    } else { result };
    if validate {
        return crate::string_encoding::checked_optional_result(m, input, result, destination);
    }
    crate::arrays::returning(m, result, destination)
}
