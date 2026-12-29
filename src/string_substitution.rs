//! Literal String substitution with the captured Ruby block calling convention.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, Expr, PureOp, Types},
    machine::{Call, Machine, ReturnTo, Step},
    string_replace,
    value::Value,
};
use std::{ops::Range, rc::Rc};

type R<T> = Result<T, Failure>;

const MAX_PAYLOAD: usize = (1 << 26) - 8;

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> R<Option<Step>> {
    if !matches!(name, "sub" | "sub!" | "gsub" | "gsub!") || expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    if !(1..=2).contains(&args.len()) {
        verify(m, "String", name, implicit)?;
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    }
    let (pattern, template, source) = {
        let arena = m.expressions.borrow();
        let Some(pattern) = arena.literal_bytes(&args[0]).filter(|bytes| bytes.is_ascii()) else {
            return Ok(None);
        };
        let template = match args.get(1) {
            Some(value) => match arena.literal_content(value) {
                Some(template) => Some(template),
                None => return Ok(None),
            },
            None if matches!(block, Value::Block { .. }) => None,
            None => return Ok(None),
        };
        let source = arena.literal_content(receiver).filter(|(bytes, _)| bytes.is_ascii());
        (pattern, template, source)
    };
    let global = matches!(name, "gsub" | "gsub!");
    let bang = name.ends_with('!');
    let Some((source, encoding)) = source else {
        let Some((template, _)) = template else { return Ok(None) };
        return runtime(m, receiver, name, pattern, template, implicit, destination);
    };
    // The native literal matcher operates in bytes. ASCII content makes byte
    // positions and character positions coincide, including empty matches.
    if template.as_ref().is_some_and(|(bytes, mode)| *mode != encoding && !bytes.is_ascii()) {
        return Ok(None);
    }
    if template.is_none() && bang && crate::string_mutability::shared(m, receiver) {
        return Ok(None);
    }
    verify_methods(m, name, bang, implicit)?;
    if bang {
        crate::string_mutability::check_for_content_change(m, receiver)?;
    }
    let fold_limit = m.request_work.as_ref().map_or(m.node_budget, |work| m.node_budget.min(work.borrow().window));
    let matches = matches_in(&source, &pattern, global, fold_limit)?;
    crate::regexp::mark_backref(m)?;
    if matches.is_empty() {
        let result = if bang { Value::Nil } else { text(m, source, encoding) };
        return returning(m, result, destination);
    }
    if let Some((template, _)) = template {
        let mut output = Vec::new();
        let mut previous = 0;
        for found in matches {
            append(&mut output, &source[previous..found.start])?;
            expand(&mut output, &template, &source, &found)?;
            previous = found.end;
        }
        append(&mut output, &source[previous..])?;
        let result = text(m, output, encoding);
        if bang {
            let (value, action) = string_replace::apply(m, receiver, &result)?;
            return string_replace::finish(m, value, action, destination);
        }
        return returning(m, result, destination);
    }
    verify(m, "String", "dup", false)?;
    Ok(Some(Step::StringSubstitution(Box::new(Iteration {
        receiver: receiver.clone(),
        needle: args[0].clone(),
        block: block.clone(),
        source: source.into(),
        pattern: pattern.into(),
        matches: matches.into(),
        encoding,
        next: 0,
        output: Vec::new(),
        bang,
    }), destination)))
}

