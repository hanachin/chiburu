//! Exact leftmost matching for a fixed sequence of byte predicates.

use crate::regexp_binary_atoms::{atom, Language};
use crate::regexp_syntax::{capture_name, take, trivia};

pub(crate) fn compile(mut source: &[u8], flags: i64) -> Option<(Vec<u8>, bool)> {
    if matches!(flags, 0 | 32) && source.is_ascii() && source.starts_with(b"[") {
        let mut rest = source;
        if let Some(mask) = atom(&mut rest, Language::Dfa) {
            if rest.is_empty() {
                return Some((mask.to_vec(), false));
            }
        }
    }
    if flags != 32 || !source.is_ascii() {
        return None;
    }
    trivia(&mut source, false)?;
    let capture = take(&mut source, b"(");
    if capture && take(&mut source, b"?") {
        let close = if take(&mut source, b"<") {
            b'>'
        } else if take(&mut source, b"'") {
            b'\''
        } else {
            return None;
        };
        capture_name(&mut source, close)?;
    }
    let mut table = Vec::new();
    loop {
        trivia(&mut source, false)?;
        if capture && take(&mut source, b")") || !capture && source.is_empty() {
            break;
        }
        if table.len() == 16 * 32 {
            return None;
        }
        table.extend(atom(&mut source, Language::Fixed)?);
    }
    trivia(&mut source, false)?;
    (source.is_empty() && !table.is_empty()).then_some((table, capture))
}
