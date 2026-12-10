//! Evaluate source-known Regexp operands and project their Ruby result.
use crate::{
    expr::Expressions, host::Invocation, machine::Machine,
    regexp_binary_atoms::{contains, Mask},
    regexp_constant_host::{Answer, Query}, value::Value,
};

/// The outer option denotes whether the grammar and subject were proved.
/// The inner option is the end offset of a whole-string match.
pub(crate) fn prefix(
    arena: &Expressions,
    source: &Value,
    flags: &Value,
    subject: &Value,
    offset: &Value,
) -> Option<Option<i64>> {
    if flags.small().ok()? != 0 || offset.small().ok()? != 0 {
        return None;
    }
    let pattern = arena.literal_bytes(source)?;
    let (bytes, _) = arena.literal_content(subject)?;
    if pattern.len().max(bytes.len()) > 4096 {
        return None;
    }
    if pattern == br"^\w+/\w+" {
        if !bytes.iter().all(|byte| (0x20..=0x7e).contains(byte)) {
            return None;
        }
        let word = |byte: &&u8| byte.is_ascii_alphanumeric() || **byte == b'_';
        let left = bytes.iter().take_while(word).count();
        if left == 0 || bytes.get(left) != Some(&b'/') {
            return Some(None);
        }
        let right = bytes[left + 1..].iter().take_while(word).count();
        return Some((right != 0).then_some((left + 1 + right) as i64));
    }
    if !bytes.iter().all(|byte| (0x21..=0x7e).contains(byte)) {
        return None;
    }
    let literal = pattern.strip_prefix(br"^\s*")?.strip_suffix(br"\s*$")?;
    if literal.is_empty()
        || !literal
            .iter()
            .all(|byte| byte.is_ascii_alphanumeric() || b"/_-".contains(byte))
    {
        return None;
    }
    Some((bytes == literal).then_some(bytes.len() as i64))
}

pub(crate) struct Match {
    start: i64,
    end: i64,
    capture: bool,
}

impl Match {
    pub(crate) fn prefix(end: i64) -> Self {
        Self { start: 0, end, capture: false }
    }
}

impl Match {
    pub(crate) fn spans(self) -> Vec<Option<[i64; 2]>> {
        vec![Some([self.start, self.end]); 1 + usize::from(self.capture)]
    }
}

pub(crate) fn host(m: &Machine, args: &[Value], test: bool) -> Option<Answer> {
    host_result(m, args, test, false)
}

pub(crate) fn fold_text(m: &Machine, args: &[Value], test: bool) -> Option<Answer> {
    host_result(m, args, test, true)
}

fn host_result(m: &Machine, args: &[Value], test: bool, verify_release: bool) -> Option<Answer> {
    let [source, flags, subject, offset] = args else { return None };
    let arena = m.expressions.borrow();
    let subject = arena.literal_bytes(subject)?;
    let pattern = arena.literal_bytes(source)?;
    let flags = flags.small().ok()?;
    if pattern.len().max(subject.len()) > 4096 || flags & !55 != 0 || flags & 48 == 48 {
        return None;
    }
    let offset = offset.small().ok()?;
    if verify_release && (pattern.starts_with(&[0xef, 0xbb, 0xbf])
        || subject.starts_with(&[0xef, 0xbb, 0xbf]) || !(-(1i64 << 60)..(1i64 << 60)).contains(&offset)) {
        return None;
    }
    let query = Query {
        test, verify_release, flags, offset,
        pattern: crate::value::hex(&pattern), subject: crate::value::hex(&subject),
    };
    drop(arena);
    m.world.literal_regexp.borrow_mut().evaluate(query)
}

pub(crate) fn materialize(m: &mut Machine, call: &mut Invocation, found: Option<Vec<Option<[i64; 2]>>>) {
    let mut wire = vec![u8::from(found.is_some())];
    if let Some(pairs) = &found {
        wire.extend((pairs.len() as u32).to_le_bytes());
        for pair in pairs {
            wire.push(u8::from(pair.is_some()));
            if let Some([start, end]) = pair {
                wire.extend(start.to_le_bytes());
                wire.extend(end.to_le_bytes());
            }
        }
    }
    call.expected_wire = Some(wire);
    call.result = ruby_spans(m, found);
}

pub(crate) fn ruby_spans(m: &mut Machine, found: Option<Vec<Option<[i64; 2]>>>) -> Value {
    let Some(found) = found else { return Value::Nil };
    let mut pairs = Vec::with_capacity(found.len());
    for span in found {
        if let Some([start, end]) = span {
            let (pair, state) = m.state.allocate("Array", "Array", Default::default(),
                vec![Value::int(start), Value::int(end)]);
            m.state = state;
            pairs.push(pair);
        } else {
            pairs.push(Value::Nil);
        }
    }
    let (spans, state) = m.state.allocate("Array", "Array", Default::default(), pairs);
    m.state = state;
    spans
}

