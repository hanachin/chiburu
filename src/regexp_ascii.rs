//! Prove that every full-subject alternative consumes ASCII bytes only.
use crate::regexp_syntax::{capture_name, literal_escape, next, take, trivia, Options};

pub(crate) fn anchored(source: &[u8], flags: i64) -> bool {
    if flags & !6 != 0 || source.len() > 16384 || !source.is_ascii() {
        return false;
    }
    Pattern { rest: source, options: Options::from_bits(flags) }.anchored().is_some()
}

struct Pattern<'a> {
    rest: &'a [u8],
    options: Options,
}

impl Pattern<'_> {
    fn take(&mut self, prefix: &[u8]) -> bool {
        take(&mut self.rest, prefix)
    }

    fn trivia(&mut self) -> Option<()> {
        trivia(&mut self.rest, self.options.extended)
    }

    fn anchored(&mut self) -> Option<()> {
        loop {
            self.trivia()?;
            if !self.take(br"\A") {
                return None;
            }
            self.sequence(0)?;
            if !self.take(br"\z") && !self.take(br"\Z") {
                return None;
            }
            self.trivia()?;
            if !self.take(b"|") {
                return self.rest.is_empty().then_some(());
            }
        }
    }

    fn sequence(&mut self, depth: u8) -> Option<()> {
        loop {
            self.trivia()?;
            if self.rest.is_empty() || self.rest.starts_with(b")") || self.rest.starts_with(b"|") {
                return Some(());
            }
            if self.rest.starts_with(br"\z") || self.rest.starts_with(br"\Z") {
                if depth == 0 {
                    return Some(());
                }
                self.rest = &self.rest[2..];
                continue;
            }
            if self.take(br"\A") {
                continue;
            }
            match next(&mut self.rest)? {
                b'(' => self.group(depth)?,
                b'[' => crate::regexp_finite::ascii_class(&mut self.rest)?,
                b'\\' => {
                    let code = next(&mut self.rest)?;
                    if !matches!(code, b'd' | b'h' | b'w' | b's') {
                        literal_escape(&mut self.rest, code, false)?;
                    }
                }
                b'.' | b'^' | b'$' | b']' | b'*' | b'+' | b'?' | b'{' | b'}' => return None,
                _ => {}
            }
            self.trivia()?;
            self.repetition()?;
        }
    }

    fn group(&mut self, depth: u8) -> Option<()> {
        if depth == 128 {
            return None;
        }
        let parent = self.options;
        if self.take(b"?") {
            if self.take(b"<") {
                capture_name(&mut self.rest, b'>')?;
            } else if self.take(b"'") {
                capture_name(&mut self.rest, b'\'')?;
            } else if !self.take(b":") && !self.take(b">") {
                let (scoped, enables_ignore_case) = self.options.scoped(&mut self.rest)?;
                if enables_ignore_case {
                    return None;
                }
                self.options = scoped;
            }
        }
        self.sequence(depth + 1)?;
        while self.take(b"|") {
            self.sequence(depth + 1)?;
        }
        self.options = parent;
        self.take(b")").then_some(())
    }

    fn repetition(&mut self) -> Option<()> {
        match self.rest.first() {
            Some(b'*' | b'+' | b'?') => {
                next(&mut self.rest)?;
            }
            Some(b'{') => {
                next(&mut self.rest)?;
                let first = self.number()?;
                if self.take(b",") {
                    let last = self.number()?;
                    if first.is_none() && last.is_none() || first.zip(last).is_some_and(|(a, b)| a > b) {
                        return None;
                    }
                } else if first.is_none() {
                    return None;
                }
                if !self.take(b"}") {
                    return None;
                }
            }
            _ => return Some(()),
        }
        self.trivia()?;
        if !self.take(b"?") {
            self.take(b"+");
        }
        Some(())
    }

    fn number(&mut self) -> Option<Option<u32>> {
        let mut value: Option<u32> = None;
        while let Some(&digit @ b'0'..=b'9') = self.rest.first() {
            value = Some(value.unwrap_or(0).checked_mul(10)?.checked_add(u32::from(digit - b'0'))?);
            next(&mut self.rest);
        }
        Some(value)
    }
}
