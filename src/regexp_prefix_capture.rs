//! Whole-subject match with a finite ASCII prefix and one terminal repeated capture.
use crate::regexp_binary_atoms::{atom, contains, Language, Mask};
use crate::regexp_finite::Pattern;
use crate::regexp_syntax::{capture_name, take};

pub(crate) fn compile(pattern: &[u8], flags: i64) -> Option<(Vec<u8>, bool, bool)> {
    Some(parse(pattern, flags, Language::Dfa)?.table())
}

pub(crate) fn text(pattern: &[u8], flags: i64) -> Option<Capture> {
    // A greedy run of ASCII literals or their complement consumes complete
    // UTF-8 characters. Every non-ASCII byte has the same membership.
    if flags != 0 { return None; }
    parse(pattern, flags, Language::TextRun)
}

/// Match a single repeated capture between deterministic finite affixes.
/// The suffix is matched from the end, so even when the capture can consume
/// suffix bytes, its endpoint needs neither a greedy scan nor backtracking.
pub(crate) fn affixes(
    pattern: &[u8], flags: i64, text: bool,
) -> Option<(Vec<u8>, bool, bool)> {
    if text && flags != 0 { return None; }
    let (body, newline) = anchored_body(pattern, flags)?;
    let capture = body.windows(3).position(|bytes| bytes == b"(?<")?;
    let (prefix, run) = body.split_at(capture);
    let language = if text { Language::TextRun } else { Language::Dfa };
    let (suffix, mask, allow_empty, lazy) = capture_run(run, language)?;
    let prefix = crate::regexp_finite::literal_affix(prefix, false)?;
    // With no suffix, a greedy run that accepts LF consumes the final
    // LF itself. A lazy run could stop before it, subject to its minimum.
    let newline = if suffix.is_empty() {
        if !many_choices(&prefix) || lazy && newline && contains(&mask, b'\n') { return None; }
        newline && !contains(&mask, b'\n')
    } else {
        newline
    };
    let suffix = crate::regexp_finite::literal_affix(suffix, true)?;
    let mut table = mask.to_vec();
    table.extend([0; 4]); // Offset of the serialized suffix.
    write_affix(&mut table, &prefix);
    let offset = u32::try_from(table.len()).ok()?.to_le_bytes();
    table[32..36].copy_from_slice(&offset);
    write_affix(&mut table, &suffix);
    Some((table, newline, allow_empty))
}

// Keep single literals and small alternatives on the ordered matcher.
pub(crate) fn many_choices(parts: &[Vec<Vec<u8>>]) -> bool {
    parts.iter().fold(1usize, |n, part| n.saturating_mul(part.len())) > 32
}

fn write_affix(table: &mut Vec<u8>, parts: &[Vec<Vec<u8>>]) {
    table.extend((parts.len() as u32).to_le_bytes());
    for alternatives in parts {
        let size: usize = alternatives.iter().map(|word| 1 + word.len()).sum();
        table.extend((size as u32).to_le_bytes());
        table.extend((alternatives.len() as u32).to_le_bytes());
        for word in alternatives {
            table.push(word.len() as u8);
            table.extend(word);
        }
    }
}

pub(crate) struct Capture {
    mask: Mask,
    prefixes: Pattern,
    newline: bool,
    allow_empty: bool,
}

impl Capture {
    pub(crate) fn table(&self) -> (Vec<u8>, bool, bool) {
        let mut table = self.mask.to_vec();
        table.extend(self.prefixes.table());
        (table, self.newline, self.allow_empty)
    }

    pub(crate) fn spans(&self, subject: &[u8]) -> Option<Vec<Option<[i64; 2]>>> {
        self.prefixes.words.iter().find_map(|prefix| {
            let tail = subject.strip_prefix(prefix.as_slice())?;
            let length = tail.iter().take_while(|&&b| contains(&self.mask, b)).count();
            let rest = &tail[length..];
            if (length == 0 && !self.allow_empty) || !(rest.is_empty() || self.newline && rest == b"\n") {
                return None;
            }
            let end = (prefix.len() + length) as i64;
            Some(vec![Some([0, end]), Some([prefix.len() as i64, end])])
        })
    }
}

pub(crate) fn anchored_body(pattern: &[u8], flags: i64) -> Option<(&[u8], bool)> {
    if !matches!(flags, 0 | 32) || !pattern.is_ascii() || pattern.len() > 1024 {
        return None;
    }
    let body = pattern.strip_prefix(br"\A")?;
    let newline = body.ends_with(br"\Z");
    let body = body.strip_suffix(if newline { br"\Z" } else { br"\z" })?;
    let body = match body.strip_prefix(b"(?-mix:") {
        Some(body) => body.strip_suffix(b")")?,
        None => body,
    };
    Some((body, newline))
}

fn parse(pattern: &[u8], flags: i64, language: Language) -> Option<Capture> {
    let (body, newline) = anchored_body(pattern, flags)?;
    let mut rest = body;
    let mut depth = 0usize;
    while !rest.starts_with(b"(?<") {
        if take(&mut rest, b"(?:") {
            depth += 1;
        } else if take(&mut rest, b")") {
            depth = depth.checked_sub(1)?;
        } else if take(&mut rest, b"|") {
            if depth == 0 { return None; }
        } else {
            let (&byte, tail) = rest.split_first()?;
            if !byte.is_ascii_alphanumeric() && !b"/%_:- ".contains(&byte) { return None; }
            rest = tail;
        }
    }
    if depth != 0 { return None; }
    let prefix = &body[..body.len() - rest.len()];
    let (suffix, mask, allow_empty, lazy) = capture_run(rest, language)?;
    // A lazy run can stop before a final LF at \Z even if its mask accepts LF.
    // In that case the greedy scanner would return different capture offsets.
    if !suffix.is_empty() || lazy && newline && contains(&mask, b'\n') { return None; }
    let prefixes = crate::regexp_finite::parse(prefix, 0)?;
    Some(Capture { mask, prefixes, newline, allow_empty })
}

