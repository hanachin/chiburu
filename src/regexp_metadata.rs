//! Source-only proof of the named capture table returned by the Regexp Host.
use crate::{constant_names::Alphabet, regexp_syntax::{trivia, Options}};
use indexmap::IndexMap;
use std::{collections::BTreeMap, ops::Range};

pub(crate) struct Metadata {
    pub options: i64,
    pub encoding: &'static str,
    pub groups: IndexMap<Vec<u8>, Vec<i64>>,
    pub wire: Vec<u8>,
    pub alphabets: BTreeMap<i64, Alphabet>,
    pub capture_bodies: Option<BTreeMap<i64, Range<usize>>>,
}

fn group_name(source: &[u8], at: &mut usize, end: u8) -> Option<Vec<u8>> {
    let start = *at;
    let length = source.get(start..)?.iter().position(|&byte| byte == end)?;
    let name = &source[start..start + length];
    let first = std::str::from_utf8(name).ok()?.chars().next()?;
    if !first.is_alphabetic() && !matches!(first, '_' | '‿' | '⁀' | '⁔' | '︳' | '︴'
        | '﹍' | '﹎' | '﹏' | '＿') || name.contains(&b')') {
        return None;
    }
    *at = start + length + 1;
    Some(name.to_vec())
}

pub(crate) fn ascii_class(rest: &mut &[u8]) -> Option<Vec<char>> {
    *rest = rest.strip_prefix(b"[")?;
    let end = rest.iter().position(|c| *c == b']')?;
    let mut input = &rest[..end];
    if input.is_empty() || input[0] == b'^' {
        return None;
    }
    *rest = &rest[end + 1..];
    let mut bytes = Vec::new();
    while let Some((&first, after)) = input.split_first() {
        input = after;
        if first == b'\\' {
            let (&byte, after) = input.split_first()?;
            if !matches!(byte, b'-' | b'+' | b'.' | b'\\') {
                return None;
            }
            bytes.push(byte);
            input = after;
        } else if matches!(first, b'[' | b'&') {
            return None;
        } else if let [b'-', last, after @ ..] = input {
            if !first.is_ascii()
                || !last.is_ascii()
                || first > *last
                || matches!(*last, b'\\' | b'[')
            {
                return None;
            }
            bytes.extend(first..=*last);
            input = after;
        } else {
            bytes.push(first);
        }
    }
    bytes.sort_unstable();
    bytes.dedup();
    Some(bytes.into_iter().map(char::from).collect())
}

// A capture that consists of one nonempty atom followed by repetitions
// of one atom has a finite first/suffix alphabet.
fn capture_alphabet(mut rest: &[u8]) -> Option<Alphabet> {
    fn atom(rest: &mut &[u8]) -> Option<Vec<char>> {
        if rest.starts_with(b"[") {
            return ascii_class(rest);
        }
        let byte = crate::regexp_syntax::next(rest)?;
        if byte == b'\\' {
            let code = crate::regexp_syntax::next(rest)?;
            return Some(vec![char::from(crate::regexp_syntax::literal_escape(rest, code, false)?)]);
        }
        (!b".^$|?*+()[]{}#".contains(&byte) && !byte.is_ascii_whitespace())
            .then_some(vec![char::from(byte)])
    }
    let head = atom(&mut rest)?;
    let tail = atom(&mut rest)?;
    if let [b'*' | b'+' | b'?', next @ ..] = rest {
        rest = next;
    } else if let Some(range) = rest.strip_prefix(b"{") {
        let close = range.iter().position(|&byte| byte == b'}')?;
        let (bounds, _) = range.split_at(close);
        let mut bounds = bounds.split(|&byte| byte == b',');
        let number = |bytes: &[u8]| -> Option<u32> {
            std::str::from_utf8(bytes).ok()?.parse().ok()
        };
        let lower = number(bounds.next()?)?;
        if let Some(upper) = bounds.next() {
            if !upper.is_empty() && number(upper)? < lower {
                return None;
            }
        }
        if bounds.next().is_some() {
            return None;
        }
        rest = &range[close + 1..];
    } else {
        return None;
    }
    if let [b'?' | b'+', rest_after @ ..] = rest {
        rest = rest_after;
    }
    rest.starts_with(b")").then_some(Alphabet { head, tail })
}

