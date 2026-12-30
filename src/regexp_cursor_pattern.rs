//! Compile cursor-anchored byte patterns with disjoint alternatives and
//! unambiguous greedy repetitions. Every iteration must consume a byte.
use crate::regexp_binary_atoms::{atom, contains, mask, Language, Mask};
use crate::regexp_syntax::take;
use std::{collections::HashMap, rc::Rc};

#[derive(PartialEq)]
enum Part {
    Byte(Mask),
    Seq(Vec<Part>),
    Either(Vec<Part>),
    Repeat(Box<Part>, u8),
    Capture(u8, Box<Part>),
}

const EMPTY: Mask = [0; 32];
fn union(a: Mask, b: Mask) -> Mask { std::array::from_fn(|i| a[i] | b[i]) }
fn separate(a: &Mask, b: &Mask) -> bool { a.iter().zip(b).all(|(a,b)| a & b == 0) }

impl Part {
    // Once the first byte matches, a single atom and its repetitions cannot
    // fail halfway through an iteration. A sequence such as "ab" can.
    fn accepts_on_first_byte(&self) -> bool {
        match self {
            Self::Byte(_) => true,
            Self::Repeat(part, _) | Self::Capture(_, part) => part.accepts_on_first_byte(),
            Self::Seq(parts) => matches!(parts.as_slice(), [part] if part.accepts_on_first_byte()),
            Self::Either(parts) => parts.iter().all(Self::accepts_on_first_byte),
        }
    }

    fn first(&self) -> (Mask, bool) {
        match self {
            Self::Byte(mask) => (*mask, false),
            Self::Seq(parts) => {
                let mut set = EMPTY;
                for part in parts {
                    let (first, nullable) = part.first();
                    set = union(set, first);
                    if !nullable { return (set, false); }
                }
                (set,true)
            }
            Self::Either(parts) => parts.iter().map(Self::first)
                .fold((EMPTY,false), |(a,n),(b,m)| (union(a,b),n || m)),
            Self::Repeat(part, kind) => (part.first().0, *kind != b'+'),
            Self::Capture(_, part) => part.first(),
        }
    }
}

// Factor (?:XY)?X into X(?:YX)? when the common prefix X has no
// captures. Greedy order still tests the longer branch first. The emitter
// checks disjoint starts and non-nullable tails on the factored sequence,
// so an incomplete suffix can never require a retry of the shorter arm.
fn factor_optional_prefix(parts: &mut [Part]) {
    for i in 0..parts.len() {
        let (left, right) = parts.split_at_mut(i + 1);
        let Part::Repeat(body, b'?') = &mut left[i] else { continue };
        let Part::Seq(items) = body.as_mut() else { continue };
        let common = items.iter().zip(right.iter()).take_while(|(x, y)| {
            let simple = match x {
                Part::Byte(_) => true,
                Part::Repeat(atom, _) => matches!(atom.as_ref(), Part::Byte(_)),
                _ => false,
            };
            simple && x == y
        }).count();
        if common > 0 && common < items.len() {
            items.rotate_left(common);
            parts[i..=i + common].rotate_left(1);
        }
    }
}

struct Parser<'a> { source: &'a [u8], groups: u8, folded: bool, dot_all: bool, binary: bool }

