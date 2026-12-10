//! Lexical rules shared by the source-only binary Regexp proofs.

#[derive(Clone, Copy)]
pub(crate) struct Options {
    pub(crate) ignore_case: bool,
    pub(crate) extended: bool,
    pub(crate) dot_all: bool,
}

impl Options {
    pub(crate) fn from_bits(flags: i64) -> Self {
        Self {
            ignore_case: flags & 1 != 0,
            extended: flags & 2 != 0,
            dot_all: flags & 4 != 0,
        }
    }

    pub(crate) fn scoped(self, source: &mut &[u8]) -> Option<(Self, bool)> {
        let (options, enables_ignore_case, scoped) = self.modifiers(source)?;
        scoped.then_some((options, enables_ignore_case))
    }

    pub(crate) fn modifiers(mut self, source: &mut &[u8]) -> Option<(Self, bool, bool)> {
        let mut enable = true;
        let mut enables_ignore_case = false;
        loop {
            match next(source)? {
                b'i' => {
                    self.ignore_case = enable;
                    enables_ignore_case |= enable;
                }
                b'm' => self.dot_all = enable,
                b'x' => self.extended = enable,
                b'-' => enable = false,
                end @ (b':' | b')') => return Some((self, enables_ignore_case, end == b':')),
                _ => return None,
            }
        }
    }
}

pub(crate) fn take(source: &mut &[u8], prefix: &[u8]) -> bool {
    if let Some(rest) = source.strip_prefix(prefix) {
        *source = rest;
        true
    } else {
        false
    }
}

pub(crate) fn next(source: &mut &[u8]) -> Option<u8> {
    let (&byte, rest) = source.split_first()?;
    *source = rest;
    Some(byte)
}

pub(crate) fn trivia(source: &mut &[u8], extended: bool) -> Option<()> {
    loop {
        if extended {
            // Ruby extended mode leaves vertical tab significant.
            let width = source.iter().take_while(|b| b.is_ascii_whitespace()).count();
            *source = &source[width..];
        }
        if take(source, b"(?#") {
            loop {
                match next(source)? {
                    b')' => break,
                    b'\\' => {
                        next(source)?;
                    }
                    _ => {}
                }
            }
        } else if extended && take(source, b"#") {
            *source = source
                .iter()
                .position(|&b| b == b'\n')
                .map_or(&[], |i| &source[i + 1..]);
        } else {
            break;
        }
    }
    Some(())
}

pub(crate) fn capture_name(source: &mut &[u8], close: u8) -> Option<()> {
    let end = source.iter().position(|&byte| byte == close)?;
    let (name, tail) = source.split_at(end);
    if !name.first()?.is_ascii_alphabetic()
        || !name.iter().all(|b| b.is_ascii_alphanumeric() || *b == b'_')
    {
        return None;
    }
    *source = &tail[1..];
    Some(())
}

pub(crate) fn literal_escape(source: &mut &[u8], code: u8, in_class: bool) -> Option<u8> {
    Some(match code {
        b'a' => 7,
        b'b' if in_class => 8,
        b'e' => 27,
        b'f' => 12,
        b'n' => b'\n',
        b'r' => b'\r',
        b't' => b'\t',
        b'v' => 11,
        b'x' | b'u' => {
            let max = if code == b'x' { 2 } else { 4 };
            let mut value = 0;
            let mut digits = 0;
            while digits < max {
                let Some(digit) = source.first().and_then(|&b| char::from(b).to_digit(16)) else {
                    break;
                };
                next(source);
                value = value * 16 + digit;
                digits += 1;
            }
            if digits == 0 || code == b'u' && digits != 4 || value > 127 {
                return None;
            }
            value as u8
        }
        b'c' => match next(source)? {
            b'?' => 127,
            byte @ (b'@'..=b'_' | b'a'..=b'z') => byte & 31,
            _ => return None,
        },
        b'0'..=b'7' => {
            let mut value = u16::from(code - b'0');
            let mut digits = 1;
            for _ in 0..2 {
                let Some(&digit @ b'0'..=b'7') = source.first() else { break };
                next(source);
                value = value * 8 + u16::from(digit - b'0');
                digits += 1;
            }
            if value > 127 || !in_class && code != b'0' && digits != 3 {
                return None;
            }
            value as u8
        }
        byte if !byte.is_ascii_alphanumeric() => byte,
        _ => return None,
    })
}
