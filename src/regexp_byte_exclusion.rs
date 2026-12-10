//! Prove that a negative assertion followed by dot accepts exactly one byte.
use crate::regexp_binary_atoms::{atom, contains, Language, Mask};
use crate::regexp_syntax::{next, take, trivia};

pub(crate) fn language(source: &[u8], flags: i64) -> Option<Vec<u8>> {
    if !matches!(flags, 0 | 4 | 32 | 36) || !source.is_ascii()
        || source.len() > 16_384 || source.windows(2).any(|w| w == br"\u")
    {
        return None;
    }
    let body = source.strip_prefix(b"(?!")?.strip_suffix(b").")?;
    let blocked = finite_prefixes(body).or_else(|| redundant_prefixes(body))?;
    let words: Vec<_> = (0..=u8::MAX)
        .filter(|&b| !contains(&blocked, b) && (flags & 4 != 0 || b != b'\n'))
        .collect();
    (!words.is_empty()).then_some(words)
}

fn finite_prefixes(body: &[u8]) -> Option<Mask> {
    let pattern = crate::regexp_finite::parse(body, 0)?;
    if pattern.start != 0 || pattern.end != 0 {
        return None;
    }
    let mut blocked = [0; 32];
    for word in &pattern.words {
        if word.len() == 1 {
            let byte = word[0];
            blocked[usize::from(byte / 8)] |= 1 << (byte % 8);
        }
    }
    pattern.words.iter().all(|word| contains(&blocked, word[0])).then_some(blocked)
}

fn redundant_prefixes(mut body: &[u8]) -> Option<Mask> {
    let mut blocked = [0; 32];
    let mut required = [0; 32];
    loop {
        trivia(&mut body, false)?;
        let head = atom(&mut body, Language::Fixed)?;
        trivia(&mut body, false)?;
        // A quantifier on the first atom can make the whole alternative
        // match without consuming that atom.
        if body.first().is_some_and(|byte| b"*+?{".contains(byte)) {
            return None;
        }
        let target = if body.is_empty() || body.starts_with(b"|") {
            &mut blocked
        } else {
            &mut required
        };
        for (bits, prefix) in target.iter_mut().zip(head) {
            *bits |= prefix;
        }
        skip_tail(&mut body)?;
        if !take(&mut body, b"|") {
            return required.iter().zip(blocked).all(|(need, have)| need & !have == 0)
                .then_some(blocked);
        }
    }
}

// A redundant tail may contain unbounded repetition and assertions. Find
// the next outer alternative without treating syntax inside it as a prefix.
fn skip_tail(source: &mut &[u8]) -> Option<()> {
    let mut groups = 0usize;
    let mut classes = 0usize;
    while !source.is_empty() {
        if classes == 0 {
            trivia(source, false)?;
            if source.is_empty() || groups == 0 && source.starts_with(b"|") {
                break;
            }
        }
        match next(source)? {
            b'\\' => {
                // These escapes can absorb syntax or alter the capture context.
                if matches!(next(source)?, b'c' | b'C' | b'M' | b'k' | b'g' | b'K') {
                    return None;
                }
            }
            b'[' => {
                classes += 1;
                take(source, b"^");
                take(source, b"]");
            }
            b']' if classes > 0 => classes -= 1,
            b'(' if classes == 0 => {
                if ![b"?:".as_slice(), b"?=", b"?!", b"?<=", b"?<!", b"?>"]
                    .into_iter().any(|prefix| take(source, prefix))
                {
                    return None;
                }
                groups += 1;
            }
            b')' if classes == 0 => groups = groups.checked_sub(1)?,
            _ => {}
        }
    }
    (groups == 0 && classes == 0).then_some(())
}