impl Parser<'_> {
    fn parse(&mut self, depth: u8) -> Option<Part> {
        if depth > 16 { return None; }
        let mut branches = Vec::new();
        loop {
            let mut parts = Vec::new();
            while !matches!(self.source.first(), None | Some(b')' | b'|')) {
                let mut part = if take(&mut self.source,b"(") {
                    let capture = if take(&mut self.source,b"?:") { None } else {
                        self.groups += 1;
                        if self.groups > 8 { return None; }
                        Some(self.groups)
                    };
                    let body = self.parse(depth+1)?;
                    if !take(&mut self.source,b")") { return None; }
                    if let Some(index) = capture { Part::Capture(index, Box::new(body)) } else { body }
                } else {
                    let mut set = if self.dot_all && take(&mut self.source, b".") {
                        [u8::MAX; 32]
                    } else {
                        atom(&mut self.source, Language::Scanner)?
                    };
                    if self.folded {
                        set = mask(|b| contains(&set,b) || contains(&set,b.to_ascii_lowercase()) || contains(&set,b.to_ascii_uppercase()));
                    }
                    self.binary |= set[16..].iter().any(|byte| *byte != 0);
                    Part::Byte(set)
                };
                if let Some(&kind @ (b'*' | b'+' | b'?')) = self.source.first() {
                    if part.first().1 { return None; }
                    self.source = &self.source[1..];
                    part = Part::Repeat(Box::new(part),kind);
                }
                parts.push(part);
            }
            factor_optional_prefix(&mut parts);
            branches.push(Part::Seq(parts));
            if !take(&mut self.source,b"|") { break; }
        }
        Some(if branches.len() == 1 { branches.pop()? } else { Part::Either(branches) })
    }
}

// Each 36-byte instruction is [opcode, next, alternate, capture slot, mask].
struct Program(Vec<[u8; 36]>);
impl Program {
    fn push(&mut self, op: u8, next: u8, other: u8, slot: u8, set: Mask) -> Option<u8> {
        let index = u8::try_from(self.0.len()).ok()?;
        let mut row = [0; 36];
        row[..4].copy_from_slice(&[op,next,other,slot]);
        row[4..].copy_from_slice(&set);
        self.0.push(row);
        Some(index)
    }
    fn emit(&mut self, part: &Part, next: u8, follow: Mask, suffix_nullable: bool) -> Option<u8> {
        match part {
            Part::Byte(set) => self.push(1,next,0,0,*set),
            Part::Seq(parts) => {
                let mut target = next;
                let mut after = follow;
                let mut can_end = suffix_nullable;
                for part in parts.iter().rev() {
                    target = self.emit(part,target,after,can_end)?;
                    let (first,nullable) = part.first();
                    after = if nullable { union(first,after) } else { first };
                    can_end &= nullable;
                }
                Some(target)
            }
            Part::Capture(i, body) => {
                let end = self.push(3,next,0,2*i+1,EMPTY)?;
                let body = self.emit(body,end,follow,suffix_nullable)?;
                self.push(3,body,0,2*i,EMPTY)
            }
            Part::Repeat(body, kind) => {
                let (first,nullable) = body.first();
                if nullable || !separate(&first,&follow) { return None; }
                // On "abac", /(?:ab)+/ must fall back to its last complete
                // iteration. The byte machine has no capture rollback.
                if suffix_nullable && !body.accepts_on_first_byte() { return None; }
                let branch = self.push(2,0,next,0,first)?;
                let entry = if *kind == b'?' { self.emit(body,next,follow,suffix_nullable)? }
                    else { self.emit(body,branch,union(first,follow),suffix_nullable)? };
                self.0[branch as usize][1] = entry;
                Some(if *kind == b'+' { entry } else { branch })
            }
            Part::Either(parts) => {
                let mut used = EMPTY;
                let mut entry = 0; // mismatch instruction
                for part in parts.iter().rev() {
                    let (first,nullable) = part.first();
                    if nullable || !separate(&first,&used) { return None; }
                    used = union(first,used);
                    let yes = self.emit(part,next,follow,suffix_nullable)?;
                    entry = self.push(2,yes,entry,0,first)?;
                }
                Some(entry)
            }
        }
    }
}

#[derive(Clone, Debug)]
pub(crate) struct Pattern {
    pub table: Rc<Vec<u8>>,
    pub binary_only: bool,
}

// Analysis may revisit the same literal on many Ruby paths. Share only its
// immutable program. Match offsets and scan positions belong to each scanner.
#[derive(Default, Debug)]
pub(crate) struct Cache(HashMap<(Vec<u8>, i64), Option<Pattern>>);