fn runtime(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    pattern: Vec<u8>,
    template: Vec<u8>,
    implicit: bool,
    destination: usize,
) -> R<Option<Step>> {
    // An ASCII needle never matches within a multibyte code point.
    let unicode = {
        let arena = m.expressions.borrow();
        arena.encoding(receiver) == Some(Encoding::Utf8)
            && crate::branch_facts::valid_content(m, &arena, receiver)
    };
    if pattern.is_empty() || !template.is_ascii() || !(unicode || crate::branch_facts::ascii_content(m, receiver)) {
        return Ok(None);
    }
    // Prefix and suffix references depend on the match position.
    if escapes(&template).any(|escape| matches!(escape, Token::Prefix | Token::Suffix)) {
        return Ok(None);
    }
    let mut replacement = Vec::new();
    expand(&mut replacement, &template, &pattern, &(0..pattern.len()))?;
    let global = matches!(name, "gsub" | "gsub!");
    let bang = name.ends_with('!');
    let width = crate::numeric::byte_width(&m.expressions.borrow(), receiver).and_then(|width| {
        crate::numeric::substitution_width(
            width, u32::try_from(pattern.len()).ok()?, u32::try_from(replacement.len()).ok()?, global,
        )
    });
    if !width.is_some_and(|size| size as usize <= MAX_PAYLOAD) {
        return Ok(None);
    }

    verify_methods(m, name, bang, implicit)?;
    let pattern = Value::Bytes(pattern.into());
    if bang {
        crate::string_mutability::check_for_content_change(m, receiver)?;
        let found = m.expressions.borrow_mut().apply(
            PureOp::Include, vec![receiver.clone(), pattern.clone()], Types::BOOL,
        );
        match m.resolve(&found).truth_known() {
            Some(true) => {}
            Some(false) => {
                crate::regexp::mark_backref(m)?;
                return returning(m, Value::Nil, destination);
            }
            None => return Ok(Some(Step::Refine { value: found, nil_test: false })),
        }
    }
    crate::regexp::mark_backref(m)?;
    let result = m.expressions.borrow_mut().fresh(
        Expr::Substitute {
            value: receiver.clone(),
            pattern,
            replacement: Value::Bytes(replacement.into()).into(),
            fold_ascii: false,
            global,
        },
        Types::BYTES,
    );
    if bang {
        let (value, action) = string_replace::apply(m, receiver, &result)?;
        string_replace::finish(m, value, action, destination)
    } else {
        returning(m, result, destination)
    }
}

fn verify_methods(m: &mut Machine, name: &str, bang: bool, implicit: bool) -> R<()> {
    verify(m, "String", name, implicit)?;
    for helper in [
        "__string_sub", "__core_ruby_string_replacement", "__to_str", "__core_string_char_slice",
        "__chiburu_backref_substitution_set",
    ] {
        verify(m, "String", helper, true)?;
    }
    for helper in ["+", "length", "index"] {
        verify(m, "String", helper, false)?;
    }
    if bang {
        verify(m, "String", "__core_string_mutable", true)?;
        verify(m, "String", "__core_string_replace", true)?;
    }
    for (owner, selector) in [("Regexp", "match"), ("Regexp", "__search"), ("MatchData", "begin"), ("MatchData", "[]")] {
        verify(m, owner, selector, selector.starts_with("__"))?;
    }
    Ok(())
}

fn matches_in(source: &[u8], pattern: &[u8], global: bool, budget: u64) -> R<Vec<Range<usize>>> {
    let mut scan = 0;
    let mut matches = Vec::new();
    while scan <= source.len() {
        let start = if pattern.is_empty() {
            Some(scan)
        } else {
            source[scan..].windows(pattern.len()).position(|bytes| bytes == pattern).map(|at| scan + at)
        };
        let Some(start) = start else { break };
        if matches.len() as u64 >= budget {
            return Err("String substitution exceeds analysis budget".into());
        }
        let end = start + pattern.len();
        matches.push(start..end);
        if !global {
            break;
        }
        scan = end + usize::from(pattern.is_empty());
    }
    Ok(matches)
}

#[derive(Clone, Copy)]
enum Token {
    Byte(u8),
    Unknown(u8),
    Whole,
    Prefix,
    Suffix,
    DropCapture,
}

fn escapes(template: &[u8]) -> impl Iterator<Item = Token> + '_ {
    let mut bytes = template.iter().copied();
    std::iter::from_fn(move || {
        let byte = bytes.next()?;
        if byte != b'\\' {
            return Some(Token::Byte(byte));
        }
        Some(match bytes.next() {
            Some(b'&' | b'0') => Token::Whole,
            Some(b'`') => Token::Prefix,
            Some(b'\'') => Token::Suffix,
            Some(b'1'..=b'9') => Token::DropCapture,
            Some(b'\\') | None => Token::Byte(b'\\'),
            Some(byte) => Token::Unknown(byte),
        })
    })
}

fn expand(output: &mut Vec<u8>, template: &[u8], source: &[u8], found: &Range<usize>) -> R<()> {
    for token in escapes(template) {
        match token {
            Token::Byte(byte) => append(output, &[byte])?,
            Token::Unknown(byte) => append(output, &[b'\\', byte])?,
            Token::Whole => append(output, &source[found.clone()])?,
            Token::Prefix => append(output, &source[..found.start])?,
            Token::Suffix => append(output, &source[found.end..])?,
            Token::DropCapture => {}
        }
    }
    Ok(())
}

