//! Finite binary Regexp lowering. The table format and match priority follow
//! build/regexp_binary_finite.mjs.
use crate::regexp_syntax::{literal_escape, next, take, trivia, Options};
use std::collections::HashSet;

pub struct Pattern {
    pub words: Vec<Vec<u8>>,
    pub start: u8,
    pub end: u8,
}

impl Pattern {
    /// Match the same ordered words and anchors as the emitted finite matcher.
    pub(crate) fn find(&self, text: &[u8], offset: usize) -> Option<(usize, usize)> {
        let last = if self.start == 1 { 0 } else { text.len() };
        (offset..=last).find_map(|start| {
            if self.start == 2 && start > 0 && text[start - 1] != b'\n' { return None; }
            self.words.iter().find_map(|word| {
                let rest = text[start..].strip_prefix(word.as_slice())?;
                let at_end = match self.end {
                    0 => true,
                    1 => rest.is_empty(),
                    2 => rest.is_empty() || rest == b"\n",
                    _ => rest.is_empty() || rest.starts_with(b"\n"),
                };
                at_end.then_some((start, start + word.len()))
            })
        })
    }

    pub fn table(&self) -> Vec<u8> {
        let mut out = (self.words.len() as u32).to_le_bytes().to_vec();
        for word in &self.words {
            out.extend((word.len() as u32).to_le_bytes());
            out.extend(word);
        }
        if self.start == 1 && matches!(self.end, 1 | 2) {
            if let Some(trie) = crate::regexp_finite_trie::table(&self.words) {
                if trie.len() + 256 < out.len() {
                    return trie;
                }
            }
        }
        out
    }

    pub(crate) fn replacement_table(
        &self,
        replacements: &std::collections::HashMap<Vec<u8>, Vec<u8>>,
    ) -> Vec<u8> {
        self.replacement_table_with_compact(replacements, true)
    }

    pub(crate) fn replacement_table_with_compact(
        &self,
        replacements: &std::collections::HashMap<Vec<u8>, Vec<u8>>,
        compact: bool,
    ) -> Vec<u8> {
        #[derive(Default)]
        struct Node<'a> {
            edges: Vec<(u8, usize)>,
            rule: Option<(usize, usize, &'a [u8])>,
        }
        let mut nodes = vec![Node::default()];
        for (priority, word) in self.words.iter().enumerate() {
            let mut at = 0;
            for byte in word {
                let edge = nodes[at].edges.iter().find(|(key, _)| key == byte);
                if let Some((_, target)) = edge {
                    at = *target;
                } else {
                    let target = nodes.len();
                    nodes[at].edges.push((*byte, target));
                    nodes.push(Node::default());
                    at = target;
                }
            }
            let replacement = replacements
                .get(word)
                .map(Vec::as_slice)
                .unwrap_or_default();
            nodes[at].rule = Some((priority, word.len(), replacement));
        }
        const NODE: usize = 24;
        let edge_base = nodes.len() * NODE;
        let data_base = edge_base + nodes.iter().map(|node| node.edges.len() * 8).sum::<usize>();
        let mut rows = Vec::with_capacity(edge_base);
        let mut edges = Vec::with_capacity(data_base - edge_base);
        let mut data = Vec::new();
        for node in nodes {
            let edge_start = edge_base + edges.len();
            let edge_count = node.edges.len();
            for (byte, target) in node.edges {
                edges.extend(u32::from(byte).to_le_bytes());
                edges.extend((target as u32 * NODE as u32).to_le_bytes());
            }
            let (priority, length, value) = node.rule.unwrap_or((u32::MAX as usize, 0, &[]));
            for number in [
                edge_start,
                edge_count,
                priority,
                length,
                data_base + data.len(),
                value.len(),
            ] {
                rows.extend((number as u32).to_le_bytes());
            }
            data.extend_from_slice(value);
        }
        rows.extend(edges);
        rows.extend(data);
        match compact.then(|| crate::compact_substitution::table(&self.words, replacements)).flatten() {
            // The extra lookup functions cost less than this conservative
            // allowance. Keep small tables on the ordered-trie runtime.
            Some(compact) if compact.len().saturating_add(768) < rows.len() => compact,
            _ => rows,
        }
    }
}