impl Cache {
    pub(crate) fn get(&mut self, bytes: Vec<u8>, flags: i64) -> Option<Pattern> {
        if bytes.len() > 512 { return None; }
        if self.0.len() >= 256 { self.0.clear(); }
        let key = (bytes, flags);
        if let Some(program) = self.0.get(&key) { return program.clone(); }
        let program = compile(&key.0, flags);
        self.0.insert(key, program.clone());
        program
    }
}
pub(crate) fn compile(mut source: &[u8], flags: i64) -> Option<Pattern> {
    if flags & !37 != 0 || source.len() > 512 || !source.is_ascii() { return None; }
    let anchored = take(&mut source,br"\A");
    let folded = flags & 1 != 0;
    // Case-folding a complemented byte class requires folding before complement.
    if folded && (source.windows(2).any(|p| p == b"[^") || source.windows(2).any(|p| matches!(p, br"\D" | br"\H" | br"\S" | br"\W"))) { return None; }
    let binary = folded || source.windows(2).any(|p| p == b"[:");
    let mut parser = Parser { source, groups: 0, binary, folded, dot_all: flags & 4 != 0 };
    let body = parser.parse(0)?;
    if !parser.source.is_empty() { return None; }
    // In /\Aa|b/ only the first alternative is anchored.
    if anchored && matches!(body, Part::Either(_)) { return None; }
    let mut program = Program(vec![[0;36]]);
    let accept = program.push(4,0,0,0,EMPTY)?;
    let entry = program.emit(&body,accept,EMPTY,true)?;
    let mut table = vec![entry,parser.groups+1,u8::from(anchored),0];
    table.extend(program.0.into_iter().flatten());
    Some(Pattern { table: Rc::new(table), binary_only: parser.binary })
}

/// A literal /n pattern with an escaped high byte fixes the pattern to
/// ASCII-8BIT. The accepted grammar contains no named captures or comments.
pub(crate) fn binary_literal(source: &[u8], flags: i64) -> bool {
    if flags & 32 == 0 || !source.windows(2).any(|part| part == br"\x") { return false; }
    let mut bytes = source.iter().copied();
    while let Some(byte) = bytes.next() {
        if byte != b'\\' { continue; }
        if bytes.next() == Some(b'x') {
            let mut digits = bytes.clone();
            if digits.next().is_some_and(|c| b"89abcdefABCDEF".contains(&c))
                && digits.next().is_some_and(|c| c.is_ascii_hexdigit()) {
                return compile(source,flags).is_some();
            }
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_factor_prefixes_with_an_unambiguous_continuation() {
        let p = compile(br"((?:[[:alpha:]_][-[:alnum:]._]*:)?[[:alpha:]_][-[:alnum:]._]*)\s*>", 4).unwrap();
        assert!(p.binary_only);
        assert_eq!(p.table[1], 2);
        assert!(compile(br"(?:a:)?a:", 0).is_none());
        assert!(compile(br"(?:a:)?a", 0).is_none());
        assert!(compile(br"(?:(a):)?(a)!", 0).is_none());
        assert!(compile(br"a.b", 4).unwrap().binary_only);
    }

    #[test]
    fn distinguishes_deterministic_prefixes_from_patterns_requiring_backtracking() {
        for (pattern, flags) in [
            (&br"multipart/[!#$%&'*+\-.^_`|~0-9A-Za-z]+"[..],33),
            (&br#""((?:[\t \x21\x23-\x5B\x5D-\x7E\x80-\xFF]|\\[\t \x21-\x7E\x80-\xFF])*)""#[..],32),
            (&br"([A-Z]+)([0-9]+)?"[..],0),
            (&br"\s+="[..],32),
            (&br"(?:ab)*x"[..],0),
            (&br"\A(?:a|b)"[..],0),
        ] { assert!(compile(pattern,flags).is_some(), "{pattern:?}"); }
        for pattern in [&b"a*a"[..],b"(a|ab)",b"(a?)*",b"a(?=b)",b"(a)\\1",
            b"(?:ab)*", b"(?:ab)+", b"(?:ab)?c?", b"\\Aa|b"] {
            assert!(compile(pattern,0).is_none(), "{pattern:?}");
        }
    }
}