fn capture_run(mut rest: &[u8], language: Language) -> Option<(&[u8], Mask, bool, bool)> {
    rest = rest.strip_prefix(b"(?<")?;
    capture_name(&mut rest, b'>')?;
    let mask = if take(&mut rest, b".") {
        crate::regexp_binary_atoms::mask(|byte| byte != b'\n')
    } else {
        if !rest.starts_with(b"[") { return None; }
        atom(&mut rest, language)?
    };
    let allow_empty = take(&mut rest, b"*");
    if !allow_empty && !take(&mut rest, b"+") { return None; }
    let lazy = take(&mut rest, b"?");
    Some((rest.strip_prefix(b")")?, mask, allow_empty, lazy))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn capture_is_mandatory_in_every_alternative() {
        assert!(compile(br"\A(?-mix:/(?:a|%61)/(?<key>[^/?#]+))\Z", 0).is_some());
        for p in [br"\Aa|b(?<k>[^/]+)\z".as_slice(), br"\A(?:a(?<k>[^/]+))\z", br"\A(?i:a(?<k>[^/]+))\z"] {
            assert!(compile(p, 0).is_none());
        }
    }

    #[test]
    fn affixes_do_not_expand_finite_options_across_the_prefix() {
        let word = "(?:_|%5f|%5F)".repeat(10);
        let pattern = format!(r"\A/{word}/(?<name>[^/]+)(?:\.|%2e|%2E)png\Z");
        let (table, newline, allow_empty) = affixes(pattern.as_bytes(), 0, true).unwrap();
        assert!(table.len() < 512);
        assert!(newline);
        assert!(!allow_empty);
    }

    #[test]
    fn terminal_affix_preserves_final_newline_capture() {
        let prefix = "(?:a|%61)".repeat(16);
        for (tail, newline) in [(r"[^/]+", false), (r".*?", true)] {
            let source = format!(r"\A(?-mix:/{prefix}/(?<key>{tail}))\Z");
            let (bytes, soft, _) = affixes(source.as_bytes(), 0, true).unwrap();
            assert_eq!(soft, newline);
            assert!(bytes.len() < 512);
        }
        let lazy = format!(r"\A{prefix}(?<key>[^/]+?)\Z");
        assert!(affixes(lazy.as_bytes(), 0, true).is_none());
    }

    #[test]
    fn affixes_require_a_unique_start_and_end_for_the_capture() {
        for source in [
            br"\A(?:a|ab)(?<name>[^/]+)\.png\z".as_slice(),
            br"\Aa(?<name>[^/]+)(?:z|xz)\z",
            br"\A(a)(?<name>[^/]+)\.png\z",
            br"\Aa(?<name>[^/]+)b\n\Z",
            br"\Aa(?<name>[^/]+)\.png",
        ] {
            assert!(affixes(source, 0, false).is_none(), "{source:?}");
        }
    }
    #[test]
    fn text_capture_only_admits_unicode_safe_runs() {
        for class in [r"[a-z]", r"[^/\?#]", r"[^\n]"] {
            let source = format!(r"\A/(?<key>{class}+)\Z");
            let (table, _, _) = text(source.as_bytes(), 0).unwrap().table();
            assert!(table[16..32].iter().all(|byte| *byte == table[16]));
            assert!(matches!(table[16], 0 | 255));
            assert!(text(source.as_bytes(), 32).is_none());
        }
        for class in [r"[\p{L}]", r"[\d]", r"[[:word:]]", r"[\xC0-\xFF]"] {
            let source = format!(r"\A/(?<key>{class}+)\z");
            assert!(text(source.as_bytes(), 0).is_none());
        }
    }

    #[test]
    fn terminal_wildcards_allow_empty_captures_and_respect_the_end_anchor() {
        let soft_end = text(br"\A/log/(?<tail>.*?)\Z", 0).unwrap();
        for path in [b"/log/".as_slice(), b"/log/\n"] {
            assert_eq!(soft_end.spans(path), Some(vec![Some([0, 5]), Some([5, 5])]));
        }
        assert_eq!(soft_end.spans("/log/雪\n".as_bytes()), Some(vec![Some([0, 8]), Some([5, 8])]));
        assert_eq!(soft_end.spans(b"/log/a\nb"), None);
        assert_eq!(text(br"\A/log/(?<tail>.*?)\z", 0).unwrap().spans(b"/log/\n"), None);
        assert!(text(br"\A/log/(?<tail>[^x]*?)\Z", 0).is_none());
    }

    #[test]
    fn constant_captures_follow_prefix_priority_and_byte_boundaries() {
        let greedy = text(br"\A(?:a|ab)(?<name>[^/]+)\Z", 0).unwrap();
        assert_eq!(greedy.spans("ab雪\n".as_bytes()), Some(vec![Some([0, 6]), Some([1, 6])]));
        assert_eq!(greedy.spans(b"a/"), None);
        let before_lf = text(br"\Aa(?<name>[a-z]+)\Z", 0).unwrap();
        assert_eq!(before_lf.spans(b"ab\n"), Some(vec![Some([0, 2]), Some([1, 2])]));
        assert_eq!(before_lf.spans(b"a\n"), None);
    }

}