fn append(output: &mut Vec<u8>, bytes: &[u8]) -> R<()> {
    if bytes.len() > MAX_PAYLOAD.saturating_sub(output.len()) {
        return Err("String substitution exceeds Wasm memory".into());
    }
    output.extend_from_slice(bytes);
    Ok(())
}

fn text(m: &Machine, bytes: Vec<u8>, encoding: Encoding) -> Value {
    let mut arena = m.expressions.borrow_mut();
    let value = arena.fresh_copy(Value::Bytes(bytes.into()));
    if encoding == Encoding::Utf8 { value } else { arena.encoded(value, encoding, Types::BYTES) }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Iteration {
    receiver: Value,
    needle: Value,
    block: Value,
    source: Rc<[u8]>,
    pattern: Rc<[u8]>,
    matches: Rc<[Range<usize>]>,
    encoding: Encoding,
    next: usize,
    output: Vec<u8>,
    bang: bool,
}

impl Iteration {
    pub(crate) fn visit(&self, visit: &mut impl FnMut(&Value) -> bool) -> bool {
        visit(&self.receiver) && visit(&self.needle) && visit(&self.block)
    }

    pub(crate) fn accepts_break(&self, target: &Value) -> bool {
        self.block == *target
    }

    pub(crate) fn enter(mut self: Box<Self>, m: &mut Machine, destination: usize) -> R<()> {
        let index = self.next;
        let found = &self.matches[index];
        let end = if index == 0 { 0 } else { self.matches[index - 1].end };
        append(&mut self.output, &self.source[end..found.start])?;
        let argument = text(m, self.source[found.clone()].to_vec(), self.encoding);
        let Value::Block { rid, receiver, incoming, .. } = &self.block else {
            return Err("String substitution requires a lexical block".into());
        };
        let call = Call {
            rid: *rid,
            receiver: receiver.as_ref().clone(),
            args: vec![argument],
            closure: self.block.clone(),
            block: incoming.as_ref().clone(),
            entry: None,
            keywords: Vec::new(),
            destination,
        };
        self.next += 1;
        m.enter_with(call, ReturnTo::StringSubstitution(self))
    }

    pub(crate) fn resume(mut self: Box<Self>, m: &mut Machine, value: Value, destination: usize) -> R<Option<Value>> {
        let receiver = m.materialize(&self.receiver)?;
        let pattern = m.materialize(&self.needle)?;
        {
            let arena = m.expressions.borrow();
            let intact = arena.literal_content(&receiver)
                .is_some_and(|(bytes, mode)| mode == self.encoding && bytes.as_slice() == self.source.as_ref())
                && arena.literal_bytes(&pattern).is_some_and(|bytes| bytes.as_slice() == self.pattern.as_ref());
            if !intact {
                return Err("String substitution block modifies the search inputs".into());
            }
        }
        let value = m.materialize(&value)?;
        let value = if expr::types(&value) == Some(Types::BYTES) {
            value
        } else {
            crate::dynamic::send(m, &value, "to_s", &[], false)?
                .ok_or("String substitution block needs represented text")?
        };
        let (bytes, mode) = m.expressions.borrow().literal_content(&value)
            .ok_or("String substitution block needs source-known text")?;
        if mode != self.encoding && !bytes.is_ascii() {
            return Err("String substitution block changes the output encoding".into());
        }
        append(&mut self.output, &bytes)?;
        if self.next < self.matches.len() {
            self.enter(m, destination)?;
            return Ok(None);
        }
        append(&mut self.output, &self.source[self.matches[self.next - 1].end..])?;
        let result = text(m, std::mem::take(&mut self.output), self.encoding);
        if !self.bang {
            return Ok(Some(result));
        }
        if crate::string_mutability::shared(m, &receiver) {
            return Err("String substitution block exposes the mutated receiver".into());
        }
        let (value, action) = string_replace::apply(m, &receiver, &result)?;
        if action.is_some() {
            return Err("String substitution block needs a shared write continuation".into());
        }
        Ok(Some(value))
    }
}