// One-byte leaf transitions need no trie walk. A byte gives an unsigned
// index into the replacement records, with a zero index for a miss.
pub(crate) fn byte_replacement_table(bytes: &[u8]) -> Option<(Vec<u8>, bool)> {
    let word = |offset: usize| -> Option<usize> {
        Some(u32::from_le_bytes(bytes.get(offset..offset.checked_add(4)?)?.try_into().ok()?) as usize)
    };
    let edges = word(0)?;
    let count = word(4)?;
    if edges < 24 || !(1..=128).contains(&count) || word(8)? != u32::MAX as usize
        || word(12)? != 0
    {
        return None;
    }
    let mut output = vec![0; 256 + 8];
    let mut replacements = Vec::new();
    let records_end = output.len() + count * 8;
    for (index, row) in bytes.get(edges..edges.checked_add(count * 8)?)?.chunks_exact(8).enumerate() {
        let byte = u32::from_le_bytes(row[..4].try_into().ok()?) as usize;
        let node = u32::from_le_bytes(row[4..].try_into().ok()?) as usize;
        if byte >= 128 || node == 0 || node.checked_add(24)? > edges
            || word(node + 4)? != 0 || word(node + 8)? >= i32::MAX as usize || word(node + 12)? != 1
        {
            return None;
        }
        if output[byte] != 0 {
            return None;
        }
        output[byte] = (index + 1) as u8;
        let start = word(node + 16)?;
        let length = word(node + 20)?;
        let offset = u32::try_from(records_end.checked_add(replacements.len())?).ok()?;
        output.extend(offset.to_le_bytes());
        output.extend((length as u32).to_le_bytes());
        replacements.extend_from_slice(bytes.get(start..start.checked_add(length)?)?);
    }
    // The keys are already restricted to ASCII above. ASCII replacement
    // bytes also preserve the UTF-8 backing of a JS string after substitution.
    let ascii = replacements.is_ascii();
    output.extend(replacements);
    Some((output, ascii))
}

type Words = Vec<Vec<u8>>;
type Parse<T> = Option<T>;

pub fn parse(source: &[u8], flags: i64) -> Parse<Pattern> {
    parse_profile(source, flags, false)
}

pub(crate) fn bulk(source: &[u8]) -> Parse<Pattern> {
    parse_profile(source, 0, true).filter(|pattern| pattern.start == 0 && pattern.end == 0)
}

fn parse_profile(source: &[u8], flags: i64, bulk: bool) -> Parse<Pattern> {
    if !source.is_ascii() || flags & !7 != 0 {
        return None;
    }
    let mut parser = Parser {
        source,
        options: Options::from_bits(flags),
        depth: 0,
        bulk,
    };
    let mut words = Vec::new();
    let mut anchors = None;
    loop {
        parser.trivia()?;
        let left = if parser.take(b"\\A") {
            1
        } else if parser.take(b"^") {
            2
        } else {
            0
        };
        parser.trivia()?;
        words.extend(parser.sequence()?);
        let right = if parser.take(b"\\z") {
            1
        } else if parser.take(b"\\Z") {
            2
        } else if parser.take(b"$") {
            3
        } else {
            0
        };
        parser.trivia()?;
        if anchors.is_some_and(|old| old != (left, right)) || words.len() > 4096 {
            return None;
        }
        anchors = Some((left, right));
        if !parser.take(b"|") {
            break;
        }
    }
    if !parser.source.is_empty() || words.iter().any(Vec::is_empty) {
        return None;
    }
    let mut seen = HashSet::new();
    words.retain(|word| seen.insert(word.clone()));
    let (start, end) = anchors?;
    Some(Pattern { words, start, end })
}

pub(crate) fn ascii_class(source: &mut &[u8]) -> Parse<()> {
    let mut parser = Parser { source, options: Options::from_bits(0), depth: 0, bulk: false };
    parser.class(0)?;
    *source = parser.source;
    Some(())
}