// The Host rejects two-digit byte escapes for metadata. Hex code point
// escapes and four-digit Unicode escapes contribute to the fixed mode.
fn codepoint_escape(source: &[u8], at: &mut usize, code: u8) -> Option<u32> {
    let digits = if code == b'x' {
        if source.get(*at) != Some(&b'{') {
            return None;
        }
        *at += 1;
        let end = *at + source[*at..].iter().position(|&b| b == b'}')?;
        let digits = &source[*at..end];
        *at = end + 1;
        if digits.len() > 8 {
            return None;
        }
        digits
    } else {
        let digits = source.get(*at..*at + 4)?;
        *at += 4;
        digits
    };
    if !digits.iter().all(u8::is_ascii_hexdigit) {
        return None;
    }
    let codepoint = u32::from_str_radix(std::str::from_utf8(digits).ok()?, 16).ok()?;
    (codepoint <= 0x10ffff).then_some(codepoint)
}

fn property(source: &[u8], at: &mut usize, in_class: bool) -> Option<bool> {
    let source = source.get(*at..)?.strip_prefix(b"{")?;
    let end = source.iter().position(|&b| b == b'}')?;
    if end == 0 || !source[..end].iter().all(|b| b.is_ascii_alphabetic()
        || matches!(b, b'_' | b' ' | b'-')) {
        return None;
    }
    *at += end + 2;
    let name = source[..end].iter().filter(|byte| !matches!(byte, b'_' | b' ' | b'-'))
        .map(u8::to_ascii_lowercase).collect::<Vec<_>>();
    // The parser treats POSIX names inside classes as class entries.
    // ASCII is ambiguous with the ordinary POSIX syntax in the Host.
    if in_class && name == b"ascii" {
        return None;
    }
    Some(!in_class || !matches!(name.as_slice(), b"alnum" | b"alpha" | b"blank" | b"cntrl"
        | b"digit" | b"graph" | b"lower" | b"print" | b"punct" | b"space" | b"upper"
        | b"word" | b"xdigit"))
}

pub(crate) fn parse(source: &[u8], flags: i64) -> Option<Metadata> {
    inspect(source, flags, &mut false)
}

// Called only for a successful match. Once a capture has been seen,
// constructs later in the pattern (e.g. numeric backreferences) cannot
// make the list empty. A later named group still supplies at least one
// capture even when it disables all unnamed groups.
pub(crate) fn has_captures(source: &[u8], flags: i64) -> bool {
    let mut found = false;
    inspect(source, flags, &mut found);
    found
}

