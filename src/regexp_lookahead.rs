//! A fixed byte prefix followed by one non-consuming byte assertion.
use crate::regexp_binary_atoms::{atom, Language, Mask};
use crate::regexp_syntax::{take, trivia};

fn sequence(source: &mut &[u8]) -> Option<Vec<Mask>> {
    let mut masks = Vec::new();
    loop {
        trivia(source, false)?;
        if source.is_empty() || source.starts_with(b"(?") || source.starts_with(b")") {
            return Some(masks);
        }
        let mask = atom(source, Language::Dfa)?;
        let mut count = 1usize;
        if take(source, b"{") {
            count = 0;
            let mut digits = 0;
            while let Some((&digit @ b'0'..=b'9', rest)) = source.split_first() {
                count = count * 10 + usize::from(digit - b'0');
                if count > 16 {
                    return None;
                }
                *source = rest;
                digits += 1;
            }
            if digits == 0 || !take(source, b"}") {
                return None;
            }
        }
        if masks.len() + count > 16 {
            return None;
        }
        masks.extend(std::iter::repeat_n(mask, count));
    }
}

pub(crate) fn compile(mut source: &[u8], flags: i64) -> Option<Vec<u8>> {
    if !source.is_ascii() || source.len() > 4096 || !matches!(flags, 0 | 32)
        || source.windows(2).any(|bytes| bytes == br"\u")
    {
        return None;
    }
    let prefix = sequence(&mut source)?;
    let negative = if take(&mut source, b"(?!") {
        true
    } else if take(&mut source, b"(?=") {
        false
    } else {
        return None;
    };
    let assertion = sequence(&mut source)?;
    if prefix.is_empty() || !take(&mut source, b")") {
        return None;
    }
    trivia(&mut source, false)?;
    if !source.is_empty() {
        return None;
    }
    let mut table = Vec::new();
    for value in [prefix.len() as u32, assertion.len() as u32, u32::from(negative)] {
        table.extend(value.to_le_bytes());
    }
    for mask in prefix.into_iter().chain(assertion) {
        table.extend(mask);
    }
    Some(table)
}