/// A sequence of small finite choices, with no Cartesian product across
/// atoms. Each atom must have at most one match in the direction of traversal.
pub(crate) fn literal_affix(source: &[u8], reverse: bool) -> Parse<Vec<Words>> {
    if source.len() > 1024 || !source.is_ascii() {
        return None;
    }
    let mut parser = Parser { source, options: Options::from_bits(0), depth: 0, bulk: true };
    let mut parts = Vec::new();
    while !parser.source.is_empty() {
        if matches!(parser.peek(), Some(b'|' | b')' | b'$' | b'('))
            && !parser.source.starts_with(b"(?:")
        {
            return None;
        }
        let mut words = parser.atom()?;
        if words.len() > 32 || words.iter().any(|word| {
            word.is_empty() || word.len() > 32 || !word.is_ascii() || word.contains(&b'\n')
        }) {
            return None;
        }
        if reverse {
            words.iter_mut().for_each(|word| word.reverse());
        }
        words.sort_unstable();
        words.dedup();
        if words.windows(2).any(|pair| pair[1].starts_with(&pair[0])) {
            return None;
        }
        parts.push(words);
    }
    if reverse {
        parts.reverse();
        for word in parts.iter_mut().flatten() {
            word.reverse();
        }
    }
    Some(parts)
}

struct Parser<'a> {
    source: &'a [u8],
    options: Options,
    depth: u8,
    bulk: bool,
}

enum Element {
    Character(u8),
    Set(Vec<u8>),
}