fn inspect(source: &[u8], flags: i64, found: &mut bool) -> Option<Metadata> {
    let text = std::str::from_utf8(source).ok()?;
    if source.len() > 16384 || flags & !55 != 0 || flags & 48 == 48
        || source.windows(4).any(|part| part.starts_with(br"\x")
            && part[2..].iter().all(u8::is_ascii_hexdigit)) {
        return None;
    }
    let mut unicode = !text.is_ascii();
    let mut groups = IndexMap::<Vec<u8>, Vec<i64>>::new();
    let mut next_group = 1;
    let mut options = Options::from_bits(flags);
    let mut folded = options.ignore_case;
    let mut parents = Vec::new();
    let mut scoped_options = false;
    let mut references = Vec::new();
    let mut unnamed = 0i64;
    let mut unnamed_bodies = BTreeMap::new();
    let mut named_bodies = BTreeMap::new();
    let mut at = 0;
    let mut class_depth = 0usize;
    while let Some(&byte) = source.get(at) {
        if class_depth == 0 && source[at..].starts_with(b"(?#") {
            let mut rest = &source[at..];
            trivia(&mut rest, false)?;
            at = source.len() - rest.len();
            continue;
        }
        at += 1;
        match byte {
            b'\\' => {
                let escaped = *source.get(at)?;
                at += 1;
                if class_depth == 0 && matches!(escaped, b'g' | b'k')
                    && matches!(source.get(at), Some(b'<' | b'\'')) {
                    let close = if source[at] == b'<' { b'>' } else { b'\'' };
                    at += 1;
                    let name = group_name(source, &mut at, close)?;
                    if escaped == b'k' && (!groups.contains_key(&name) || name.contains(&b'+') || name.contains(&b'-')) {
                        return None;
                    }
                    references.push(name);
                } else if class_depth == 0 && matches!(escaped, b'b' | b'B') {
                    // Both word-boundary assertions are zero-width and
                    // contribute no group. Continue counting later groups.
                    continue;
                } else if matches!(escaped, b'u' | b'x') {
                    unicode |= codepoint_escape(source, &mut at, escaped)? > 127;
                } else if matches!(escaped, b'p' | b'P') {
                    unicode |= property(source, &mut at, class_depth != 0)?;
                } else if matches!(escaped, b'c' | b'C') {
                    if escaped == b'C' {
                        if source.get(at) != Some(&b'-') { return None }
                        at += 1;
                    }
                    if !source.get(at)?.is_ascii_alphabetic() { return None }
                    at += 1;
                } else if escaped == b'0' || (b'1'..=b'7').contains(&escaped)
                    && source.get(at..at + 2).is_some_and(|digits| digits.iter().all(|b| (b'0'..=b'7').contains(b))) {
                    let mut rest = &source[at..];
                    crate::regexp_syntax::literal_escape(&mut rest, escaped, class_depth != 0)?;
                    at = source.len() - rest.len();
                } else if !br#"AzZGRNOdDwWsShHtnrfvea\.^$|?*+()[]{}- '"/#"#.contains(&escaped) {
                    return None;
                }
            }
            b'[' => {
                class_depth += 1;
                if source.get(at) == Some(&b'^') {
                    at += 1;
                }
                if source.get(at) == Some(&b']') {
                    at += 1;
                }
            }
            b']' if class_depth > 0 => class_depth -= 1,
            b'#' if options.extended && class_depth == 0 => {
                while source.get(at).is_some_and(|b| *b != b'\n') {
                    at += 1;
                }
            }
            b'(' if class_depth == 0 => {
                if source.get(at) != Some(&b'?') {
                    // Host parsing numbers only named groups when a name exists.
                    *found = true;
                    unnamed += 1;
                    parents.push((options, Some((false, unnamed, at))));
                    continue;
                }
                at += 1;
                match *source.get(at)? {
                    b':' | b'=' | b'!' | b'>' => {
                        parents.push((options, None));
                        at += 1;
                    }
                    b'<' if matches!(source.get(at + 1), Some(b'=' | b'!')) => {
                        parents.push((options, None));
                        at += 2;
                    }
                    b'<' | b'\'' => {
                        let terminator = if source[at] == b'<' { b'>' } else { b'\'' };
                        at += 1;
                        let name = group_name(source, &mut at, terminator)?;
                        *found = true;
                        parents.push((options, Some((true, next_group, at))));
                        groups.entry(name).or_default().push(next_group);
                        next_group += 1;
                        if next_group > 256 {
                            return None;
                        }
                    }
                    b'i' | b'm' | b'x' | b'-' => {
                        scoped_options = true;
                        let mut rest = &source[at..];
                        let (new, enables_ignore_case, scoped) = options.modifiers(&mut rest)?;
                        if scoped {
                            parents.push((options, None));
                        }
                        options = new;
                        folded |= enables_ignore_case;
                        at = source.len() - rest.len();
                    }
                    _ => return None,
                }
            }
            b')' if class_depth == 0 => {
                let (parent, capture) = parents.pop()?;
                options = parent;
                if let Some((named, index, start)) = capture {
                    let bodies = if named { &mut named_bodies } else { &mut unnamed_bodies };
                    bodies.insert(index, start..at - 1);
                }
            }
            _ => {}
        }
    }
    if class_depth != 0 || !parents.is_empty() || flags & 32 != 0 && unicode
        || references.iter().any(|name| !groups.contains_key(name)) {
        return None;
    }
    let flags = if unicode { flags | 16 } else { flags };
    let encoding = if flags & 16 != 0 { "UTF_8" } else { "US_ASCII" };
    let wire = wire(flags, encoding, groups.keys().map(Vec::as_slice), &groups);
    let bodies = if groups.is_empty() { unnamed_bodies } else { named_bodies };
    let alphabets = if !folded && !scoped_options && text.is_ascii() && flags & !6 == 0 {
        bodies.iter().filter_map(|(&index, range)| {
            Some((index, capture_alphabet(&source[range.start..])?))
        }).collect()
    } else {
        BTreeMap::new()
    };
    let capture_bodies = (!scoped_options).then_some(bodies);
    Some(Metadata {
        options: flags,
        encoding,
        groups,
        wire,
        alphabets,
        capture_bodies,
    })
}

pub(crate) fn wire<'a>(
    flags: i64,
    encoding: &str,
    names: impl ExactSizeIterator<Item = &'a [u8]>,
    groups: &IndexMap<Vec<u8>, Vec<i64>>,
) -> Vec<u8> {
    let mut wire = flags.to_le_bytes().to_vec();
    let append_string = |wire: &mut Vec<u8>, s: &[u8]| {
        wire.extend((s.len() as u32).to_le_bytes());
        wire.extend(s);
    };
    append_string(&mut wire, encoding.as_bytes());
    wire.push(u8::from(flags & 16 != 0));
    wire.extend((names.len() as u32).to_le_bytes());
    for name in names {
        append_string(&mut wire, name);
    }
    wire.extend((groups.len() as u32).to_le_bytes());
    for (name, indices) in groups {
        append_string(&mut wire, name);
        wire.extend((indices.len() as u32).to_le_bytes());
        for index in indices {
            wire.extend(index.to_le_bytes());
        }
    }
    wire
}