/// Evaluate only literals with a bounded source proof. The test facade takes
/// character positions while search takes byte offsets.
pub(crate) fn evaluate(
    arena: &Expressions,
    args: &[Value],
    test: bool,
) -> Option<Option<Match>> {
    let [source, flags, subject, offset] = args else {
        return None;
    };
    let flags = flags.small().ok()?;
    let pattern = arena.literal_bytes(source)?;
    let text = arena.literal_bytes(subject)?;
    if flags & !55 != 0
        || flags & 48 == 48
        || pattern.len().max(text.len()) > 4096
        || flags & 2 != 0 && pattern.contains(&11)
        // The reference Host translator reads {n}? as a lazy fixed repeat.
        || pattern.contains(&b'}') && pattern.contains(&b'?')
    {
        return None;
    }
    let pattern = std::str::from_utf8(&pattern).ok()?;
    let subject = std::str::from_utf8(&text).ok()?;
    // The Host's default TextDecoder discards an initial byte-order mark.
    if pattern.starts_with('\u{feff}') || subject.starts_with('\u{feff}') {
        return None;
    }
    let offset = byte_offset(subject, offset.small().ok()?, test)?;
    if let Some(literal) = unicode_literal(pattern, flags) {
        return Some(offset.and_then(|at| subject[at..].find(literal).map(|start| Match {
            start: (at + start) as i64, end: (at + start + literal.len()) as i64, capture: false,
        })));
    }
    if !pattern.is_ascii() || !subject.is_ascii() {
        return None;
    }
    let pattern = pattern.as_bytes();
    let offset = offset.map_or(-1, |at| at as i64);
    let options = flags & 7;
    if let Some(finite) = crate::regexp_finite::parse(pattern, options) {
        let found = usize::try_from(offset).ok()
            .and_then(|at| finite.find(&text, at))
            .map(|(start, end)| Match { start: start as i64, end: end as i64, capture: false });
        return Some(found);
    }
    if options == 0 {
        if let Some((table, capture)) = crate::regexp_byte_masks::compile(pattern, 32) {
            let size = table.len() / 32;
            let found = usize::try_from(offset).ok()
                .and_then(|offset| text.get(offset..))
                .and_then(|tail| {
                    tail.windows(size)
                        .position(|window| window.iter().zip(table.chunks_exact(32)).all(
                            |(&b, mask)| mask[usize::from(b / 8)] & (1 << (b % 8)) != 0,
                        ))
                })
                .map(|at| Match {
                    start: offset + at as i64,
                    end: offset + (at + size) as i64,
                    capture,
                });
            return Some(found);
        }
    }
    if let Some(table) = crate::regexp_lookahead::compile(pattern, flags) {
        return Some(lookahead(&table, &text, offset));
    }
    let profile = crate::regexp_binary_dotstar::profile(pattern, options)?;
    Some(if offset == 0 {
        profile.match_end(&text).map(|end| Match { start: 0, end: end as i64, capture: false })
    } else {
        None
    })
}

fn byte_offset(subject: &str, offset: i64, test: bool) -> Option<Option<usize>> {
    if !test {
        let Ok(offset) = usize::try_from(offset) else { return Some(None) };
        if offset > subject.len() {
            return Some(None);
        }
        return subject.is_char_boundary(offset).then_some(Some(offset));
    }
    let length = subject.chars().count() as i64;
    let index = if offset < 0 { length + offset } else { offset };
    if index == length {
        return Some(Some(subject.len()));
    }
    Some(usize::try_from(index).ok().and_then(|index| subject.char_indices().nth(index).map(|(at, _)| at)))
}

fn unicode_literal(pattern: &str, flags: i64) -> Option<&str> {
    if flags & !16 != 0 || pattern.is_empty()
        || pattern.bytes().any(|b| b == b'\\' || b".^$*+?{}[]()|".contains(&b))
    {
        return None;
    }
    Some(pattern)
}

fn lookahead(table: &[u8], text: &[u8], offset: i64) -> Option<Match> {
    let word = |start| u32::from_le_bytes(table[start..start + 4].try_into().unwrap()) as usize;
    let width = word(0);
    let negative = word(8) != 0;
    let (prefix, assertion) = table[12..].split_at(width * 32);
    let matches = |start, masks: &[u8]| {
        text.get(start..start + masks.len() / 32).is_some_and(|bytes| {
            bytes.iter().zip(masks.chunks_exact(32)).all(|(&byte, mask)| {
                contains(<&Mask>::try_from(mask).unwrap(), byte)
            })
        })
    };
    (usize::try_from(offset).ok()?..=text.len().checked_sub(width)?).find_map(|start| {
        let end = start + width;
        (matches(start, prefix) && matches(end, assertion) != negative)
            .then_some(Match { start: start as i64, end: end as i64, capture: false })
    })
}