impl Parser<'_> {
    fn peek(&self) -> Option<u8> {
        self.source.first().copied()
    }

    fn take(&mut self, bytes: &[u8]) -> bool {
        take(&mut self.source, bytes)
    }

    fn byte(&mut self) -> Option<u8> {
        next(&mut self.source)
    }

    fn trivia(&mut self) -> Option<()> {
        if self.bulk {
            return Some(());
        }
        trivia(&mut self.source, self.options.extended)
    }

    fn sequence(&mut self) -> Parse<Words> {
        let mut words = vec![vec![]];
        loop {
            self.trivia()?;
            let Some(next) = self.peek() else { break };
            if matches!(next, b'|' | b')' | b'$')
                || self.source.starts_with(b"\\z")
                || self.source.starts_with(b"\\Z")
            {
                break;
            }
            let atom = self.atom()?;
            let choices = if self.bulk { atom } else { self.repeat(atom)? };
            words = product(&words, &choices)?;
        }
        Some(words)
    }

    fn atom(&mut self) -> Parse<Words> {
        let byte = self.byte()?;
        Some(match byte {
            b'\\' => {
                let atom = self.escape(false)?;
                self.choices(atom).into_iter().map(|b| vec![b]).collect()
            }
            b'[' => self.class(0)?.into_iter().map(|b| vec![b]).collect(),
            b'(' => {
                if !self.take(b"?") || self.source.starts_with(b">") {
                    return None;
                }
                let options = self.options;
                if !self.take(b":") {
                    if self.bulk {
                        return None;
                    }
                    (self.options, _) = self.options.scoped(&mut self.source)?;
                }
                if self.depth >= 32 {
                    return None;
                }
                self.depth += 1;
                let mut words = self.sequence()?;
                while self.take(b"|") {
                    words.extend(self.sequence()?);
                    if words.len() > 4096 {
                        return None;
                    }
                }
                if !self.take(b")") {
                    return None;
                }
                self.depth -= 1;
                self.options = options;
                words
            }
            b'.' | b'^' | b']' | b'{' | b'}' | b'*' | b'+' | b'?' => return None,
            b => self.character(b).into_iter().map(|c| vec![c]).collect(),
        })
    }

    fn character(&self, byte: u8) -> Vec<u8> {
        if self.options.ignore_case && byte.is_ascii_alphabetic() {
            vec![byte, byte ^ 32]
        } else {
            vec![byte]
        }
    }

    fn choices(&self, atom: Element) -> Vec<u8> {
        match atom {
            Element::Character(byte) => self.character(byte),
            Element::Set(bytes) => bytes,
        }
    }

    fn escape(&mut self, in_class: bool) -> Parse<Element> {
        let code = self.byte()?;
        if self.bulk && !br#"hd\.^$|?*+()[]{}-'"#.contains(&code) && code != b'"' {
            return None;
        }
        let bytes = match code {
            b'd' => &b"0123456789"[..],
            b'h' if self.bulk => b"0123456789ABCDEFabcdef",
            b'h' => b"0123456789abcdefABCDEF",
            b'w' => b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_",
            b's' => b"\t\n\x0b\x0c\r ",
            code => return Some(Element::Character(literal_escape(&mut self.source, code, in_class)?)),
        };
        Some(Element::Set(bytes.to_vec()))
    }

    fn class_element(&mut self, depth: u8) -> Parse<Element> {
        if self.source.starts_with(b"&&") || self.source.starts_with(b"[:") {
            return None;
        }
        match self.byte()? {
            b'[' if self.bulk => None,
            b'[' => self.class(depth + 1).map(Element::Set),
            b'-' if self.bulk => None,
            b'\\' => self.escape(true),
            byte => Some(Element::Character(byte)),
        }
    }

    fn class(&mut self, depth: u8) -> Parse<Vec<u8>> {
        if depth >= 32 || self.take(b"^") || self.bulk && self.peek() == Some(b']') {
            return None;
        }
        let mut choices = Vec::new();
        let mut first = true;
        while first || !self.take(b"]") {
            first = false;
            let atom = self.class_element(depth)?;
            if !self.source.starts_with(b"-]") && self.take(b"-") {
                if self.bulk {
                    return None;
                }
                let Element::Character(low) = atom else { return None };
                let Element::Character(high) = self.class_element(depth)? else { return None };
                if high < low {
                    return None;
                }
                choices.extend((low..=high).flat_map(|byte| self.character(byte)));
            } else {
                choices.extend(self.choices(atom));
            }
            if choices.len() > 4096 {
                return None;
            }
        }
        if self.bulk {
            let mut seen = HashSet::new();
            choices.retain(|byte| seen.insert(*byte));
        }
        Some(choices)
    }

    fn number(&mut self) -> Parse<Option<usize>> {
        let mut value = None;
        while let Some(byte) = self.peek().filter(u8::is_ascii_digit) {
            self.byte()?;
            let next = value.unwrap_or(0) * 10 + usize::from(byte - b'0');
            if next > 32 {
                return None;
            }
            value = Some(next);
        }
        Some(value)
    }

    fn repeat(&mut self, atom: Words) -> Parse<Words> {
        self.trivia()?;
        let (min, max, exact) = if self.take(b"?") {
            (0, 1, false)
        } else if self.take(b"{") {
            let first = self.number()?;
            let exact = !self.take(b",");
            let (min, max) = if exact {
                let count = first?;
                (count, count)
            } else {
                (first.unwrap_or(0), self.number()??)
            };
            if max < min || !self.take(b"}") {
                return None;
            }
            (min, max, exact)
        } else {
            return Some(atom);
        };
        if atom.iter().any(|word| word.len() != 1) {
            return None;
        }
        self.trivia()?;
        let suffix = self.take(b"?");
        let lazy = suffix && !exact;
        let mut words = Vec::new();
        for offset in 0..=max - min {
            let count = if lazy { min + offset } else { max - offset };
            let mut choices = vec![vec![]];
            for _ in 0..count {
                choices = product(&choices, &atom)?;
            }
            words.extend(choices);
            if words.len() > 4096 {
                return None;
            }
        }
        if exact && suffix {
            // Ruby parses {n}? as an optional exact repetition.
            words.push(vec![]);
        }
        if words.len() > 4096 {
            return None;
        }
        Some(words)
    }
}

fn product(left: &[Vec<u8>], right: &[Vec<u8>]) -> Parse<Words> {
    if left.len().checked_mul(right.len())? > 4096 {
        return None;
    }
    let mut words = Vec::new();
    for a in left {
        for b in right {
            if a.len() + b.len() > 32 {
                return None;
            }
            words.push([a.as_slice(), b.as_slice()].concat());
        }
    }
    Some(words)
}
