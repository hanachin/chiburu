//! Prove an anchored ASCII prefix followed by a greedy dot-star.
use crate::regexp_syntax::{next, take, trivia, Options};

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Profile {
    pub(crate) prefix: Vec<u8>,
    pub(crate) dot_all: bool,
    pub(crate) final_newline: bool,
}

impl Profile {
    pub(crate) fn match_end(&self, subject: &[u8]) -> Option<usize> {
        let tail = subject.strip_prefix(self.prefix.as_slice())?;
        let len = if self.dot_all {
            tail.len()
        } else {
            tail.iter().position(|&byte| byte == b'\n').unwrap_or(tail.len())
        };
        (len == tail.len() || self.final_newline && len + 1 == tail.len())
            .then_some(self.prefix.len() + len)
    }
}

pub(crate) fn profile(mut source: &[u8], flags: i64) -> Option<Profile> {
    if flags & !6 != 0 || !source.is_ascii() {
        return None;
    }
    let options = Options::from_bits(flags);
    trivia(&mut source, options.extended)?;
    if !take(&mut source, br"\A") {
        return None;
    }
    let (prefix, dot_all) = star(&mut source, options)?;
    trivia(&mut source, options.extended)?;
    let final_newline = take(&mut source, br"\Z");
    if !final_newline && !take(&mut source, br"\z") {
        return None;
    }
    trivia(&mut source, options.extended)?;
    source.is_empty().then_some(Profile { prefix, dot_all, final_newline })
}

fn star(source: &mut &[u8], mut options: Options) -> Option<(Vec<u8>, bool)> {
    let mut scopes = Vec::new();
    let mut prefix = Vec::new();
    loop {
        trivia(source, options.extended)?;
        if take(source, b".") {
            break;
        }
        if take(source, b"(?") {
            if !take(source, b":") && !take(source, b">") {
                (options, _) = options.scoped(source)?;
            }
            scopes.push(options);
            continue;
        }
        let literal = match next(source)? {
            b'\\' => {
                let code = next(source)?;
                crate::regexp_syntax::literal_escape(source, code, false)?
            }
            byte if !b"^$*+?{}[]()|".contains(&byte) => byte,
            _ => return None,
        };
        if options.ignore_case && literal.is_ascii_alphabetic() {
            return None;
        }
        prefix.push(literal);
    }
    trivia(source, options.extended)?;
    if !take(source, b"*") {
        if !take(source, b"{0") {
            return None;
        }
        while take(source, b"0") {}
        if !take(source, b",}") {
            return None;
        }
    }
    for scope in scopes.into_iter().rev() {
        trivia(source, scope.extended)?;
        if !take(source, b")") {
            return None;
        }
    }
    Some((prefix, options.dot_all))
}

#[cfg(test)]
mod tests {
    use super::profile;

    #[test]
    fn extended_mode_does_not_ignore_vertical_tab() {
        assert_eq!(profile(b"\\A.\x0b*\\z", 2), None);
    }

    #[test]
    fn literal_prefix_preserves_byte_spans_and_end_anchor() {
        let soft = profile(br"\A(?-mix:(?-mix:\/asset\/.*))\Z", 0).unwrap();
        assert_eq!(soft.match_end(b"/asset/"), Some(7));
        assert_eq!(soft.match_end(b"/asset/\xff\n"), Some(8));
        assert_eq!(soft.match_end(b"/asset/a\nb"), None);
        assert_eq!(soft.match_end(b"/other/"), None);
        let strict = profile(br"\A/asset/.*\z", 0).unwrap();
        assert_eq!(strict.match_end(b"/asset/\n"), None);
        let dot_all = profile(br"\A/asset/(?m:.*)\Z", 0).unwrap();
        assert_eq!(dot_all.match_end(b"/asset/a\nb"), Some(10));
        assert!(profile(br"\A(?i:/asset/.*)\Z", 0).is_none());
        assert!(profile(br"\A/(asset/.*)\Z", 0).is_none());
        assert!(profile(br"\A/asset/.*?\Z", 0).is_none());
    }
}
