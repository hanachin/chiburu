//! A source-proved subset of Regexp for finite ASCII substitutions.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, Expr, PureOp, Types},
    host::Scalar,
    machine::{Machine, Step},
    opcode::Opcode,
    value::Value,
};
use std::rc::Rc;

pub const BACKREF: &str = "unmaterialized Regexp backreference";

pub(crate) fn span_pairs_shape() -> &'static Scalar {
    static SHAPE: std::sync::OnceLock<Scalar> = std::sync::OnceLock::new();
    SHAPE.get_or_init(|| {
        // The span validator bounds both offsets by the subject's Wasm byte length.
        let offset = Scalar::Integer {
            bytes: 8,
            signed: true,
            min: 0,
            max: i64::from(u32::MAX),
        };
        Scalar::List(Box::new(Scalar::Option(Box::new(Scalar::List(Box::new(
            offset,
        ))))))
    })
}

fn fixed_binary(source: &[u8], flags: i64, subject: &Value) -> Option<Expr> {
    // Ruby ^ and $ match line boundaries. A literal between greedy ASCII
    // whitespace runs can be matched directly on binary bytes at offset zero.
    if let Some(literal) = source.strip_prefix(br"^\s*").and_then(|s| s.strip_suffix(br"\s*$")) {
        if matches!(flags, 0 | 32) && !literal.is_empty() && literal.len() <= 128
            && literal.iter().all(|b| b.is_ascii_alphanumeric() || b"/_-".contains(b))
        {
            return Some(Expr::LineLiteralSpans { value: subject.clone(), literal: literal.to_vec() });
        }
    }
    if source == br"^\w+/\w+" && matches!(flags, 0 | 32) {
        return Some(Expr::WordSlashSpans { value: subject.clone() });
    }
    if let Some(expression) = affix_spans(source, flags, subject, false) {
        return Some(expression);
    }
    if let Some((table, newline, allow_empty)) = crate::regexp_prefix_capture::compile(source, flags) {
        return Some(Expr::PrefixCaptureSpans {
            value: subject.clone(), table: Value::Bytes(table.into()), newline, allow_empty,
        });
    }
    if let Some(expression) = choice_spans(source, flags, subject) {
        return Some(expression);
    }
    // The caller proved a binary subject. NOENCODING selects that same
    // byte alphabet and leaves the finite pattern's other flags in effect.
    if let Some(pattern) = crate::regexp_finite::parse(source, flags & !32) {
        return Some(Expr::FiniteMatch {
            value: subject.clone(),
            table: Value::Bytes(pattern.table().into()),
            start: pattern.start,
            end: pattern.end,
            spans: true,
        });
    }
    if let Some(expression) = dotstar_spans(source, flags, subject) {
        return Some(expression);
    }
    if let Some((table, capture)) = crate::regexp_byte_masks::compile(source, flags) {
        return Some(Expr::ByteMaskSpans {
            value: subject.clone(),
            table: Value::Bytes(table.into()),
            capture,
        });
    }
    crate::regexp_lookahead::compile(source, flags).map(|table| Expr::LookaheadSpans {
        value: subject.clone(),
        table: Value::Bytes(table.into()),
    })
}

fn dotstar_spans(source: &[u8], flags: i64, subject: &Value) -> Option<Expr> {
    let profile = crate::regexp_binary_dotstar::profile(source, flags)?;
    Some(Expr::DotStarSpans {
        value: subject.clone(),
        prefix: profile.prefix,
        dot_all: profile.dot_all,
        final_newline: profile.final_newline,
    })
}

fn affix_spans(source: &[u8], flags: i64, subject: &Value, text: bool) -> Option<Expr> {
    let (table, newline, allow_empty) = crate::regexp_prefix_capture::affixes(source, flags, text)?;
    Some(Expr::AffixCaptureSpans {
        value: subject.clone(), table: Value::Bytes(table.into()), newline, allow_empty,
    })
}

// Search spans are byte offsets, including for valid UTF-8. Full-subject
// anchors, ASCII delimiters and LF can only select character boundaries.
fn choice_spans(source: &[u8], flags: i64, subject: &Value) -> Option<Expr> {
    let (body, newline) = crate::regexp_prefix_capture::anchored_body(source, flags)?;
    let parts = crate::regexp_finite::literal_affix(body, false)?;
    if !crate::regexp_prefix_capture::many_choices(&parts) { return None; }
    let table = crate::regexp_finite_trie::sequence(parts.iter().map(Vec::as_slice))?;
    Some(Expr::FiniteMatch {
        value: subject.clone(), table: Value::Bytes(table.into()),
        start: 1, end: if newline { 2 } else { 1 }, spans: true,
    })
}

fn captureless_text(source: &[u8], flags: i64, subject: &Value) -> Option<Expr> {
    if flags != 0 { return None; }
    if let Some(expression) = choice_spans(source, flags, subject) {
        return Some(expression);
    }
    if let Some(expression) = dotstar_spans(source, flags, subject) {
        return Some(expression);
    }
    if source.starts_with(b"[") && source.is_ascii() {
        let mut rest = source;
        if let Some(mask) = crate::regexp_binary_atoms::atom(&mut rest, crate::regexp_binary_atoms::Language::Text) {
            if rest.is_empty() {
                return Some(Expr::ByteMaskSpans {
                    value: subject.clone(), table: Value::Bytes(mask.to_vec().into()), capture: false,
                });
            }
        }
    }
    let literal = if let Some(line) = source.strip_prefix(b"^") {
        line
    } else {
        let anchored = source.strip_prefix(br"\A")?;
        let body = anchored.strip_suffix(br"\z").or_else(|| anchored.strip_suffix(br"\Z"))?;
        match body.strip_prefix(b"(?-mix:") {
            Some(group) => group.strip_suffix(b")")?,
            None => body,
        }
    };
    if literal.is_empty() || !literal.iter().all(|b| b.is_ascii_alphanumeric() || b"/_:- ".contains(b)) {
        return None;
    }
    let pattern = crate::regexp_finite::parse(source, flags)?;
    Some(Expr::FiniteMatch {
        value: subject.clone(), table: Value::Bytes(pattern.table().into()),
        start: pattern.start, end: pattern.end, spans: true,
    })
}

fn text_spans(m: &mut Machine, source: &[u8], flags: i64, subject: &Value, args: &[Value]) -> Option<Value> {
    let expression = if let Some(expression) = affix_spans(source, flags, subject, true) {
        expression
    } else if let Some(capture) = crate::regexp_prefix_capture::text(source, flags) {
        let literal = m.expressions.borrow().literal_bytes(subject);
        if let Some(bytes) = literal {
            return Some(crate::regexp_constant::ruby_spans(m, capture.spans(&bytes)));
        }
        let (table, newline, allow_empty) = capture.table();
        Expr::PrefixCaptureSpans { value: subject.clone(), table: Value::Bytes(table.into()), newline, allow_empty }
    } else {
        let expression = captureless_text(source, flags, subject)?;
        let constant = crate::regexp_constant::evaluate(&m.expressions.borrow(), args, false);
        if let Some(found) = constant {
            return Some(crate::regexp_constant::ruby_spans(m, found.map(crate::regexp_constant::Match::spans)));
        }
        expression
    };
    Some(m.expressions.borrow_mut().intern(expression, Types::ARRAY.union(Types::NIL)))
}

fn binary_dfa(source: &[u8], flags: i64, subject: &Value) -> Option<Expr> {
    let dfa = crate::regexp_binary_dfa::compile(source, flags)?;
    Some(Expr::DfaSpans {
        value: subject.clone(),
        table: Value::Bytes(dfa.table.into()),
        states: dfa.states,
        columns: dfa.columns,
    })
}

// All consuming atoms admitted by compile_text match ASCII bytes only.
fn test_ascii_pattern(m: &Machine, pattern: &[u8], flags: i64, subject: &Value) -> Option<Value> {
    use crate::regexp_binary_dfa::Text;
    let matcher = crate::regexp_binary_dfa::compile_text(pattern, flags)?;
    let mut arena = m.expressions.borrow_mut();
    Some(match matcher {
        Text::Literal(bytes) => arena.apply(
            PureOp::Include, vec![subject.clone(), Value::Bytes(bytes.into())], Types::BOOL,
        ),
        Text::Search(dfa) => arena.intern(
            Expr::DfaTest {
                value: subject.clone(),
                table: Value::Bytes(dfa.table.into()),
                states: dfa.states,
                columns: dfa.columns,
            },
            Types::BOOL,
        ),
    })
}

/// Lower the pinned Regexp#match? transport for source-proved patterns.
pub(crate) fn native_test(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if name != "test"
        || !matches!(receiver, Value::Class(class) if class.as_ref() == "Host::Regexp")
        || *block != Value::Nil
        || !m.stack.last().is_some_and(|frame| {
            frame.entry.as_deref() == Some("Regexp#match?")
                && m.world.snapshot["core_methods"]["Regexp#match?"].as_u64()
                    == Some(frame.record.id)
        })
    {
        return Ok(None);
    }
    let [source, flags, subject, offset] = args else {
        return Ok(None);
    };
    let owner = m.world.owner(receiver, &m.state)?;
    let Some(contracts) = &mut m.contracts else {
        return Ok(None);
    };
    contracts.source_method(&mut m.world, &owner, "test")?;
    if m.world.lookup(&owner, "__wit_test", true, true, false, None)?.is_some() {
        return Err("Regexp test primitive overridden".into());
    }
    if let Some(literal_args) = proved_text_arguments(m, args) {
        if let Some(crate::regexp_constant_host::Answer::Test(matched)) =
            crate::regexp_constant::fold_text(m, &literal_args, true)
        {
            crate::host::source_contract()?;
            return returning(m, Value::Bool(matched), destination);
        }
    }
    if let Some(step) = crate::string_encoding::validate_bytes(m, subject)? {
        return Ok(Some(step));
    }
    if let Some(step) = check_fixed_encoding(m, source, flags, subject)? { return Ok(Some(step)); }
    if crate::regexp_capture_bytes::impossible(&m.expressions.borrow(), source, flags, subject) {
        return returning(m, Value::Bool(false), destination);
    }
    let pattern = m.expressions.borrow().literal_bytes(source).zip(flags.small().ok());
    let literal = m.expressions.borrow().literal_bytes(subject);
    if literal.is_none() && offset.small() == Ok(0) {
        if let Some(result) = pattern.as_ref().and_then(|(p, f)| test_ascii_pattern(m, p, *f, subject)) {
            return returning(m, result, destination);
        }
    }
    let binary = match binary_subject(m, subject) {
        Ok(binary) => binary,
        Err(step) => return Ok(Some(step)),
    };
    if !binary {
        if let Some(crate::regexp_constant_host::Answer::Test(matched)) =
            crate::regexp_constant::fold_text(m, args, true)
        {
            crate::host::source_contract()?;
            return returning(m, Value::Bool(matched), destination);
        }
        if literal.is_some() && offset.small() == Ok(0) {
            if let Some(result) = pattern.as_ref().and_then(|(p, f)| test_ascii_pattern(m, p, *f, subject)) {
                return returning(m, result, destination);
            }
        }
        return Ok(None);
    }
    if let Some(bytes) = literal.filter(|bytes| bytes.len() <= 4096 && offset.small() == Ok(0)) {
        if let Some(finite) = pattern.as_ref().and_then(|(p, flags)| crate::regexp_finite::parse(p, flags & !32)) {
            return returning(m, Value::Bool(finite.find(&bytes, 0).is_some()), destination);
        }
    }
    let expression = pattern.as_ref().and_then(|(pattern, flags)| {
        (offset.small() == Ok(0))
            .then(|| fixed_binary(pattern, *flags, subject))
            .flatten()
    });
    let expression = if let Some(expression) = expression {
        expression
    } else {
        if crate::branch_facts::ascii_content(m, subject) {
            return Ok(None);
        }
        if let Some(expression) = pattern.as_ref().and_then(|(pattern, flags)| {
            (offset.small() == Ok(0))
                .then(|| binary_dfa(pattern, *flags, subject))
                .flatten()
        }) {
            expression
        } else {
            if !pattern.as_ref().is_some_and(|(pattern, flags)| crate::regexp_ascii::anchored(pattern, *flags)) {
                if offset.small() == Ok(0) && pattern.as_ref().is_some_and(|(p, f)| byte_compatible_pattern(p, *f)) {
                    return byte_search(m, receiver, args, destination, true);
                }
                return Err("binary Regexp subject needs an encoding-aware matcher".into());
            }
            return ascii_subject(m, subject, Value::Bool(false), destination);
        }
    };
    let result = {
        let mut arena = m.expressions.borrow_mut();
        let spans = arena.intern(expression, Types::ARRAY.union(Types::NIL));
        let absent = arena.apply(PureOp::IsNil, vec![spans], Types::BOOL);
        arena.apply(PureOp::Not, vec![absent], Types::BOOL)
    };
    returning(m, result, destination)
}

// The byte and text matchers use the same reply shape. A captureless
// proof is checked against the span count before Ruby can observe a match.
fn captureless_pattern(bytes: &[u8], flags: i64, finite: bool, shape: Option<&crate::regexp_metadata::Metadata>) -> bool {
    // Even when a pattern uses syntax outside the metadata reader,
    // no capturing group can start without an opening parenthesis.
    !bytes.contains(&b'(') || crate::regexp_binary_dotstar::profile(bytes, flags).is_some()
        || finite || bytes.is_ascii() && !bytes.contains(&b'#')
            && shape.and_then(|shape| shape.capture_bodies.as_ref()).is_some_and(|bodies| bodies.is_empty())
}

// A byte index and a character position coincide in an ASCII-8BIT
// subject. Keep match? side-effect free and only construct Ruby MatchData
// in the search caller. Neither path rewrites the original String.
fn byte_search(m: &mut Machine, receiver: &Value, args: &[Value], destination: usize, predicate: bool)
    -> Result<Option<Step>, Failure>
{
    let mut call = crate::host::prepare(m, receiver, "__wit_search_bytes", args, true, &Value::Nil, destination)?
        .ok_or("binary Regexp search primitive missing")?;
    let mut arena = m.expressions.borrow_mut();
    let captureless = !predicate && arena.literal_bytes(&args[0]).zip(args[1].small().ok()).is_some_and(|(bytes, flags)| {
        captureless_pattern(&bytes, flags, crate::regexp_finite::parse(&bytes, flags).is_some(),
            crate::regexp_metadata::parse(&bytes, flags).as_ref())
    });
    if captureless {
        call.expected_list_length = Some(1);
    }
    let spans = arena.fresh(Expr::SpanPairs {
        value: call.result, captureless, capture_origin: None, capture_alphabets: None,
    }, Types::ARRAY.union(Types::NIL));
    call.result = if predicate { arena.apply(PureOp::Truth, vec![spans], Types::BOOL) } else { spans };
    Ok(Some(Step::Host(call)))
}

fn ascii_subject(
    m: &mut Machine,
    subject: &Value,
    no_match: Value,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let test = m.expressions.borrow_mut().apply(
        PureOp::AsciiOnly, vec![subject.clone()], Types::BOOL,
    );
    match crate::branch_facts::known(m, &test) {
        Some(true) => Ok(None),
        Some(false) => returning(m, no_match, destination),
        None => Ok(Some(Step::Refine { value: test, nil_test: false })),
    }
}

// FIXEDENCODING alone can also mean a binary pattern. Inspect the
// pattern's own encoding before treating non-ASCII bytes as incompatible.
// This check precedes even a proved miss: Ruby can still raise on a miss.
fn check_fixed_encoding(
    m: &Machine, source: &Value, flags: &Value, subject: &Value,
) -> Result<Option<Step>, Failure> {
    if !flags.small().is_ok_and(|bits| bits & 48 == 16)
        || m.expressions.borrow().encoding(source) != Some(Encoding::Utf8)
        || crate::branch_facts::ascii_content(m, subject)
    {
        return Ok(None);
    }
    match binary_subject(m, subject) {
        Err(step) => return Ok(Some(step)),
        Ok(false) => return Ok(None),
        Ok(true) => {}
    }
    let test = m.expressions.borrow_mut().apply(PureOp::AsciiOnly, vec![subject.clone()], Types::BOOL);
    match crate::branch_facts::known(m, &test) {
        Some(true) => Ok(None),
        Some(false) => Err(Failure::Ruby(Value::error_with_message(
            "Encoding::CompatibilityError",
            Value::text("incompatible encoding regexp match (UTF-8 regexp with BINARY (ASCII-8BIT) string)"),
        ))),
        None => Ok(Some(Step::Refine { value: test, nil_test: false })),
    }
}

// Valid UTF-8 and US-ASCII use the same text matcher. Only a byte-mode
// search with non-ASCII input can need a different matcher.
fn binary_subject(m: &Machine, subject: &Value) -> Result<bool, Step> {
    if crate::branch_facts::ascii_content(m, subject) {
        return Ok(false);
    }
    if let Some(mode) = m.expressions.borrow().non_ascii_encoding(subject) {
        return Ok(mode == Encoding::Binary);
    }
    let modes = crate::heap_strings::modes(m, subject);
    if !modes.contains(Encoding::Binary) || modes == crate::heap_strings::Modes::one(Encoding::Binary) {
        return Ok(modes.contains(Encoding::Binary));
    }
    // A destructured field can still be proved text by the enclosing
    // collection's stores. A requirement is checked again after widening.
    if let Ok(Some(mode)) = crate::heap_strings::replacement_mode(m, subject) {
        return Ok(mode == Encoding::Binary);
    }
    let test = crate::string_encoding::is_encoding(m, subject, Encoding::Binary);
    crate::branch_facts::known(m, &test).ok_or(Step::Refine { value: test, nil_test: false })
}

fn proved_text_arguments(m: &Machine, args: &[Value]) -> Option<[Value; 4]> {
    let [source, flags, subject, offset] = args else { return None };
    if expr::types(subject) != Some(Types::BYTES) || offset.small() != Ok(0) {
        return None;
    }
    let bytes = crate::request_environment::text_bytes(m, subject)?;
    if !bytes.is_ascii() || !m.expressions.borrow().literal_bytes(source).is_some_and(|bytes| bytes.is_ascii()) {
        return None;
    }
    Some([source.clone(), flags.clone(), Value::Bytes(bytes), offset.clone()])
}

/// Return certified Ruby spans directly or project the typed Host response.
pub(crate) fn search_spans(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if name != "search_spans"
        || !matches!(receiver, Value::Class(class) if class.as_ref() == "Host::Regexp")
    {
        return Ok(None);
    }
    if *block != Value::Nil {
        return Err("regexp search_spans block".into());
    }
    let owner = m.world.owner(receiver, &m.state)?;
    let Some(contracts) = &mut m.contracts else {
        return Ok(None);
    };
    for selector in ["search_spans", "search"] {
        contracts.source_method(&mut m.world, &owner, selector)?;
    }
    verify(m, "Array", "map", false)?;
    verify(m, "Hash", "[]", false)?;
    if m.world
        .lookup(&owner, "__wit_search", true, true, false, None)?
        .is_some()
    {
        return Err("Regexp search primitive overridden".into());
    }
    if m.stack.last().and_then(|frame| frame.entry.as_deref()) == Some("Regexp#__search") {
        let [source, flags, subject, offset] = args else {
            return Err("regexp search_spans arity".into());
        };
        let canonical = m.stack.last().is_some_and(|frame| {
            m.world.snapshot["core_methods"]["Regexp#__search"].as_u64() == Some(frame.record.id)
        });
        if let Some(literal_args) = canonical.then(|| proved_text_arguments(m, args)).flatten() {
            if let Some(crate::regexp_constant_host::Answer::Search(found)) =
                crate::regexp_constant::fold_text(m, &literal_args, false)
            {
                crate::host::source_contract()?;
                let spans = crate::regexp_constant::ruby_spans(m, found);
                return returning(m, spans, destination);
            }
        }
        if let Some(step) = crate::string_encoding::validate_bytes(m, subject)? {
            return Ok(Some(step));
        }
        if let Some(step) = check_fixed_encoding(m, source, flags, subject)? { return Ok(Some(step)); }
        if canonical && crate::regexp_capture_bytes::impossible(&m.expressions.borrow(), source, flags, subject) {
            return returning(m, Value::Nil, destination);
        }
        let pattern = m.expressions.borrow().literal_bytes(source).zip(flags.small().ok());
        // These matchers return byte spans with identical capture boundaries
        // for text and binary input. Preserve the original subject in MatchData.
        if canonical && offset.small() == Ok(0) {
            if let Some(spans) = pattern.as_ref().and_then(|(p, f)| text_spans(m, p, *f, subject, args)) {
                return returning(m, spans, destination);
            }
        }
        let binary = match binary_subject(m, subject) {
            Ok(binary) => binary,
            Err(step) => return Ok(Some(step)),
        };
        if binary {
            let expression = pattern.as_ref().and_then(|(pattern, flags)| {
                (offset.small() == Ok(0))
                    .then(|| fixed_binary(pattern, *flags, subject))
                    .flatten()
            });
            let known_ascii = crate::branch_facts::ascii_content(m, subject);
            let expression = expression.or_else(|| {
                if known_ascii || offset.small() != Ok(0) {
                    return None;
                }
                let (pattern, flags) = pattern.as_ref()?;
                binary_dfa(pattern, *flags, subject)
            });
            if let Some(expression) = expression {
                let value = m.expressions.borrow_mut().intern(
                    expression, Types::ARRAY.union(Types::NIL),
                );
                return returning(m, value, destination);
            }
            if !known_ascii {
                if !pattern.as_ref().is_some_and(|(pattern, flags)| crate::regexp_ascii::anchored(pattern, *flags)) {
                    if canonical && pattern.as_ref().is_some_and(|(p, f)| byte_compatible_pattern(p, *f)) {
                        return byte_search(m, receiver, args, destination, false);
                    }
                    return Err("binary Regexp subject needs an encoding-aware matcher".into());
                }
                if let Some(step) = ascii_subject(m, subject, Value::Nil, destination)? {
                    return Ok(Some(step));
                }
            }
        } else {
            if canonical {
                if let Some(crate::regexp_constant_host::Answer::Search(found)) =
                    crate::regexp_constant::fold_text(m, args, false)
                {
                    crate::host::source_contract()?;
                    let spans = crate::regexp_constant::ruby_spans(m, found);
                    return returning(m, spans, destination);
                }
            }
        }
    }
    let mut call =
        crate::host::prepare(m, receiver, "__wit_search", args, true, block, destination)?
            .ok_or("Regexp search primitive missing")?;
    let mut captureless = false;
    let mut capture_origin = None;
    let mut capture_alphabets = None;
    if let [source, flags, subject, offset] = args {
        let constant = {
            let arena = m.expressions.borrow();
            crate::regexp_constant::evaluate(&arena, args, false).or_else(|| {
                crate::regexp_constant::prefix(&arena, source, flags, subject, offset).map(|end| {
                    end.map(crate::regexp_constant::Match::prefix)
                })
            })
        };
        let constant = constant.map(|found| found.map(crate::regexp_constant::Match::spans))
            .or_else(|| match crate::regexp_constant::host(m, args, false) {
                Some(crate::regexp_constant_host::Answer::Search(found)) => Some(found),
                _ => None,
            });
        if let Some(constant) = constant {
            crate::regexp_constant::materialize(m, &mut call, constant);
            return Ok(Some(Step::Host(call)));
        }
        let arena = m.expressions.borrow();
        if crate::regexp_absence::proved(&arena, source, flags, subject, offset) {
            // Keep the call and its error edge. An unexpected match is an
            // invalid Host reply to this source-proved request.
            call.expected_wire = Some(vec![0]);
            call.result = Value::Nil;
            return Ok(Some(Step::Host(call)));
        }
        if let Some((bytes, flags)) = arena.literal_bytes(source).zip(flags.small().ok()) {
            let finite = crate::regexp_finite::parse(&bytes, flags);
            let shape = crate::regexp_metadata::parse(&bytes, flags);
            captureless = captureless_pattern(&bytes, flags, finite.is_some(), shape.as_ref());
            if let Some(shape) = shape.filter(|_| !captureless) {
                if !shape.alphabets.is_empty() {
                    capture_alphabets = Some(Rc::new((subject.clone(), shape.alphabets)));
                }
                if crate::branch_facts::ascii_content(m, subject) {
                    capture_origin = shape.capture_bodies
                        .and_then(|bodies| crate::regexp_capture_bytes::groups(&bytes, flags, bodies))
                        .map(|groups| Rc::new((subject.clone(), groups)));
                }
            }
            let body = bytes.strip_prefix(br"\A").unwrap_or(&bytes);
            let body = body
                .strip_suffix(br"\Z")
                .or_else(|| body.strip_suffix(br"\z"))
                .unwrap_or(body);
            if flags == 0
                && offset.small() == Ok(0)
                && bytes.starts_with(br"\A")
                && (bytes.ends_with(br"\Z") || bytes.ends_with(br"\z"))
                && !body
                    .iter()
                    .any(|byte| matches!(byte, b'\\' | b'[' | b'^' | b'$'))
            {
                if let Some(pattern) = finite {
                    drop(arena);
                    let spans = m.expressions.borrow_mut().intern(
                        Expr::FiniteMatch {
                            value: subject.clone(),
                            table: Value::Bytes(pattern.table().into()),
                            start: pattern.start,
                            end: pattern.end,
                            spans: true,
                        },
                        Types::ARRAY.union(Types::NIL),
                    );
                    call.expected_span = Some(spans.clone());
                    call.result = spans;
                    return Ok(Some(Step::Host(call)));
                }
            }
        }
    }
    if captureless {
        call.expected_list_length = Some(1);
    }
    call.result = m.expressions.borrow_mut().fresh(
        Expr::SpanPairs {
            value: call.result,
            captureless,
            capture_origin,
            capture_alphabets,
        },
        Types::ARRAY.union(Types::NIL),
    );
    Ok(Some(Step::Host(call)))
}

fn returning(m: &mut Machine, value: Value, destination: usize) -> Result<Option<Step>, Failure> {
    m.reload()?;
    let caller = m.stack.last_mut().ok_or("regexp continuation")?;
    caller.registers[destination] = value;
    caller.pc += 1;
    Ok(Some(Step::Continue))
}

const SUBSTITUTION_BACKREF: &str = "pending substitution match";

pub(crate) enum BackrefRead {
    Ready(Value),
    Refine { value: Value, nil_test: bool },
}

pub(crate) fn read_backref(m: &mut Machine, home: &Value) -> Result<BackrefRead, Failure> {
    let value = crate::loop_backref::read(&m.state, home)?;
    let Value::Record(tag, fields) = &value else {
        return Ok(BackrefRead::Ready(value));
    };
    if tag.as_ref() == SUBSTITUTION_BACKREF {
        let [test, data] = fields.as_slice() else { return Err("invalid pending substitution match".into()); };
        let Some(matched) = m.resolve(test).truth_known() else {
            return Ok(BackrefRead::Refine { value: test.clone(), nil_test: false });
        };
        let result = if matched { data.clone() } else { Value::Nil };
        m.state = m.state.write(home, "backref", result.clone())?;
        return Ok(BackrefRead::Ready(result));
    }
    if tag.as_ref() == BACKREF {
        return Err("backref requires materialized MatchData".into());
    }
    if tag.as_ref() != crate::regexp_split::PENDING {
        return Ok(BackrefRead::Ready(value));
    }
    let [pattern, subject, spans] = fields.as_slice() else {
        return Err("Regexp split match shape changed".into());
    };
    let spans = m.resolve(spans);
    let Some(absent) = spans.nil_known() else {
        return Ok(BackrefRead::Refine { value: spans, nil_test: true });
    };
    let result = if absent {
        Value::Nil
    } else {
        let fields = [
            ("@regexp".into(), pattern.clone()),
            ("@string".into(), subject.clone()),
            ("@spans".into(), spans),
        ].into_iter().collect();
        let (result, state) = m.state.allocate("MatchData", "Instance", fields, vec![]);
        m.state = state;
        result
    };
    m.state = m.state.write(home, "backref", result.clone())?;
    Ok(BackrefRead::Ready(result))
}

pub(crate) fn substitution_loop(m: &Machine) -> bool {
    let [.., _, outer, inner] = m.stack.as_slice() else { return false };
    [("String#gsub", outer), ("String#__string_sub", inner)].into_iter().all(|(name, frame)|
        frame.entry.as_deref() == Some(name)
            && m.world.snapshot["core_methods"][name].as_u64() == Some(frame.record.id))
}

pub(crate) fn backref(
    m: &mut Machine,
    owner: &str,
    name: &str,
    args: &[Value],
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    // The core substitution loop mirrors the last MatchData to its
    // caller. If we cannot retain that object, invalidate the caller's
    // match before each yield and on completion, including a miss.
    if implicit && name == "__chiburu_backref_substitution_set" && owner == "String"
        && args.len() == 1 && substitution_loop(m)
    {
        verify(m, owner, name, true)?;
        verify(m, owner, "__chiburu_backref_set", true)?;
        let caller = &m.stack[m.stack.len() - 3];
        let home = m.state.object(&caller.frame)?.ivars.get("backref_owner")
            .ok_or("missing substitution owner")?.clone();
        m.state = m.state.write(&home, "backref", crate::loop_backref::unknown())?;
        return returning(m, Value::Nil, destination);
    }
    if !implicit || !matches!(name, "__chiburu_backref_set" | "__chiburu_backref_get") {
        return Ok(None);
    }
    verify(m, owner, name, true)?;
    let active = m
        .stack
        .get(m.stack.len().saturating_sub(2))
        .ok_or("backref frame missing")?;
    let home = m
        .state
        .object(&active.frame)?
        .ivars
        .get("backref_owner")
        .cloned()
        .ok_or("backref lexical home")?;
    if name.ends_with("_get") {
        if !args.is_empty() {
            return Err("backref get arity".into());
        }
        return match read_backref(m, &home)? {
            BackrefRead::Ready(value) => returning(m, value, destination),
            BackrefRead::Refine { value, nil_test } => Ok(Some(Step::Refine { value, nil_test })),
        };
    }
    let [value] = args else {
        return Err("backref set arity".into());
    };
    if *value != Value::Nil {
        let class = m.world.owner(value, &m.state)?;
        if !m
            .world
            .ancestors(&class)?
            .iter()
            .any(|name| name == "MatchData")
        {
            return Err(Failure::Ruby(Value::error("TypeError")));
        }
    }
    m.state = m.state.write(&home, "backref", value.clone())?;
    returning(m, value.clone(), destination)
}

pub(crate) fn empty_prefix(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
) -> Result<Option<Value>, Failure> {
    if name != "[]"
        || expr::types(receiver) != Some(Types::BYTES)
        || args != [Value::int(0), Value::int(0)]
    {
        return Ok(None);
    }
    verify(m, "String", name, implicit)?;
    let encoding = m.expressions.borrow().encoding(receiver);
    if let Some(mode) = encoding {
        let mut arena = m.expressions.borrow_mut();
        let value = arena.fresh_copy(Value::text(""));
        return Ok(Some(if mode == Encoding::Utf8 {
            value
        } else {
            arena.encoded(value, mode, Types::BYTES)
        }));
    }
    Ok(Some(m.expressions.borrow_mut().apply(
        crate::expr::PureOp::Slice,
        vec![receiver.clone(), Value::int(0), Value::int(0)],
        Types::BYTES,
    )))
}

fn literal_pattern(bytes: &[u8]) -> bool {
    !bytes.is_empty() && bytes.is_ascii() && !bytes.iter().any(|b| b"\\.^$|?*+()[]{}".contains(b))
}

pub fn literal(
    m: &mut Machine,
    name: &str,
    args: &[Value],
    block: &Value,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some((source, bytes, flags)) = crate::queries::regexp_site(m, name, args, block)? else {
        return Ok(None);
    };
    crate::dynamic::verify(m, "String", "dup", false)?;
    crate::dynamic::verify(m, "String", "initialize_dup", true)?;
    crate::dynamic::verify(m, "String", "initialize_copy", true)?;
    let metadata = known_metadata(m, bytes, flags)
        .ok_or("regexp literal needs capture metadata analysis")?;
    let copied_source = if metadata.fixed && metadata.encoding == "ASCII-8BIT" {
        m.expressions.borrow_mut().encoded(source.clone(), Encoding::Binary, Types::BYTES)
    } else {
        m.expressions.borrow_mut().fresh_copy(source.clone())
    };
    m.state.frozen_bytes.insert(copied_source.clone());
    let fields = [
        ("@source".into(), copied_source),
        ("@options".into(), Value::int(flags)),
    ]
    .into_iter()
    .collect();
    let (value, state) = m.state.allocate("Regexp", "Instance", fields, vec![]);
    m.state = state.freeze(&value)?;
    finish_metadata(m, source, flags, metadata.check, value, destination)
}

struct KnownMetadata {
    options: i64,
    encoding: String,
    fixed: bool,
    names: Vec<Vec<u8>>,
    groups: indexmap::IndexMap<Vec<u8>, Vec<i64>>,
    alphabets: std::collections::BTreeMap<i64, crate::constant_names::Alphabet>,
    check: Option<Vec<u8>>,
}

fn known_metadata(m: &Machine, raw: Vec<u8>, flags: i64) -> Option<KnownMetadata> {
    if crate::regexp_cursor_pattern::binary_literal(&raw, flags) {
        return Some(KnownMetadata {
            options: flags | 16, encoding: "ASCII-8BIT".into(), fixed: true,
            names: Vec::new(), groups: Default::default(), alphabets: Default::default(), check: None,
        });
    }
    let native = crate::regexp_metadata::parse(&raw, flags);
    if let Some(engine) = m.world.literal_regexp.borrow_mut().metadata(raw, flags) {
        let groups = engine.captures.into_iter()
            .map(|(name, indices)| (name.into_bytes(), indices))
            .collect();
        // Local syntax analysis can refine byte alphabets when its capture
        // indices agree with the bundled engine's table.
        let alphabets = native.filter(|shape| shape.groups == groups)
            .map(|shape| shape.alphabets).unwrap_or_default();
        return Some(KnownMetadata {
            options: engine.options,
            encoding: engine.encoding,
            fixed: engine.fixed,
            names: engine.names.into_iter().map(String::into_bytes).collect(),
            groups,
            alphabets,
            check: None,
        });
    }
    // Offline compilation may still speculate on a local analysis. Its
    // result is usable only after the actual Host reply has been checked.
    let native = native?;
    Some(KnownMetadata {
        options: native.options,
        encoding: native.encoding.to_owned(),
        fixed: native.options & 16 != 0,
        names: native.groups.keys().cloned().collect(),
        groups: native.groups,
        alphabets: native.alphabets,
        check: Some(native.wire),
    })
}

pub(crate) fn scanner_group(m: &Machine, raw: Vec<u8>, flags: i64, name: &[u8]) -> Option<i64> {
    let metadata = known_metadata(m, raw, flags)?;
    if metadata.check.is_some() { return None; }
    let [group] = metadata.groups.get(name)?.as_slice() else { return None; };
    Some(*group)
}

fn verify_metadata(m: &mut Machine) -> Result<(), Failure> {
    crate::host::source_contract()?;
    if m.world
        .decode(&m.world.classes["Object"]["constants"]["Regexp"])?
        != Value::Class("Regexp".into())
    {
        return Err("Regexp constant rebound".into());
    }
    if m.world
        .decode(&m.world.classes["Object"]["constants"]["Host"])?
        != Value::Class("Host".into())
        || m.world
            .decode(&m.world.classes["Host"]["constants"]["Regexp"])?
            != Value::Class("Host::Regexp".into())
    {
        return Err("Regexp Host class rebound".into());
    }
    if let Some(contracts) = &mut m.contracts {
        contracts.source_method(&mut m.world, "SingletonClass:Host::Regexp", "metadata")?;
    }
    if m.world
        .lookup(
            "SingletonClass:Host::Regexp",
            "__wit_metadata",
            true,
            true,
            false,
            None,
        )?
        .is_some()
    {
        return Err("Regexp metadata primitive overridden".into());
    }
    Ok(())
}

fn checked_metadata(
    m: &mut Machine,
    source: &Value,
    flags: i64,
    wire: Option<Vec<u8>>,
    destination: usize,
) -> Result<crate::host::Invocation, Failure> {
    let mut invocation = crate::host::prepare(
        m,
        &Value::Class("Host::Regexp".into()),
        "__wit_metadata",
        &[source.clone(), Value::int(flags)],
        true,
        &Value::Nil,
        destination,
    )?
    .ok_or("Regexp metadata primitive missing")?;
    invocation.expected_wire = wire;
    Ok(invocation)
}

fn finish_metadata(
    m: &mut Machine,
    source: &Value,
    flags: i64,
    check: Option<Vec<u8>>,
    result: Value,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    verify_metadata(m)?;
    let Some(wire) = check else {
        return returning(m, result, destination);
    };
    let mut call = checked_metadata(m, source, flags, Some(wire), destination)?;
    call.result = result;
    Ok(Some(Step::Host(call)))
}

fn capture_metadata(
    m: &mut Machine,
    receiver: &Value,
    implicit: bool,
) -> Result<Option<(Value, i64, KnownMetadata)>, Failure> {
    if m.world.owner(receiver, &m.state)? != "Regexp" {
        return Ok(None);
    }
    let (source, flags) = match receiver {
        Value::Local(_) => {
            let object = m.state.object(receiver)?;
            (
                object.ivars.get("@source").cloned(),
                object.ivars.get("@options").cloned(),
            )
        }
        Value::Saved(id) if !m.state.world_ivars.contains_key(receiver) => {
            let object = &m.world.objects[id];
            (
                Some(m.world.decode(&object["ivars"]["@source"])?),
                Some(m.world.decode(&object["ivars"]["@options"])?),
            )
        }
        _ => return Ok(None),
    };
    let (Some(source), Some(flags)) = (source, flags) else {
        return Ok(None);
    };
    let source = m.materialize(&source)?;
    let Some(raw) = m.expressions.borrow().literal_bytes(&source) else {
        return Ok(None);
    };
    let flags = flags.small()?;
    let Some(shape) = known_metadata(m, raw, flags) else {
        return Ok(None);
    };
    verify(m, "Regexp", "named_captures", implicit)?;
    verify(m, "Regexp", "__host_metadata", true)?;
    verify(m, "Array", "each", false)?;
    verify(m, "Hash", "[]=", false)?;
    if let Some(contracts) = &mut m.contracts {
        contracts.source_method(
            &mut m.world,
            "SingletonClass:Host::Regexp",
            "metadata_tuple",
        )?;
    }
    Ok(Some((source, flags, shape)))
}

// These two sealed core consumers only inspect the three syntax bits.
// The host may infer FIXEDENCODING, but cannot change i/m/x. Keep the
// actual metadata query for Ruby callers observing the complete word.
pub(crate) fn syntax_options(m: &mut Machine, receiver: &Value, implicit: bool, destination: usize)
    -> Result<Option<Step>, Failure>
{
    let Some(frame) = m.stack.last() else { return Ok(None) };
    let methods = &m.world.snapshot["core_methods"];
    let scoped = methods["Regexp#to_s"].as_u64() == Some(frame.record.id);
    let union = methods["SingletonClass:Regexp#union"].as_u64().and_then(|rid| m.records.get(&rid))
        .is_some_and(|r| r.children.contains(&frame.record.id));
    if !(scoped || union) || !matches!(receiver, Value::Local(_) | Value::Saved(_))
        || m.world.request_constants_changed || m.world.request_dispatch_changed
    { return Ok(None); }
    let flags = m.read_ivar(receiver, "@options")?;
    if expr::types(&flags) != Some(Types::INT) { return Ok(None); }
    verify(m, "Regexp", "options", implicit)?;
    verify(m, "Regexp", "__host_metadata", true)?;
    verify_metadata(m)?;
    crate::arrays::returning(m, flags, destination)
}

pub(crate) fn metadata_tuple(
    m: &mut Machine,
    args: &[Value],
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let [source, flags] = args else {
        return Ok(None);
    };
    let Ok(flags) = flags.small() else {
        return Ok(None);
    };
    let raw = m.expressions.borrow().literal_bytes(source);
    let shape = match raw {
        Some(raw) => {
            let Some(shape) = known_metadata(m, raw, flags) else { return Ok(None) };
            Some(shape)
        }
        None => {
            // Regexp.new discards the return from initialize. Only the
            // canonical constructor may elide the Ruby capture table.
            let [.., init, read] = m.stack.as_slice() else { return Ok(None) };
            let methods = &m.world.snapshot["core_methods"];
            if methods["Regexp#initialize"].as_u64() != Some(init.record.id)
                || methods["Regexp#__host_metadata"].as_u64() != Some(read.record.id)
                || !matches!(init.return_to, crate::machine::ReturnTo::Constructor(_))
                || expr::types(source) != Some(Types::BYTES)
            {
                return Ok(None);
            }
            None
        }
    };
    let Some(contracts) = &mut m.contracts else { return Ok(None) };
    contracts.source_method(&mut m.world, "SingletonClass:Host::Regexp", "metadata_tuple")?;
    for (owner, selector) in [("Array", "each"), ("Hash", "[]"), ("Hash", "[]=")] {
        verify(m, owner, selector, false)?;
    }
    let Some(shape) = shape else {
        // Syntax and flag errors still occur at construction, even if the
        // program never matches against this pattern.
        verify_metadata(m)?;
        let mut call = checked_metadata(m, source, flags, None, destination)?;
        call.result = Value::Nil;
        return Ok(Some(Step::Host(call)));
    };
    let (names, state) = m.state.allocate(
        "Array",
        "Array",
        Default::default(),
        shape.names.into_iter().map(|name| Value::Bytes(name.into())).collect(),
    );
    m.state = state;
    let captures = capture_table(m, shape.groups)?;
    let (tuple, state) = m.state.allocate(
        "Array",
        "Array",
        Default::default(),
        vec![
            Value::int(shape.options),
            Value::text(&shape.encoding),
            Value::Bool(shape.fixed),
            names,
            captures,
        ],
    );
    m.state = state;
    finish_metadata(m, source, flags, shape.check, tuple, destination)
}

pub(crate) fn named_captures(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if name != "named_captures"
        || !args.is_empty()
        || *block != Value::Nil
        || m.world.owner(receiver, &m.state)? != "Regexp"
    {
        return Ok(None);
    }
    let Some((source, flags, shape)) = capture_metadata(m, receiver, implicit)? else {
        return Ok(None);
    };
    let result = capture_table(m, shape.groups)?;
    finish_metadata(m, &source, flags, shape.check, result, destination)
}

fn capture_table(
    m: &mut Machine,
    groups: indexmap::IndexMap<Vec<u8>, Vec<i64>>,
) -> Result<Value, Failure> {
    let (captures, mut state) = m.state.allocate("Hash", "Hash", Default::default(), vec![]);
    let mut pairs = Vec::with_capacity(groups.len());
    for (name, indices) in groups {
        let (values, next) = state.allocate(
            "Array",
            "Array",
            Default::default(),
            indices.into_iter().map(Value::int).collect(),
        );
        state = next;
        pairs.push((Value::Bytes(name.into()), values));
    }
    m.state = state.update(&captures, |object| object.pairs = pairs)?;
    Ok(captures)
}

/// Return a nullable capture expression, using the bundled engine's capture table.
pub(crate) fn match_capture(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if !matches!((name, args), ("[]" | "__group", [_])
        | ("captures" | "pre_match" | "post_match" | "__pre_match" | "__post_match" | "__last_group", []))
        || *block != Value::Nil
        || m.world.owner(receiver, &m.state)? != "MatchData"
        || !matches!(receiver, Value::Local(_))
    {
        return Ok(None);
    }
    let instance = m.state.object(receiver)?;
    let (Some(subject), Some(spans)) =
        (instance.ivars.get("@string"), instance.ivars.get("@spans"))
    else {
        return Ok(None);
    };
    let subject = m.resolve(subject);
    let spans = m.resolve(spans);
    if expr::types(&subject) != Some(Types::BYTES) {
        return Ok(None);
    }
    if args.is_empty() && name != "captures" {
        if !m.expressions.borrow().is_span_list(&spans) { return Ok(None); }
        verify(m, "MatchData", name, implicit)?;
        verify(m, "Array", "[]", false)?;
        verify(m, "String", "byteslice", false)?;
        let (op, types) = match name {
            "pre_match" | "__pre_match" => (PureOp::MatchPrefix, Types::BYTES),
            "post_match" | "__post_match" => {
                verify(m, "String", "bytesize", false)?;
                verify(m, "Integer", "-", false)?;
                (PureOp::MatchSuffix, Types::BYTES)
            }
            "__last_group" => {
                verify(m, "MatchData", "__group", true)?;
                verify(m, "Array", "size", false)?;
                verify(m, "Integer", "-", false)?;
                verify(m, "Integer", ">", false)?;
                (PureOp::MatchLastGroup, Types::OPTIONAL_BYTES)
            }
            _ => return Ok(None),
        };
        let value = m.expressions.borrow_mut().apply(op, vec![subject, spans], types);
        return returning(m, value, destination);
    }
    let local = if m.expressions.borrow().is_span_list(&spans) {
        None
    } else if let Ok(array) = m.state.object(&spans) {
        if name == "captures" || array.kind != "Array" || array.data.len() > 4096 {
            return Ok(None);
        }
        let Some(pairs) = array.data.iter().map(|pair| {
            if *pair == Value::Nil {
                return Some(None);
            }
            let array = m.state.object(pair).ok()?;
            let [start, end] = array.data.as_slice() else {
                return None;
            };
            let (start, end) = (start.small().ok()?, end.small().ok()?);
            (array.kind == "Array" && start >= 0 && end >= start)
                .then_some(Some((start, end)))
        }).collect::<Option<Vec<_>>>() else {
            return Ok(None);
        };
        Some(pairs)
    } else {
        return Ok(None);
    };
    if name == "captures" {
        for (owner, selector, implicit) in [
            ("MatchData", name, implicit),
            ("MatchData", "size", true),
            ("MatchData", "[]", false),
            ("Array", "size", false),
            ("Array", "[]", false),
            ("Array", "<<", false),
            ("String", "byteslice", false),
            ("Integer", "<", false),
            ("Integer", "+", false),
            ("Integer", "-", false),
        ] {
            verify(m, owner, selector, implicit)?;
        }
        if let Value::Dynamic { id, .. } = &spans {
            let captureless = matches!(
                &m.expressions.borrow().nodes[id.0 as usize],
                Expr::SpanPairs {
                    captureless: true,
                    ..
                } | Expr::DotStarSpans { .. } | Expr::FiniteMatch { spans: true, .. }
                    | Expr::DfaSpans { .. }
            );
            if captureless {
                let (value, state) = m
                    .state
                    .allocate("Array", "Array", Default::default(), vec![]);
                m.state = state;
                return returning(m, value, destination);
            }
        }
        // An optional unmatched group occupies a nil slot. The capture
        // list is therefore nonempty even if *every* group was omitted.
        let regexp = m.state.object(receiver)?.ivars.get("@regexp").cloned();
        let has_captures = match regexp {
            Some(pattern) => substitution_regexp(m, &pattern)?
                .is_some_and(|(bytes, flags)| crate::regexp_metadata::has_captures(&bytes, flags)),
            None => false,
        };
        let value = m.expressions.borrow_mut().fresh(Expr::CaptureList { subject, spans }, Types::ARRAY);
        if has_captures {
            let test = m.expressions.borrow_mut().apply(PureOp::Empty, vec![value.clone()], Types::BOOL);
            m.state.assume(test, false);
        }
        return returning(m, value, destination);
    }
    let index = &args[0];
    let regexp = instance.ivars.get("@regexp").cloned();
    let (indices, metadata, alphabet) = if let Ok(index) = index.small() {
        let arena = m.expressions.borrow();
        let alphabet = match &spans {
            Value::Dynamic { id, .. } => match &arena.nodes[id.0 as usize] {
                Expr::SpanPairs { capture_alphabets: Some(captured), .. } => {
                    let (original, alphabets) = captured.as_ref();
                    (crate::regexp_capture_bytes::origin(&arena, &subject)
                        == crate::regexp_capture_bytes::origin(&arena, original))
                        .then(|| alphabets.get(&index)).flatten().cloned()
                }
                _ => None,
            },
            _ => None,
        };
        (vec![index], None, alphabet)
    } else if matches!(index, Value::Integer(_)) {
        return Ok(None);
    } else if let ("[]", Some(regexp)) = (name, regexp) {
        let key = match index {
            Value::Symbol(key) => Some(key.as_bytes().to_vec()),
            _ => m.expressions.borrow().literal_bytes(index),
        };
        let Some(key) = key else { return Ok(None) };
        let Some((source, flags, mut shape)) = capture_metadata(m, &regexp, false)? else {
            return Ok(None);
        };
        let Some(mut indices) = shape.groups.shift_remove(&key) else {
            return Ok(None);
        };
        indices.reverse();
        let alphabet = if let [group] = indices.as_slice() {
            shape.alphabets.remove(group)
        } else {
            None
        };
        (indices, Some((source, flags, shape.check)), alphabet)
    } else {
        return Ok(None);
    };
    for (owner, selector, implicit) in [
        ("MatchData", name, implicit),
        ("String", "byteslice", false),
        ("Array", "[]", false),
        ("Array", "size", false),
        ("Integer", "+", false),
        ("Integer", "-", false),
        ("Integer", "<", false),
        ("Integer", ">=", false),
    ] {
        verify(m, owner, selector, implicit)?;
    }
    if metadata.is_some() {
        verify(m, "MatchData", "__group", true)?;
        verify(m, "Array", "length", false)?;
        verify(m, "Hash", "[]", false)?;
        verify(m, "String", "hash", false)?;
        verify(m, "String", "eql?", false)?;
    }
    let result = if let Some(pairs) = local {
        let size = pairs.len() as i64;
        let pair = indices.iter().find_map(|&index| {
            if index < 0 && name == "[]" && index <= -size {
                return None;
            }
            let index = if index < 0 { size + index } else { index };
            pairs.get(usize::try_from(index).ok()?).copied().flatten()
        });
        if let Some((start, end)) = pair {
            m.expressions.borrow_mut().apply(
                PureOp::Slice,
                vec![subject, Value::int(start), Value::int(end - start)],
                Types::OPTIONAL_BYTES,
            )
        } else {
            Value::Nil
        }
    } else {
        // A non-nil span list came from a successful search. Group zero
        // always participates, even for a zero-width match. Numbered
        // subgroups can still be absent and local arrays were handled above.
        let whole_match = indices.as_slice() == [0] && expr::types(&spans) == Some(Types::ARRAY);
        // The prefix capture scanner emits both spans on a successful
        // match. Keep that proof after the caller has ruled out a miss.
        let mandatory_prefix = matches!(&spans, Value::Dynamic { id, types: Types::ARRAY }
            if matches!(m.expressions.borrow().nodes[id.0 as usize],
                Expr::PrefixCaptureSpans { .. } | Expr::AffixCaptureSpans { .. }))
            && indices.iter().any(|index| matches!(*index, -1..=1) || *index == -2 && name == "__group");
        m.expressions.borrow_mut().fresh(
            Expr::MatchCapture {
                subject,
                spans,
                indices,
                allow_whole_negative: name == "__group",
                alphabet: alphabet.map(Into::into),
            },
            if whole_match || mandatory_prefix { Types::BYTES } else { Types::OPTIONAL_BYTES },
        )
    };
    if let Some((source, flags, check)) = metadata {
        return finish_metadata(m, &source, flags, check, result, destination);
    }
    returning(m, result, destination)
}

#[derive(Clone, Debug)]
enum SubstitutionOutput {
    Block(Value),
    Aggregate(Value),
    Text { result: Value, spans: Value, removed: bool },
}

#[derive(Clone, Debug)]
pub(crate) struct HostSubstitution {
    pub(crate) test: Value,
    receiver: Value,
    regexp: Value,
    bang: bool,
    output: SubstitutionOutput,
    encoding: Encoding,
    first_match: bool,
}

impl HostSubstitution {
    fn writes_shared_text(&self, m: &Machine) -> bool {
        self.bang && matches!(self.output, SubstitutionOutput::Text { .. })
            && shared_receiver(m, &self.receiver)
    }

    pub(crate) fn defer_match(&self, m: &Machine, dest: usize) -> bool {
        (match &self.output {
            SubstitutionOutput::Block(_) => false,
            SubstitutionOutput::Aggregate(value) => matches!(value, Value::Record(tag, _) if tag.as_ref() == "substitution"),
            SubstitutionOutput::Text { removed, .. } => !removed,
        })
            && (!self.bang || ignores_result(m, dest) && !self.writes_shared_text(m))
    }

    pub(crate) fn from_slots(
        m: &Machine, receiver: &Value, regexp: &Value, bang: bool, aggregate: Value, encoding: Encoding,
    ) -> Self {
        let (_, test) = substitution_start(m, &aggregate);
        Self {
            test, receiver: receiver.clone(), regexp: regexp.clone(), bang, output: SubstitutionOutput::Aggregate(aggregate), encoding,
            first_match: false,
        }
    }

    pub(crate) fn capture_error(&self, m: &mut Machine, error: &mut Value) -> Result<(), Failure> {
        if self.first_match && !matches!(self.output, SubstitutionOutput::Text { removed: true, .. }) {
            capture_substitution_error(m, error, self.bang, false)
        } else {
            crate::backtrace_values::capture(m, error)
        }
    }

    pub(crate) fn resume(&self, m: &mut Machine, destination: usize)
        -> Result<Vec<crate::runtime_hashes::Action>, Failure>
    {
        let mut actions = Vec::new();
        let aggregate = match &self.output {
            SubstitutionOutput::Block(block) => {
                let spans = m.resolve(&self.test);
                let frame = &m.stack.last().ok_or("substitution frame")?.frame;
                let home = m.state.object(frame)?.ivars.get("backref_owner")
                    .cloned().ok_or("substitution lexical owner")?;
                if spans.nil_known() == Some(true) {
                    m.state = m.state.write(&home, "backref", Value::Nil)?;
                    let value = if self.bang { Value::Nil } else {
                        m.expressions.borrow_mut().fresh_copy(self.receiver.clone())
                    };
                    crate::arrays::returning_with_action(m, value, destination, None)?;
                } else {
                    // A block can inspect the subject through another alias.
                    // Save the bytes for captures now, but do not publish the
                    // edit until the block returns normally.
                    let (subject, target) = if self.bang && shared_receiver(m, &self.receiver) {
                        if !crate::value_join::stored_string(&m.expressions.borrow(), &self.receiver) {
                            return Err("substitution needs a stable String reference".into());
                        }
                        let original = m.expressions.borrow_mut().fresh_copy(self.receiver.clone());
                        let (saved, snapshot) = crate::predicate_values::snapshot(m, original)?;
                        actions.push(snapshot);
                        (saved, Some(self.receiver.clone()))
                    } else { (self.receiver.clone(), None) };
                    let backref = crate::regexp_split::pending(m, &self.regexp, &subject, spans.clone());
                    m.state = m.state.write(&home, "backref", backref)?;
                    let BackrefRead::Ready(data) = read_backref(m, &home)? else {
                        return Err("unresolved substitution match".into());
                    };
                    let Value::Block { rid, receiver, incoming, .. } = block else {
                        return Err("substitution needs a lexical block".into());
                    };
                    // Capture zero is present on every successful search, even
                    // for an empty match. The block owns its mutable copy.
                    let argument = m.expressions.borrow_mut().fresh(Expr::MatchCapture {
                        subject: subject.clone(), spans: spans.clone(), indices: vec![0],
                        allow_whole_negative: false, alphabet: None,
                    }, Types::BYTES);
                    m.flush()?;
                    m.enter_with(crate::machine::Call {
                        rid: *rid, receiver: receiver.as_ref().clone(), args: vec![argument],
                        closure: block.clone(), block: incoming.as_ref().clone(), entry: None,
                        keywords: vec![], destination,
                    }, crate::machine::ReturnTo::RegexpSubstitution(Box::new(BlockSubstitution {
                        block: block.clone(), subject, target, spans, home, data, bang: self.bang,
                        encoding: self.encoding, invalidated: false,
                    })))?;
                }
                return Ok(actions);
            }
            SubstitutionOutput::Aggregate(value) => value.clone(),
            SubstitutionOutput::Text { result, spans, removed } => {
                let discard = self.bang && ignores_result(m, destination);
                let missed = m.resolve(&self.test).nil_known() == Some(true);
                let shared = !missed && self.writes_shared_text(m);
                // MatchData offsets refer to the input. Preserve its bytes
                // before changing the header visible through every alias.
                let subject = if shared {
                    let original = m.expressions.borrow_mut().fresh_copy(self.receiver.clone());
                    let (saved, snapshot) = crate::predicate_values::snapshot(m, original)?;
                    actions.push(snapshot);
                    saved
                } else { self.receiver.clone() };
                let frame = &m.stack.last().ok_or("substitution frame")?.frame;
                let home = m.state.object(frame)?.ivars.get("backref_owner")
                    .cloned().ok_or("substitution lexical owner")?;
                let backref = if missed { Value::Nil } else {
                    crate::regexp_split::pending(m, &self.regexp, &subject, spans.clone())
                };
                m.state = m.state.write(&home, "backref", backref)?;
                let value = if self.bang && missed { Value::Nil } else if shared {
                    actions.push(crate::string_replace::write_shared_contents(m, &self.receiver, result)?);
                    self.receiver.clone()
                } else {
                    let text = m.expressions.borrow_mut().fresh_copy(result.clone());
                    if self.bang { m.replace_string_alias(&self.receiver, text.clone())?; }
                    text
                };
                m.reload()?;
                let frame = m.stack.last_mut().ok_or("substitution continuation")?;
                frame.registers[destination] = if discard { Value::Nil } else if *removed && !missed {
                    // slice! returns its own string from the pre-edit subject,
                    // including an empty string on a zero-width match.
                    m.expressions.borrow_mut().fresh(Expr::MatchCapture {
                        subject, spans: spans.clone(), indices: vec![0],
                        allow_whole_negative: false, alphabet: None,
                    }, Types::BYTES)
                } else { value };
                frame.pc += 1;
                return Ok(actions);
            }
        };
        match finish_substitution_result(
            m,
            &self.receiver,
            &self.regexp,
            self.bang,
            aggregate,
            Some(self.encoding),
            destination,
        )? {
            Some(Step::Continue) => Ok(actions),
            _ => Err("substitution continuation needs a match decision".into()),
        }
    }
}

fn capture_substitution_error(
    m: &mut Machine,
    error: &mut Value,
    bang: bool,
    frozen: bool,
) -> Result<(), Failure> {
    crate::backtrace_values::capture_with_prefix(m, error, |m| {
        let method = if bang { "String#sub!" } else { "String#sub" };
        let sites = if frozen {
            &[(method, "__string_mutable")][..]
        } else {
            &[
                ("Regexp#__search", "search_spans"),
                ("Regexp#match", "__search"),
                ("String#__string_sub", "match"),
                (method, "__string_sub"),
            ][..]
        };
        sites
            .iter()
            .map(|&(entry, selector)| {
                let rid = m.world.snapshot["core_methods"][entry]
                    .as_u64()
                    .ok_or("substitution backtrace method missing")?;
                let record = &m.records[&rid];
                let mut calls = record.instructions.iter().filter(|ins| {
                    matches!(
                        ins.op,
                        Opcode::Send | Opcode::SendSelf | Opcode::SendSelfZero | Opcode::SendZero
                    ) && ins
                        .args
                        .get(1)
                        .and_then(|i| record.symbols.get(*i as usize))
                        .is_some_and(|symbol| symbol == selector)
                });
                let pc = calls
                    .next()
                    .filter(|_| calls.next().is_none())
                    .ok_or("substitution backtrace call site")?
                    .pc;
                crate::backtrace_values::frame_text(m, rid, pc, Some(entry))
            })
            .collect()
    })
}

/// Use the finite byte matcher for a single replacement. UTF-8 searches
/// still call the Host and validate the reported byte span before substituting.
pub(crate) fn substitute_first(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let [regexp, replacement] = args else {
        return Ok(None);
    };
    if !matches!(name, "sub" | "sub!")
        || *block != Value::Nil
        || expr::types(receiver) != Some(Types::BYTES)
        || !matches!(regexp, Value::Local(_) | Value::Saved(_))
        || m.world.owner(regexp, &m.state)? != "Regexp"
    {
        return Ok(None);
    }
    let source = m.read_ivar(regexp, "@source")?;
    let source = m.materialize(&source)?;
    let flags = m.read_ivar(regexp, "@options")?.small()?;
    let arena = m.expressions.borrow();
    let valid = arena.known_valid(receiver);
    let Some(replacement) = arena
        .literal_bytes(replacement)
        .filter(|bytes| bytes.is_ascii() && !bytes.contains(&b'\\'))
    else {
        return Ok(None);
    };
    let Some(raw) = arena.literal_bytes(&source) else {
        return Ok(None);
    };
    let Some(pattern) = crate::regexp_finite::parse(&raw, flags) else {
        return Ok(None);
    };
    if pattern.start == 0 {
        return Ok(None);
    }
    drop(arena);
    let mut encoding = Encoding::Utf8;
    for mode in [Encoding::Binary, Encoding::Ascii] {
        let test = crate::string_encoding::is_encoding(m, receiver, mode);
        match m.resolve(&test).truth_known() {
            Some(true) => {
                encoding = mode;
                break;
            }
            Some(false) => {}
            None => {
                return Ok(Some(Step::Refine {
                    value: test,
                    nil_test: false,
                }))
            }
        }
    }
    if encoding != Encoding::Binary && flags & 1 != 0 {
        return Ok(None);
    }

    verify(m, "String", name, implicit)?;
    for (owner, selectors) in [
        (
            "String",
            &[
                "__string_sub",
                "__core_block_given",
                "__core_ruby_string_replacement",
                "__core_string_char_slice",
                "__core_string_length",
                "__to_str",
                "__core_type",
                "__core_string_codepoint",
                "__core_string_utf8_chr",
                "__chiburu_backref_substitution_set",
                "__chiburu_backref_set",
                "length",
                "+",
            ][..],
        ),
        ("Regexp", &["match", "__search"]),
        ("MatchData", &["begin", "[]"]),
        ("Array", &["[]", "length", "empty?"]),
        ("Integer", &["+", "-", "<", "<=", "=="]),
    ] {
        for selector in selectors {
            verify(m, owner, selector, selector.starts_with("__"))?;
        }
    }
    let rid = m.world.snapshot["core_methods"]["String#__string_sub"]
        .as_u64()
        .ok_or("canonical String#__string_sub missing")?;
    for name in ["Regexp", "Hash", "String"] {
        if crate::application::lexical(&mut m.world, rid, name)? != Value::Class(name.into()) {
            return Err(format!("substitution constant rebound: {name}").into());
        }
    }
    let bang = name == "sub!";
    if bang {
        for selector in ["__core_string_mutable", "__core_string_replace"] {
            verify(m, "String", selector, true)?;
        }
        if m.state.frozen_bytes.contains(receiver) {
            let mut error = Value::error("FrozenError");
            capture_substitution_error(m, &mut error, true, true)?;
            return Err(Failure::Ruby(error));
        }
        if !matches!(receiver, Value::Dynamic { .. }) || m.state.escaped_bytes.contains(receiver) {
            return Err("sub! needs private represented String identity".into());
        }
    }

    if encoding != Encoding::Binary {
        let frame = &m.stack.last().ok_or("substitution frame")?.frame;
        let home = m
            .state
            .object(frame)?
            .ivars
            .get("backref_owner")
            .ok_or("substitution lexical owner")?;
        m.state = m.state.write(home, "backref", Value::Nil)?;
        if !valid {
            let test = m.expressions.borrow_mut().apply(
                PureOp::ValidEncoding,
                vec![receiver.clone()],
                Types::BOOL,
            );
            match m.resolve(&test).truth_known() {
                Some(true) => {}
                Some(false) => {
                    let mode = if encoding == Encoding::Ascii {
                        "US-ASCII"
                    } else {
                        "UTF-8"
                    };
                    let mut error = Value::Error {
                        class: "ArgumentError".into(),
                        message: Box::new(Value::text(&format!("invalid byte sequence in {mode}"))),
                        identity: Box::new(Value::Nil),
                        backtrace: Box::new(Value::Nil),
                        cause: Box::new(Value::Nil),
                        cause_explicit: false,
                    };
                    capture_substitution_error(m, &mut error, bang, false)?;
                    return Err(Failure::Ruby(error));
                }
                None => {
                    return Ok(Some(Step::Refine {
                        value: test,
                        nil_test: false,
                    }))
                }
            }
        }
    }

    let mut arena = m.expressions.borrow_mut();
    let spans = arena.intern(
        Expr::FiniteMatch {
            value: receiver.clone(),
            table: Value::Bytes(pattern.table().into()),
            start: pattern.start,
            end: pattern.end,
            spans: true,
        },
        Types::ARRAY.union(Types::NIL),
    );
    let aggregate = arena.intern(
        Expr::FirstSubstitute {
            value: receiver.clone(),
            spans: spans.clone(),
            replacement: Value::Bytes(replacement.into()).into(),
        },
        Types::ARRAY,
    );
    drop(arena);
    if encoding == Encoding::Binary {
        return finish_substitution_result(
            m,
            receiver,
            regexp,
            bang,
            aggregate,
            Some(encoding),
            destination,
        );
    }

    let home = m.world.snapshot["core_methods"]["Regexp#__search"]
        .as_u64()
        .ok_or("canonical Regexp#__search missing")?;
    if crate::application::lexical(&mut m.world, home, "Host")? != Value::Class("Host".into())
        || m.world
            .decode(&m.world.classes["Host"]["constants"]["Regexp"])?
            != Value::Class("Host::Regexp".into())
    {
        return Err("Regexp search Host binding changed".into());
    }
    let Some(Step::Host(mut call)) = search_spans(
        m,
        &Value::Class("Host::Regexp".into()),
        "search_spans",
        &[source, Value::int(flags), receiver.clone(), Value::int(0)],
        &Value::Nil,
        destination,
    )?
    else {
        return Err("substitution search needs the Host continuation".into());
    };
    let (_, test) = substitution_start(m, &aggregate);
    call.expected_span = Some(spans.clone());
    call.result = spans;
    call.substitution = Some(Box::new(HostSubstitution {
        test,
        receiver: receiver.clone(),
        regexp: regexp.clone(),
        bang,
        output: SubstitutionOutput::Aggregate(aggregate),
        encoding,
        first_match: true,
    }));
    Ok(Some(Step::Host(call)))
}

pub fn substitute(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
) -> Result<Option<Value>, Failure> {
    if !matches!(name, "gsub" | "sub") || *block != Value::Nil {
        return Ok(None);
    }
    let [pattern, replacement] = args else {
        return Ok(None);
    };
    let arena = m.expressions.borrow();
    if arena.encoding(receiver) != Some(Encoding::Binary) {
        return Ok(None);
    }
    let Some((replacement, _)) = arena.literal_content(replacement) else {
        return Ok(None);
    };
    if !replacement.is_ascii() || (replacement.contains(&b'\\') && replacement != b"\\") {
        return Ok(None);
    }
    let (pattern, fold_ascii) = if let Some((bytes, _)) = arena.literal_content(pattern) {
        if bytes.is_empty() || !bytes.is_ascii() {
            return Ok(None);
        }
        (bytes, false)
    } else if let Value::Local(_) = pattern {
        let object = m.state.object(pattern)?;
        if object.class != "Regexp" {
            return Ok(None);
        }
        let Some(bytes) = object
            .ivars
            .get("@source")
            .and_then(|value| arena.literal_bytes(value))
        else {
            return Ok(None);
        };
        let Some(flags) = object
            .ivars
            .get("@options")
            .and_then(|value| value.small().ok())
        else {
            return Ok(None);
        };
        if !literal_pattern(&bytes) || !matches!(flags, 0 | 1) {
            return Ok(None);
        }
        (bytes, flags == 1)
    } else {
        return Ok(None);
    };
    drop(arena);
    verify(m, "String", name, implicit)?;
    for (class, selectors) in [
        (
            "String",
            &[
                "__string_sub",
                "__core_ruby_string_replacement",
                "__to_str",
                "__core_string_char_slice",
                "__chiburu_backref_substitution_set",
                "+",
                "length",
                "index",
            ][..],
        ),
        ("Regexp", &["match", "__search"]),
        ("MatchData", &["begin", "[]"]),
    ] {
        for selector in selectors {
            verify(m, class, selector, selector.starts_with("__"))?;
        }
    }
    mark_backref(m)?;
    Ok(Some(m.expressions.borrow_mut().fresh(
        Expr::Substitute {
            value: receiver.clone(),
            pattern: Value::Bytes(pattern.into()),
            replacement: Value::Bytes(replacement.into()).into(),
            fold_ascii,
            global: name == "gsub",
        },
        Types::BYTES,
    )))
}

fn first_text(arena: &mut expr::Expressions, value: &Value, spans: Value, replacement: Value, encoding: Encoding) -> Value {
    let aggregate = arena.intern(Expr::FirstSubstitute {
        value: value.clone(), spans, replacement: replacement.into(),
    }, Types::ARRAY);
    // The splice copies the tag of the subject, independently of the
    // encoding of an ASCII-only block result.
    let text = arena.intern(Expr::WireField {
        value: aggregate, index: 0, kind: Scalar::Bytes { utf8: encoding == Encoding::Utf8 },
    }, Types::BYTES);
    if encoding == Encoding::Ascii { arena.encoded(text, encoding, Types::BYTES) } else { text }
}

/// The matcher has finished before entering the Ruby block. Only a normal
/// return splices its result and restores the outer match.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct BlockSubstitution {
    pub(crate) block: Value,
    subject: Value,
    target: Option<Value>,
    encoding: Encoding,
    // Part of the continuation identity. A path that can mutate the
    // target cannot rejoin a path still entitled to publish the edit.
    invalidated: bool,
    spans: Value,
    home: Value,
    data: Value,
    bang: bool,
}

impl BlockSubstitution {
    pub(crate) fn snapshot(&self) -> Option<crate::ids::ExprId> {
        self.target.as_ref()?;
        let Value::Dynamic { id, .. } = &self.subject else { return None };
        Some(*id)
    }

    // A callback can freeze the receiver after the match. Ask for the
    // branch while the block return is still schedulable. The actual
    // FrozenError belongs to the caller, after the block has unwound.
    pub(crate) fn return_test(&self, m: &Machine) -> Option<Value> {
        if !self.bang || self.invalidated { return None; }
        let target = self.target.as_ref().unwrap_or(&self.subject);
        match crate::string_mutability::check_for_content_change(m, target) {
            Err(Failure::Refine(test)) => Some(test),
            _ => None,
        }
    }

    pub(crate) fn invalidate(&mut self, fresh_from: Option<crate::ids::ExprId>) {
        let disjoint = self.snapshot().zip(fresh_from).is_some_and(|(saved, first)| first > saved);
        self.invalidated |= self.target.is_some() && !disjoint;
    }

    pub(crate) fn visit(&self, visit: &mut impl FnMut(&Value) -> bool) -> bool {
        visit(&self.block) && visit(&self.subject) && visit(&self.spans)
            && visit(&self.home) && visit(&self.data) && self.target.as_ref().is_none_or(visit)
    }

    pub(crate) fn finish(self: Box<Self>, m: &mut Machine, value: Value,
        emit: Option<&mut dyn FnMut(crate::runtime_hashes::Action)>,
    ) -> Result<Value, Failure> {
        if let Some(target) = &self.target {
            if self.invalidated || m.resolve(target) != *target {
                return Err("substitution block may modify its shared subject".into());
            }
        } else if m.resolve(&self.subject) != self.subject || shared_receiver(m, &self.subject) {
            return Err("substitution block needs a stable subject".into());
        }
        let replacement = m.materialize(&value)?;
        if expr::types(&replacement) != Some(Types::BYTES) {
            return Err("substitution block needs a represented String".into());
        }
        if m.expressions.borrow().non_ascii_encoding(&replacement) != Some(self.encoding)
            && !crate::branch_facts::ascii_content(m, &replacement) {
            return Err("substitution block requires a compatible replacement encoding".into());
        }
        if self.bang {
            crate::string_mutability::check_for_content_change(m, self.target.as_ref().unwrap_or(&self.subject))?;
        }
        let result = {
            let mut arena = m.expressions.borrow_mut();
            let text = first_text(&mut arena, &self.subject, self.spans, replacement, self.encoding);
            arena.fresh_copy(text)
        };
        m.state = m.state.write(&self.home, "backref", self.data)?;
        if let Some(target) = self.target {
            let emit = emit.ok_or("shared substitution needs an ordered return edge")?;
            emit(crate::string_replace::write_shared_contents(m, &target, &result)?);
            return Ok(target);
        }
        if self.bang { m.replace_string_alias(&self.subject, result.clone())?; }
        Ok(result)
    }
}

// The byte transport maps each non-ASCII byte to one private-use
// character. Only admit patterns for which that mapping preserves every
// atom, boundary and capture. Exclude inline options, POSIX classes,
// Unicode properties, case folding and numerical character escapes.
fn byte_compatible_pattern(mut pattern: &[u8], flags: i64) -> bool {
    if flags & !4 != 0 || !pattern.is_ascii() { return false; }
    while let Some((&byte, tail)) = pattern.split_first() {
        pattern = tail;
        match byte {
            b'\\' => {
                let Some((&escape, tail)) = pattern.split_first() else { return false };
                // Each high byte maps to a private-use, non-word character.
                // With folding and Unicode properties excluded, \b and \B
                // therefore see exactly the ASCII word transitions.
                // One mapped character represents exactly one input byte.
                // Backreferences compare those characters for equality.
                // In a class a single octal digit still denotes ASCII.
                // Longer escapes may instead spell a non-ASCII byte.
                let digit = matches!(escape, b'1'..=b'9') && !tail.first().is_some_and(u8::is_ascii_digit);
                if escape.is_ascii_alphanumeric() && !digit && !b"nrtfvdswDSWAZzbB".contains(&escape) {
                    return false;
                }
                pattern = tail;
            }
            b'(' if tail.starts_with(b"?") => {
                // Interpolating an unfixed pattern can add a scoped reset
                // of Ruby's default flags. No case-insensitive scope here.
                if ![b"?:".as_slice(), b"?!", b"?=", b"?-mix:", b"?m-ix:"]
                    .iter().any(|prefix| tail.starts_with(prefix)) { return false; }
            }
            b'[' if tail.first().is_some_and(|b| b":.=".contains(b)) => return false,
            _ => {}
        }
    }
    true
}

// A template consisting of a single capture needs no second search or
// replacement parser. MatchData and the splice use the same checked spans.
// Named groups disable numbered references in Ruby replacement strings.
fn template_capture(text: &[u8], pattern: &Value, flags: &Value) -> Option<Vec<i64>> {
    if matches!(text, br"\0" | br"\&") { return Some(vec![0]); }
    let Value::Bytes(source) = pattern else { return None };
    let mut shape = crate::regexp_metadata::parse(source, flags.small().ok()?)?;
    if let [b'\\', digit @ b'1'..=b'9'] = text {
        return Some(if shape.groups.is_empty() { vec![i64::from(*digit - b'0')] } else { vec![] });
    }
    let name = text.strip_prefix(br"\k<")?.strip_suffix(b">")?;
    let mut indices = shape.groups.shift_remove(name)?;
    indices.reverse();
    Some(indices)
}

/// A single Host operation scans the original subject. Ruby owns the
/// mutation, the nil result on a miss, and the lexical backreference.
pub(crate) fn replace_text(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value], block: &Value,
    implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let callback = matches!(block, Value::Block { .. }) && matches!(name, "sub" | "sub!") && args.len() == 1;
    let removed = name == "slice!" && expr::types(receiver) == Some(Types::BYTES) && match args {
        [regexp @ (Value::Local(_) | Value::Saved(_))] => m.world.owner(regexp, &m.state)? == "Regexp",
        [regexp @ Value::Dynamic { types: Types::INSTANCE, .. }] =>
            crate::arrays::objects::live::class(m, regexp).is_ok_and(|name| name == "Regexp"),
        _ => false,
    };
    if !(removed || matches!(name, "gsub" | "gsub!" | "sub" | "sub!")) || (*block != Value::Nil && !callback)
        || expr::types(receiver) != Some(Types::BYTES)
    { return Ok(None); }
    let empty = Value::text("");
    let (regexp, template) = match args {
        [regexp] if removed => (regexp, Some(&empty)),
        [regexp] if callback => (regexp, None),
        [regexp, replacement] => (regexp, Some(replacement)),
        _ => return Ok(None),
    };
    let first = removed || matches!(name, "sub" | "sub!");
    let encoding = if m.expressions.borrow().encoding(receiver) == Some(Encoding::Utf8)
        || crate::branch_facts::known(m, &crate::string_encoding::is_encoding(m, receiver, Encoding::Utf8)) == Some(true)
    {
        Encoding::Utf8
    } else {
        if let Some(replacement) = template {
            if !m.expressions.borrow().literal_bytes(replacement)
                .is_some_and(|s| s.is_ascii()) { return Ok(None); }
        }
        // Reject known incompatible patterns in the compiler. Dynamically
        // interpolated patterns are checked by the byte matcher itself.
        let literal = substitution_regexp(m, regexp)?;
        if literal.is_none() && !matches!(regexp, Value::Local(_) | Value::Dynamic { types: Types::INSTANCE, .. }) {
            return Ok(None);
        }
        match crate::string_encoding::resolve_mode(m, receiver) {
            Ok(Encoding::Utf8) => Encoding::Utf8,
            Ok(mode) if literal.as_ref().is_none_or(|(bytes, flags)| byte_compatible_pattern(bytes, *flags)) => mode,
            Ok(_) => return Ok(None),
            Err(step) => return Ok(Some(step)),
        }
    };
    if expr::types(regexp) == Some(Types::INSTANCE.union(Types::NIL)) {
        return Ok(Some(Step::Refine { value: regexp.clone(), nil_test: true }));
    }
    if regexp.nil_known() == Some(true) {
        verify_table_substitution(m, name, implicit)?;
        verify(m, "NilClass", "__to_str", false)?;
        if name.ends_with('!') { crate::string_mutability::check_for_content_change(m, receiver)?; }
        return crate::native_error_messages::nil_to_str(m);
    }
    let (pattern, flags) = if let Some((source, flags)) = substitution_regexp(m, regexp)? {
        if std::str::from_utf8(&source).is_err() { return Ok(None); }
        (Value::Bytes(source.into()), Value::int(flags))
    } else {
        // Interpolated patterns may be local instances or references read
        // from a collection. Both have passed the Regexp constructor.
        use crate::arrays::objects::live;
        let (source, flags) = match regexp {
            Value::Dynamic { types: Types::INSTANCE, .. } if live::class(m, regexp)? == "Regexp" => (
                live::borrowed_field(m, regexp, "@source")?,
                live::borrowed_field(m, regexp, "@options")?,
            ),
            Value::Local(_) => {
                let object = m.state.object(regexp)?;
                if object.class != "Regexp" || object.kind != "Instance"
                    || object.site.contains_key(crate::class_objects::SINGLETON_SLOT) { return Ok(None); }
                let (Some(source), Some(flags)) = (object.ivars.get("@source"), object.ivars.get("@options"))
                    else { return Ok(None) };
                (m.resolve(source), m.resolve(flags))
            }
            _ => return Ok(None),
        };
        // The pattern source crosses exactly the same byte interface as
        // Regexp#initialize and #__search. Host metadata and replacement
        // both decode it strictly. A lost Ruby encoding tag on a frozen
        // source does not change the encoding of the subject or the match.
        if expr::types(&source) != Some(Types::BYTES) { return Ok(None); }
        if let Some(step) = crate::string_encoding::validate_bytes(m, &source)? {
            return Ok(Some(step));
        }
        (source, flags)
    };
    // Search checks runtime options. The byte replacement service
    // likewise checks both the source and the options before matching.
    match flags.small() {
        Ok(bits) if bits & !23 == 0 => {}
        Err(_) if (first || encoding != Encoding::Utf8) && expr::types(&flags) == Some(Types::INT) => {}
        _ => return Ok(None),
    }
    let mut capture = None;
    if let Some(replacement) = template {
        let Some((text, mode)) = m.expressions.borrow().literal_content(replacement) else { return Ok(None) };
        if !text.is_ascii() && (mode != Encoding::Utf8 || std::str::from_utf8(&text).is_err()) { return Ok(None); }
        if first && encoding == Encoding::Utf8 && text.contains(&b'\\') {
            let Some(indices) = template_capture(&text, &pattern, &flags) else { return Ok(None) };
            capture = Some(indices);
        }
        // A bad name is a conditional IndexError (only raised on a hit).
        // Admit named templates only with a verified capture table.
        if text.windows(3).any(|token| token == br"\k<") {
            let Value::Bytes(source) = &pattern else { return Ok(None) };
            let Some(meta) = known_metadata(m, source.as_ref().clone(), flags.small()?).filter(|meta| meta.check.is_none())
                else { return Ok(None) };
            let mut rest = text.as_slice();
            while let Some(i) = rest.iter().position(|&b| b == b'\\') {
                rest = &rest[i + 1..];
                if let Some(name) = rest.strip_prefix(b"k<") {
                    let Some(end) = name.iter().position(|&b| b == b'>') else { return Ok(None) };
                    if !meta.groups.contains_key(&name[..end]) { return Ok(None); }
                    rest = &name[end + 1..];
                } else if !rest.is_empty() { rest = &rest[1..]; }
            }
        }
        verify_replacement(m)?;
    } else {
        verify(m, "String", "dup", false)?;
        verify(m, "String", "__core_block_given", true)?;
    }
    verify_table_substitution(m, name, implicit)?;
    if removed {
        verify(m, "String", "[]", false)?;
        verify(m, "String", "[]=", false)?;
        verify(m, "String", "__core_string_mutable", true)?;
        verify(m, "String", "__core_string_replace", true)?;
    }
    let bang = name.ends_with('!');
    if bang && shared_receiver(m, receiver) {
        crate::string_mutability::check_for_content_change(m, receiver)?;
    } else {
        verify_substitution_receiver(m, receiver, bang)?;
    }
    if let Some(step) = crate::string_encoding::validate_bytes(m, receiver)? {
        return Ok(Some(step));
    }
    if first && (encoding == Encoding::Utf8 || callback || removed) {
        // Search once and use the full capture vector for $~. The existing
        // first-substitution primitive splices bytes around capture zero.
        let search = if encoding == Encoding::Utf8 { "__wit_search" } else { "__wit_search_bytes" };
        let capture_origin = if callback {
            // A byte-compatible matcher consumes exactly the bytes specified
            // by each atom. Unrecognized groups have no alphabet proof.
            m.expressions.borrow().literal_bytes(&pattern).zip(flags.small().ok())
                .and_then(|(bytes, flags)| {
                    if !byte_compatible_pattern(&bytes, flags) { return None; }
                    let groups = crate::regexp_metadata::parse(&bytes, flags)?.capture_bodies?;
                    crate::regexp_capture_bytes::groups(&bytes, flags, groups)
                })
                .map(|groups| Rc::new((receiver.clone(), groups)))
        } else { None };
        let mut call = crate::host::prepare(
            m, &Value::Class("Host::Regexp".into()), search,
            &[pattern, flags, receiver.clone(), Value::int(0)],
            true, &Value::Nil, destination,
        )?.ok_or("Regexp search primitive missing")?;
        let mut arena = m.expressions.borrow_mut();
        let spans = arena.fresh(Expr::SpanPairs {
            value: call.result.clone(), captureless: false, capture_origin, capture_alphabets: None,
        }, Types::ARRAY.union(Types::NIL));
        let output = if let Some(replacement) = template {
            let replacement = match capture {
                None => replacement.clone(),
                Some(indices) if indices.is_empty() => Value::text(""),
                Some(indices) => {
                    let group = arena.fresh(Expr::MatchCapture {
                        subject: receiver.clone(), spans: spans.clone(), indices,
                        allow_whole_negative: false, alphabet: None,
                    }, Types::OPTIONAL_BYTES);
                    // Unmatched and out-of-range captures contribute zero bytes.
                    let absent = arena.apply(PureOp::IsNil, vec![group.clone()], Types::BOOL);
                    arena.select(absent, Value::text(""), group)?
                }
            };
            let result = first_text(&mut arena, receiver, spans.clone(), replacement, encoding);
            SubstitutionOutput::Text { result, spans: spans.clone(), removed }
        } else {
            SubstitutionOutput::Block(block.clone())
        };
        call.result = spans.clone();
        call.substitution = Some(Box::new(HostSubstitution {
            test: spans.clone(), receiver: receiver.clone(), regexp: regexp.clone(), bang,
            output,
            encoding, first_match: true,
        }));
        return Ok(Some(Step::Host(call)));
    }
    let replacement = template.ok_or("Regexp replacement needs a template")?;
    let mut arguments = vec![pattern, flags, receiver.clone(), replacement.clone()];
    let operation = if encoding == Encoding::Utf8 {
        "__wit_replace"
    } else {
        arguments.push(Value::Bool(first));
        "__wit_replace_bytes"
    };
    let mut call = crate::host::prepare(
        m, &Value::Class("Host::Regexp".into()), operation, &arguments,
        true, &Value::Nil, destination,
    )?.ok_or("Regexp replacement primitive missing")?;
    let [output, last] = call.outputs.as_slice() else { return Err("Regexp replacement result layout changed".into()) };
    let spans = m.expressions.borrow_mut().fresh(Expr::SpanPairs {
        value: last.value.clone(), captureless: false, capture_origin: None, capture_alphabets: None,
    }, Types::ARRAY.union(Types::NIL));
    let result = if encoding == Encoding::Ascii {
        m.expressions.borrow_mut().encoded(output.value.clone(), encoding, Types::BYTES)
    } else { output.value.clone() };
    if !bang && !first && encoding == Encoding::Utf8 {
        remember_normalization(m, &arguments, &result);
    }
    call.result = result.clone();
    call.substitution = Some(Box::new(HostSubstitution {
        test: spans.clone(), receiver: receiver.clone(), regexp: regexp.clone(), bang,
        output: SubstitutionOutput::Text { result, spans, removed: false },
        encoding, first_match: false,
    }));
    Ok(Some(Step::Host(call)))
}

// Replacing a maximal run of a character class with one literal
// character is idempotent. If the replacement belongs to the class
// each remaining run is that one character. Otherwise no match remains.
// Keep both calls and their backrefs, proving only content equality.
pub(crate) const NORMALIZED: &str = "normalized-character-runs";

fn normalization_key(value: &Value) -> Value {
    Value::Record(NORMALIZED.into(), Rc::new(vec![value.clone()]))
}

fn remember_normalization(m: &mut Machine, args: &[Value], result: &Value) {
    let [pattern, flags, subject, replacement] = args else { return };
    if !matches!(flags.small(), Ok(0 | 16)) { return; }
    let arena = m.expressions.borrow();
    let Some(source) = arena.literal_bytes(pattern) else { return };
    let [b'[', class @ .., b']', b'+'] = source.as_slice() else { return };
    if class.is_empty() || class.contains(&b'[') || class.contains(&b']') { return; }
    let Some(text) = arena.literal_bytes(replacement) else { return };
    if text.len() != 1 || !text.is_ascii() || text == b"\\" { return; }
    let proof = Value::Record(NORMALIZED.into(), Rc::new(vec![
        subject.clone(), Value::Bytes(source.into()), Value::Bytes(text.into()),
    ]));
    m.state.assumptions.insert(normalization_key(result), proof);
}

pub(crate) fn same_normalized_text(m: &Machine, a: &Value, b: &Value) -> bool {
    let arena = m.expressions.borrow();
    let lookup = |v: &Value| {
        let Value::Dynamic { id, .. } = v else { return None };
        let Expr::Copy { value } = &arena.nodes[id.0 as usize] else { return None };
        let Value::Record(tag, fields) = m.state.assumptions.get(&normalization_key(value))? else { return None };
        (tag.as_ref() == NORMALIZED).then_some(fields.as_slice())
    };
    let (Some(left), Some(right)) = (lookup(a), lookup(b)) else { return false };
    (left[0] == *b || right[0] == *a) && left[1..] == right[1..]
}

/// Finite binary patterns with source-known String or Hash replacements.
pub(crate) fn table_substitute(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if !matches!(name, "gsub" | "gsub!") || expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    if let [regexp] = args {
        if let Some(step) = crate::ordinal_format::send(m, receiver, name, regexp, block, implicit, destination)? {
            return Ok(Some(step));
        }
    }
    if let [pattern, replacement] = args {
        if *block == Value::Nil {
            if let Some(step) = crate::ordinal_format::line_prefix(
                m, receiver, name, pattern, replacement, implicit, destination,
            )? {
                return Ok(Some(step));
            }
        }
    }
    if *block != Value::Nil {
        let ([regexp], Value::Block { rid, strict: false, .. }) = (args, block) else {
            return Ok(None);
        };
        if let Some(table) = m.records.get(rid).and_then(|record| literal_fetch_block(record)) {
            let Some((source, 0)) = substitution_regexp(m, regexp)? else { return Ok(None) };
            // Only captureless ASCII classes with a total lookup. In
            // particular a missing key must still raise at the match.
            if !source.starts_with(b"[") || !source.ends_with(b"]") || source.contains(&b'(') {
                return Ok(None);
            }
            let Some(pattern) = crate::regexp_finite::parse(&source, 0) else { return Ok(None) };
            if pattern.start != 0 || pattern.end != 0 || pattern.words.is_empty()
                || pattern.words.iter().any(|word| word.len() != 1 || !word.is_ascii() || !table.contains_key(word))
                || pattern.words.iter().map(|word| table[word].len()).sum::<usize>() > SUBSTITUTION_DATA_LIMIT
            {
                return Ok(None);
            }
            let Some(encoding) = m.expressions.borrow().encoding(receiver) else { return Ok(None) };
            verify_table_substitution(m, name, implicit)?;
            verify(m, "Hash", "fetch", false)?;
            if let Some(step) = crate::string_encoding::validate_bytes(m, receiver)? {
                return Ok(Some(step));
            }
            let bang = name.ends_with('!');
            verify_substitution_receiver(m, receiver, bang)?;
            let data = pattern.replacement_table_with_compact(&table, false);
            let aggregate = substitution_aggregate(m, receiver, data);
            return finish_substitution_result(m, receiver, regexp, bang, aggregate, Some(encoding), destination);
        }
        if !m.records.get(rid).is_some_and(|record| percent_escape_block(record)) {
            return Ok(None);
        }
        let Some((source, 32)) = substitution_regexp(m, regexp)? else {
            return Ok(None);
        };
        let Some(table) = percent_escape_table(&source) else {
            return Ok(None);
        };
        let binary = crate::string_encoding::is_encoding(m, receiver, Encoding::Binary);
        match crate::branch_facts::known(m, &binary) {
            Some(true) => {}
            Some(false) => return Ok(None),
            None => return Ok(Some(Step::Refine { value: binary, nil_test: false })),
        }
        verify_table_substitution(m, name, implicit)?;
        verify(m, "MatchData", "__group", true)?;
        verify(m, "String", "ord", false)?;
        verify(m, "String", "%", false)?;
        return finish_substitution(m, receiver, regexp, name.ends_with('!'), table, destination);
    }
    let [regexp, replacement] = args else {
        return Ok(None);
    };
    // A constant failed search never inspects the replacement template.
    // Keep the frozen check and clear the lexical match even on this path.
    if name == "gsub!" && m.expressions.borrow().encoding(receiver) == Some(Encoding::Utf8)
        && m.expressions.borrow().literal_bytes(replacement).is_some()
        && m.expressions.borrow().literal_bytes(receiver).is_some_and(|s| s.is_ascii())
    {
        let Some((source, flags @ (0 | 1))) = substitution_regexp(m, regexp)?
            .filter(|(pattern, _)| pattern.is_ascii()) else { return Ok(None) };
        let args = [Value::Bytes(source.into()), Value::int(flags), receiver.clone(), Value::int(0)];
        if let Some(crate::regexp_constant_host::Answer::Test(false)) =
            crate::regexp_constant::fold_text(m, &args, true)
        {
            verify_table_substitution(m, name, implicit)?;
            verify(m, "String", "__to_str", true)?;
            crate::string_mutability::check_for_content_change(m, receiver)?;
            let frame = &m.stack.last().ok_or("substitution frame")?.frame;
            let home = m.state.object(frame)?.ivars.get("backref_owner")
                .cloned().ok_or("substitution lexical owner")?;
            m.state = m.state.write(&home, "backref", Value::Nil)?;
            return returning(m, Value::Nil, destination);
        }
    }
    let encoding = m.expressions.borrow().encoding(receiver);
    if encoding == Some(Encoding::Utf8) {
        // Nonempty ASCII words cannot start or end inside a UTF-8
        // character. Preserve match priority and the final byte spans.
        // Exclude scoped options, captures and case folding here.
        let Some(text) = m.expressions.borrow().literal_bytes(replacement)
            .filter(|text| literal_replacement(text)) else { return Ok(None) };
        let Some((source, 0)) = substitution_regexp(m, regexp)? else { return Ok(None) };
        if source.contains(&b'(') { return Ok(None); }
        let Some(pattern) = crate::regexp_finite::parse(&source, 0) else { return Ok(None) };
        if pattern.start != 0 || pattern.end != 0 || pattern.words.iter().any(|s| !s.is_ascii())
            || text.len().saturating_mul(pattern.words.len()) > SUBSTITUTION_DATA_LIMIT
        {
            return Ok(None);
        }
        verify_replacement(m)?;
        verify_table_substitution(m, name, implicit)?;
        let bang = name.ends_with('!');
        verify_substitution_receiver(m, receiver, bang)?;
        if let Some(step) = crate::string_encoding::validate_bytes(m, receiver)? {
            return Ok(Some(step));
        }
        let table = pattern.words.iter().map(|word| (word.clone(), text.clone())).collect();
        let data = pattern.replacement_table_with_compact(&table, false);
        let aggregate = substitution_aggregate(m, receiver, data);
        return finish_substitution_result(m, receiver, regexp, bang, aggregate, encoding, destination);
    }
    if encoding != Some(Encoding::Binary) { return Ok(None); }
    let bulk_enabled = crate::bulk_substitution::enabled();
    let (source, flags) = match regexp {
        Value::Local(_) | Value::Saved(_) => {
            let Some((source, flags)) = substitution_regexp(m, regexp)? else {
                return Ok(None);
            };
            if flags == 36 && source == br"\\(.)"
                && m.expressions.borrow().literal_bytes(replacement).as_deref() == Some(br"\1")
            {
                return unescape_binary_capture(m, receiver, regexp, name, implicit, destination);
            }
            if !matches!(flags, 0 | 1) {
                return Ok(None);
            }
            (source, flags)
        }
        _ => {
            let (literal, text) = {
                let arena = m.expressions.borrow();
                (arena.literal_bytes(regexp), arena.literal_bytes(replacement))
            };
            if let (Some(literal), Some(text)) = (literal, text) {
                if !literal.is_empty() && literal.len() <= 32 && literal.is_ascii()
                    && literal_replacement(&text)
                {
                    return literal_table_substitute(
                        m, receiver, name, regexp, literal, text, implicit, destination,
                    );
                }
            }
            return Ok(None);
        }
    };
    let Some(pattern) = crate::regexp_finite::parse(&source, flags)
        .or_else(|| binary_byte_class(&source, flags)) else {
        return Ok(None);
    };
    if pattern.start != 0 || pattern.end != 0 {
        return Ok(None);
    }
    let bulk = if flags == 0 && bulk_enabled { crate::regexp_finite::bulk(&source) } else { None };
    let words = bulk.as_ref().map_or(&pattern.words, |pattern| &pattern.words);
    let mut table = std::collections::HashMap::new();
    let text = m.expressions.borrow().literal_bytes(replacement);
    if let Some(text) = text {
        if !literal_replacement(&text) {
            return Ok(None);
        }
        verify_replacement(m)?;
        if text.len().saturating_mul(words.len()) > SUBSTITUTION_DATA_LIMIT {
            return Err("finite substitution table exceeds addressable bytes".into());
        }
        table.extend(words.iter().map(|word| (word.clone(), text.clone())));
    } else {
        let Some(pairs) = substitution_pairs(m, replacement)? else {
            return Ok(None);
        };
        for (key, replacement) in pairs {
            let key = m.materialize(&key)?;
            let replacement = m.materialize(&replacement)?;
            let arena = m.expressions.borrow();
            let Some((key, _)) = arena.literal_content(&key)
                .filter(|(bytes, encoding)| bytes.is_ascii() || *encoding == Encoding::Binary)
            else {
                return Ok(None);
            };
            let Some((text, _)) = arena.literal_content(&replacement)
                .filter(|(bytes, encoding)| bytes.is_ascii() || *encoding == Encoding::Binary)
            else {
                return Ok(None);
            };
            if table.insert(key, text).is_some() {
                return Err("ambiguous duplicate substitution key".into());
            }
        }
        verify(m, "Hash", "[]", false)?;
    }
    if words.iter().map(|word| table.get(word).map_or(0, Vec::len)).sum::<usize>() > SUBSTITUTION_DATA_LIMIT {
        return Err("finite substitution table exceeds addressable bytes".into());
    }
    verify_table_substitution(m, name, implicit)?;
    let bang = name.ends_with('!');
    if let Some(bulk) = bulk {
        return bulk_substitution(m, receiver, regexp, bang, &source, &bulk.words, &table, destination);
    }
    let table = pattern.replacement_table_with_compact(&table, compact_substitution_enabled());
    finish_substitution(m, receiver, regexp, bang, table, destination)
}

/// In binary, /\\(.)/mn matches an escape byte and exactly one byte,
/// including newline, and \1 copies that byte. The last MatchData must
/// still expose the single captured group.
fn unescape_binary_capture(
    m: &mut Machine, receiver: &Value, regexp: &Value, name: &str, implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    verify_replacement(m)?;
    verify_table_substitution(m, name, implicit)?;
    let bang = name.ends_with('!');
    verify_substitution_receiver(m, receiver, bang)?;
    static TABLE: std::sync::OnceLock<Vec<u8>> = std::sync::OnceLock::new();
    let table = TABLE.get_or_init(|| {
        let words = (0..=u8::MAX).map(|byte| vec![b'\\', byte]).collect::<Vec<_>>();
        let replacements = words.iter().map(|word| (word.clone(), vec![word[1]])).collect();
        crate::regexp_finite::Pattern { words, start: 0, end: 0 }.replacement_table(&replacements)
    });
    let aggregate = substitution_aggregate(m, receiver, table.clone());
    finish_substitution_with_capture(m, receiver, regexp, bang, aggregate,
        Some(Encoding::Binary), destination, true)
}

const SUBSTITUTION_DATA_LIMIT: usize = 67_108_856;

// mrbc 4.1 compiles $& and $1 as $~&.__group(n). Check the data flow,
// including the nil branch, before eliminating these sends in a block.
pub(crate) fn match_group(record: &crate::flow::Record, at: usize, index: u8) -> Option<i64> {
    use Opcode::*;
    let [backref, guard, number, group, next] = record.instructions.get(at..at + 5)? else {
        return None;
    };
    let [text, global] = backref.args.as_ref() else { return None; };
    let [source, skip] = guard.args.as_ref() else { return None; };
    let [receiver, method, 1] = group.args.as_ref() else { return None; };
    let load = match index { 0 => LoadI0, 1 => LoadI1, _ => return None };
    (backref.op == GetGlobal && guard.op == JumpNil && number.op == load && group.op == Send
        && text == source && text == receiver && number.args.as_ref() == [text.checked_add(1)?]
        && i64::from(number.pc).checked_add(*skip)? == i64::from(next.pc)
        && record.symbols.get(*global as usize)? == "$~"
        && record.symbols.get(*method as usize)? == "__group").then_some(*text)
}

fn percent_escape_block(record: &crate::flow::Record) -> bool {
    crate::byte_format::format(record).is_some_and(|(prefix, suffix, upper)| {
        prefix == b"%" && suffix.is_empty() && upper
    })
}

// Complements are finite only once the subject is known to be binary.
// Keep this out of the general (possibly Unicode) pattern parser.
fn binary_byte_class(source: &[u8], flags: i64) -> Option<crate::regexp_finite::Pattern> {
    use crate::regexp_binary_atoms::{atom, contains, Language};
    if flags != 0 || !source.starts_with(b"[^") || !source.is_ascii() { return None; }
    let mut rest = source;
    let mask = atom(&mut rest, Language::Dfa)?;
    if !rest.is_empty() { return None; }
    let words = (0..=u8::MAX).filter(|&b| contains(&mask, b)).map(|b| vec![b]).collect();
    Some(crate::regexp_finite::Pattern { words, start: 0, end: 0 })
}

fn percent_escape_table(source: &[u8]) -> Option<Vec<u8>> {
    use crate::regexp_binary_atoms::{atom, contains, Language};
    let mut class = source.strip_prefix(br"(?!%\h\h|")?.strip_suffix(b").")?;
    if !class.starts_with(b"[") {
        return None;
    }
    let allowed = atom(&mut class, Language::Dfa)?;
    // The three-byte alternative cannot exclude any additional positions.
    if !class.is_empty() || !contains(&allowed, b'%') {
        return None;
    }
    let replacements: std::collections::HashMap<_, _> = (0..=u8::MAX)
        .filter(|&byte| byte != b'\n' && !contains(&allowed, byte))
        .map(|byte| (vec![byte], format!("%{byte:02X}").into_bytes()))
        .collect();
    let mut words = replacements.keys().cloned().collect::<Vec<_>>();
    words.sort_unstable();
    let pattern = crate::regexp_finite::Pattern { words, start: 0, end: 0 };
    Some(pattern.replacement_table(&replacements))
}

fn compact_substitution_enabled() -> bool {
    std::env::var("CHIBURU_COMPACT_SUBSTITUTION").as_deref().map_or(true, |value| value == "1")
}

pub(crate) fn substitution_regexp(
    m: &mut Machine, regexp: &Value,
) -> Result<Option<(Vec<u8>, i64)>, Failure> {
    let exact = match regexp {
        Value::Local(_) => {
            let object = m.state.object(regexp)?;
            object.class == "Regexp" && object.kind == "Instance"
                && object.ivars.contains_key("@source") && object.ivars.contains_key("@options")
        }
        Value::Saved(id) => {
            let object = &m.world.objects[id];
            object["class"] == "Regexp" && object["kind"] == "Instance"
                && object["singleton_class"].is_null()
                && object["ivars"].get("@source").is_some()
                && object["ivars"].get("@options").is_some()
        }
        _ => false,
    };
    if !exact {
        return Ok(None);
    }
    let source = m.read_ivar(regexp, "@source")?;
    let source = m.materialize(&source)?;
    let flags = m.read_ivar(regexp, "@options")?.small().ok();
    let raw = m.expressions.borrow().literal_bytes(&source);
    Ok(raw.zip(flags))
}

// A one-argument block whose sole expression fetches from a literal
// string-to-string map. Check the complete data flow, including the
// registers of every pair, before eliding allocations and the call.
fn literal_fetch_block(record: &crate::flow::Record) -> Option<std::collections::HashMap<Vec<u8>, Vec<u8>>> {
    use crate::opcode::Opcode::*;
    let [enter, entries @ .., hash, arg, send, ret] = record.instructions.as_slice() else { return None };
    let [base, pairs] = hash.args.as_ref() else { return None };
    let [dst, selector, 1] = send.args.as_ref() else { return None };
    if !record.catch_handlers.is_empty() || !record.children.is_empty()
        || enter.op != Enter || enter.args.as_ref() != [262144]
        || hash.op != Hash || *base < 2 || *pairs <= 0 || entries.len() != usize::try_from(*pairs).ok()?.checked_mul(2)?
        || arg.op != Move || arg.args.as_ref() != [base.checked_add(1)?, 1]
        || send.op != Send || base != dst || record.symbols.get(*selector as usize)? != "fetch"
        || ret.op != Return || ret.args.as_ref() != [*base]
    {
        return None;
    }
    let literal = |index: usize| {
        let op = &entries[index];
        let [reg, pool] = op.args.as_ref() else { return None };
        if op.op != StringLiteral || *reg != base.checked_add(index as i64)? { return None; }
        let item = record.pool.get(*pool as usize)?;
        if item["type"] != 0 { return None; }
        crate::value::unhex(item["bytes"].as_str()?).ok().filter(|bytes| bytes.is_ascii())
    };
    (0..entries.len()).step_by(2).map(|i| Some((literal(i)?, literal(i + 1)?))).collect()
}

fn substitution_pairs(
    m: &mut Machine, replacement: &Value,
) -> Result<Option<Vec<(Value, Value)>>, Failure> {
    let replacement = m.resolve(replacement);
    match &replacement {
        Value::Local(id) if !m.state.runtime_hashes.contains_key(id) => {
            let object = m.state.object(&replacement)?;
            Ok((object.kind == "Hash" && object.class == "Hash" && object.default == Value::Nil)
                .then(|| object.pairs.clone()))
        }
        Value::Saved(id) => {
            let saved = &m.world.objects[id];
            if saved["kind"] != "Hash" || saved.get("class").is_some_and(|class| class != "Hash")
                || !saved["singleton_class"].is_null() || !saved["default_proc"].is_null()
                || saved.get("default_mode").is_some_and(|mode| mode != "value")
                || saved["compare_by_identity"] == true || !saved["default"].is_null()
            {
                return Ok(None);
            }
            let local = m.materialize(&replacement)?;
            let object = m.state.object(&local)?;
            Ok(Some(object.pairs.clone()))
        }
        _ => Ok(None),
    }
}

fn literal_replacement(text: &[u8]) -> bool {
    text.is_ascii() && (!text.contains(&b'\\') || text == b"\\")
}

pub(crate) fn verify_replacement(m: &mut Machine) -> Result<(), Failure> {
    for method in ["__to_str", "__core_ruby_string_replacement"] {
        verify(m, "String", method, true)?;
    }
    Ok(())
}

pub(crate) fn verify_table_substitution(m: &mut Machine, name: &str, implicit: bool) -> Result<(), Failure> {
    verify(m, "String", name, implicit)?;
    if matches!(name, "gsub!" | "sub!") {
        verify(m, "String", "__core_string_mutable", true)?;
        verify(m, "String", "__core_string_replace", true)?;
    }
    for (owner, methods) in [
        ("String", &["__string_sub", "__core_string_char_slice", "__chiburu_backref_substitution_set",
                     "hash", "eql?", "+", "length", "to_s"][..]),
        ("Integer", &["+", "<="]),
        ("Regexp", &["match", "__search"]),
        ("MatchData", &["initialize", "begin", "[]"]),
    ] {
        for method in methods {
            verify(m, owner, method, *method == "initialize" || method.starts_with("__"))?;
        }
    }
    verify_match_data(m)
}

pub(crate) fn verify_match_data(m: &mut Machine) -> Result<(), Failure> {
    if m.world.decode(&m.world.classes["Object"]["constants"]["MatchData"])? != Value::Class("MatchData".into())
        || m.world.classes["MatchData"]["module"] == true
        || m.world.classes["MatchData"]["super"] != m.world.classes["Object"]["id"]
    {
        return Err("finite substitution MatchData layout changed".into());
    }
    Ok(())
}

fn literal_table_substitute(
    m: &mut Machine, receiver: &Value, name: &str, needle: &Value, literal: Vec<u8>,
    text: Vec<u8>, implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    if m.contracts.is_none()
        || m.world.constant("Object", "Regexp", false)?
            .map(|value| m.world.decode(&value)).transpose()? != Some(Value::Class("Regexp".into()))
    {
        return Ok(None);
    }
    let class = Value::Class("Regexp".into());
    let owner = m.world.owner(&class, &m.state)?;
    if m.world.lookup(&owner, "new", false, true, false, None)?.is_some()
        || m.world.classes["Regexp"]["super"] != m.world.classes["Object"]["id"]
    {
        return Ok(None);
    }
    let Some(source) = escape_literal(m, &class, "escape", &[needle.clone()], false)? else {
        return Ok(None);
    };
    verify(m, "Regexp", "initialize", true)?;
    verify(m, "Regexp", "__host_metadata", true)?;
    verify(m, "String", "index", false)?;
    verify_replacement(m)?;
    verify_table_substitution(m, name, implicit)?;
    let bang = name.ends_with('!');
    verify_substitution_receiver(m, receiver, bang)?;
    let Some(raw) = m.expressions.borrow().literal_bytes(&source) else {
        return Ok(None);
    };
    let Some(shape) = known_metadata(m, raw.clone(), 0) else {
        return Ok(None);
    };
    verify_metadata(m)?;
    let call = shape.check.map(|wire| checked_metadata(m, &source, 0, Some(wire), destination)).transpose()?;
    let (regexp, state) = m.state.allocate("Regexp", "Instance",
        [("@source".into(), source), ("@options".into(), Value::int(0))].into_iter().collect(), vec![]);
    m.state = state;
    let pattern = crate::regexp_finite::Pattern { words: vec![literal.clone()], start: 0, end: 0 };
    let replacements = std::collections::HashMap::from([(literal, text)]);
    if crate::bulk_substitution::enabled() {
        if let Some(bulk) = crate::regexp_finite::bulk(&raw) {
            let Some(Step::Host(next)) = bulk_substitution(
                m, receiver, &regexp, bang, &raw, &bulk.words, &replacements, destination,
            )? else {
                return Err("expected bulk substitution Host continuation".into());
            };
            return Ok(Some(Step::Host(if let Some(mut call) = call {
                call.continue_with = Some(Box::new(crate::host::ContinueWith::Host(next)));
                call
            } else {
                next
            })));
        }
    }
    let table = pattern.replacement_table_with_compact(&replacements, compact_substitution_enabled());
    let Some(mut call) = call else {
        return finish_substitution(m, receiver, &regexp, bang, table, destination);
    };
    let aggregate = substitution_aggregate(m, receiver, table);
    let (_, test) = substitution_start(m, &aggregate);
    call.substitution = Some(Box::new(HostSubstitution {
        test, receiver: receiver.clone(), regexp, bang, output: SubstitutionOutput::Aggregate(aggregate),
        encoding: Encoding::Binary, first_match: false,
    }));
    Ok(Some(Step::Host(call)))
}

fn shared_receiver(m: &Machine, receiver: &Value) -> bool {
    // Use the same identity check when selecting the write path as
    // replace_string_alias uses when committing a private replacement.
    // In particular an iterator parameter still belongs to its Array.
    crate::string_mutability::shared(m, receiver)
}

pub(crate) fn verify_substitution_receiver(m: &Machine, receiver: &Value, bang: bool) -> Result<(), Failure> {
    if bang {
        if !matches!(receiver, Value::Dynamic { .. }) {
            return Err("gsub! requires represented String identity".into());
        }
        crate::string_mutability::check_frozen(m, receiver)?;
        if shared_receiver(m, receiver) {
            return Err("gsub! after String escape needs shared identity".into());
        }
    }
    Ok(())
}

fn bulk_substitution(
    m: &mut Machine, receiver: &Value, regexp: &Value, bang: bool, source: &[u8],
    words: &[Vec<u8>], replacements: &std::collections::HashMap<Vec<u8>, Vec<u8>>, destination: usize,
) -> Result<Option<Step>, Failure> {
    verify_substitution_receiver(m, receiver, bang)?;
    let (table, factor) = crate::bulk_substitution::table(source, words, replacements);
    let mut call = crate::bulk_substitution::prepare(m, receiver, table, factor, destination)?;
    let aggregate = call.result.clone();
    let (_, test) = substitution_start(m, &aggregate);
    call.substitution = Some(Box::new(HostSubstitution {
        test, receiver: receiver.clone(), regexp: regexp.clone(), bang,
        output: SubstitutionOutput::Aggregate(aggregate), encoding: Encoding::Binary, first_match: false,
    }));
    Ok(Some(Step::Host(call)))
}

pub(crate) fn finish_substitution(
    m: &mut Machine, receiver: &Value, regexp: &Value, bang: bool, table: Vec<u8>, destination: usize,
) -> Result<Option<Step>, Failure> {
    verify_substitution_receiver(m, receiver, bang)?;
    let aggregate = substitution_aggregate(m, receiver, table);
    finish_substitution_result(
        m,
        receiver,
        regexp,
        bang,
        aggregate,
        Some(Encoding::Binary),
        destination,
    )
}

fn substitution_aggregate(m: &Machine, receiver: &Value, table: Vec<u8>) -> Value {
    table_aggregate(m, receiver, table, false)
}

pub(crate) fn table_aggregate(m: &Machine, receiver: &Value, table: Vec<u8>, line_start: bool) -> Value {
    m.expressions.borrow_mut().intern(
        Expr::TableSubstitute {
            line_start,
            value: receiver.clone(),
            table: Value::Bytes(table.into()),
        },
        Types::ARRAY,
    )
}

fn substitution_start(m: &Machine, aggregate: &Value) -> (Value, Value) {
    if let Value::Record(key, values) = aggregate {
        if key.as_ref() == "substitution" {
            let start = values[1].clone();
            let known = match start.small() {
                Ok(n) => Value::Bool(n >= 0),
                Err(_) => m.expressions.borrow_mut().apply(
                    PureOp::GreaterEqual,
                    vec![start.clone(), Value::int(0)],
                    Types::BOOL,
                ),
            };
            return (start, known);
        }
    }
    let mut arena = m.expressions.borrow_mut();
    let offset = Scalar::Integer { bytes: 8, signed: true, min: -1, max: 67108864 };
    let start = arena
        .intern(Expr::WireField { value: aggregate.clone(), index: 1, kind: offset.clone() }, Types::INT);
    let test = arena.apply(PureOp::GreaterEqual, vec![start.clone(), Value::int(0)], Types::BOOL);
    (start, test)
}

pub(crate) fn finish_substitution_result(
    m: &mut Machine,
    receiver: &Value,
    regexp: &Value,
    bang: bool,
    aggregate: Value,
    encoding: Option<Encoding>,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    finish_substitution_with_capture(m, receiver, regexp, bang, aggregate, encoding, destination, false)
}

fn ignores_result(m: &Machine, destination: usize) -> bool {
    m.stack.last().is_some_and(|frame| {
        m.register_liveness(frame)
            .is_some_and(|live| live.after.get(frame.pc).is_some_and(|mask| !mask.bit(destination as u64)))
    })
}

fn finish_substitution_with_capture(
    m: &mut Machine,
    receiver: &Value,
    regexp: &Value,
    bang: bool,
    aggregate: Value,
    encoding: Option<Encoding>,
    destination: usize,
    trailing_byte: bool,
) -> Result<Option<Step>, Failure> {
    let (start, test) = substitution_start(m, &aggregate);
    let matched = m.resolve(&test).truth_known();
    // For a private receiver, the table already returns the original bytes
    // when there is no match. If Ruby ignores the return, defer the only
    // observable distinction until a read of the lexical backreference.
    let discard = bang && ignores_result(m, destination);
    if matched.is_none() && bang && !discard {
        return Ok(Some(Step::Refine { value: test, nil_test: false }));
    };
    let frame = m.stack.last().ok_or("substitution frame")?;
    let home = m
        .state
        .object(&frame.frame)?
        .ivars
        .get("backref_owner")
        .cloned()
        .ok_or("substitution lexical owner")?;
    let mut arena = m.expressions.borrow_mut();
    let fields = match &aggregate {
        Value::Record(key, values) if key.as_ref() == "substitution" => Some(values.clone()),
        _ => None,
    };
    let result = if matched == Some(false) && bang {
        Value::Nil
    } else {
        let text = match encoding {
            _ if fields.is_some() => fields.as_ref().unwrap()[0].clone(),
            None => arena.apply(PureOp::ArrayAt, vec![aggregate.clone(), Value::int(0)], Types::BYTES),
            Some(encoding) => {
                let text = arena.intern(
                    Expr::WireField {
                        value: aggregate.clone(),
                        index: 0,
                        kind: Scalar::Bytes { utf8: encoding == Encoding::Utf8 },
                    },
                    Types::BYTES,
                );
                if encoding == Encoding::Ascii {
                    arena.encoded(text, encoding, Types::BYTES)
                } else {
                    text
                }
            }
        };
        if bang {
            text
        } else {
            arena.fresh_copy(text)
        }
    };
    let backref = if matched != Some(false) {
        let end = if let Some(values) = fields {
            values[2].clone()
        } else {
            arena.intern(
                Expr::WireField {
                    value: aggregate,
                    index: 2,
                    kind: Scalar::Integer { bytes: 8, signed: true, min: -1, max: 67108864 },
                },
                Types::INT,
            )
        };
        let original = arena.fresh_copy(receiver.clone());
        m.state.frozen_bytes.insert(original.clone());
        let (pair, mut state) =
            m.state.allocate("Array", "Array", Default::default(), vec![start.clone(), end.clone()]);
        let mut pairs = vec![pair];
        if trailing_byte {
            let capture_start = arena.apply(PureOp::Add, vec![start, Value::int(1)], Types::INT);
            let (capture, next) =
                state.allocate("Array", "Array", Default::default(), vec![capture_start, end]);
            state = next;
            pairs.push(capture);
        }
        let (spans, state) = state.allocate("Array", "Array", Default::default(), pairs);
        let fields =
            [("@regexp".into(), regexp.clone()), ("@string".into(), original), ("@spans".into(), spans)]
                .into_iter()
                .collect();
        let (match_data, state) = state.allocate("MatchData", "Instance", fields, vec![]);
        m.state = state;
        // Non-destructive substitution always returns a new String. Branch on
        // the match only when Ruby observes its lexical backreference.
        if matched.is_none() {
            Value::Record(SUBSTITUTION_BACKREF.into(), vec![test, match_data].into())
        } else {
            match_data
        }
    } else {
        Value::Nil
    };
    drop(arena);
    m.state = m.state.write(&home, "backref", backref)?;
    if bang && matched != Some(false) {
        m.replace_string_alias(receiver, result.clone())?;
    }
    m.reload()?;
    let caller = m.stack.last_mut().ok_or("substitution continuation")?;
    caller.registers[destination] = if discard { Value::Nil } else { result };
    caller.pc += 1;
    Ok(Some(Step::Continue))
}

pub(crate) fn escape_literal(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
) -> Result<Option<Value>, Failure> {
    let [argument] = args else {
        return Ok(None);
    };
    if m.contracts.is_none()
        || !matches!(name, "escape" | "quote")
        || !matches!(receiver, Value::Class(class) if class.as_ref() == "Regexp")
    {
        return Ok(None);
    }
    let Some(bytes) = m.expressions.borrow().literal_bytes(argument) else {
        return Ok(None);
    };
    if !bytes.is_ascii() {
        return Ok(None);
    }
    verify_escape(m, receiver, name, implicit)?;
    let escaped = quote_bytes(&bytes);
    let mut arena = m.expressions.borrow_mut();
    let copy = arena.fresh_copy(Value::Bytes(escaped.into()));
    Ok(Some(arena.encoded(copy, Encoding::Ascii, Types::BYTES)))
}

fn verify_escape(m: &mut Machine, receiver: &Value, name: &str, implicit: bool) -> Result<(), Failure> {
    let owner = m.world.owner(receiver, &m.state)?;
    verify(m, &owner, name, implicit)?;
    for (owner, methods) in [
        (
            "String",
            &["length", "[]", "+", "===", "include?", "ascii_only?"][..],
        ),
        ("Integer", &["<", "+"]),
    ] {
        for method in methods {
            verify(m, owner, method, false)?;
        }
    }
    Ok(())
}

fn quote_bytes(bytes: &[u8]) -> Vec<u8> {
    let mut escaped = Vec::new();
    for &byte in bytes {
        let replacement: &[u8] = match byte {
            b' ' => br"\ ",
            b'\t' => br"\t",
            b'\n' => br"\n",
            b'\r' => br"\r",
            0x0c => br"\f",
            0x0b => br"\v",
            byte => {
                if br"\.^$|?*+()[]{}#-".contains(&byte) {
                    escaped.push(b'\\');
                }
                escaped.push(byte);
                continue;
            }
        };
        escaped.extend_from_slice(replacement);
    }
    escaped
}

pub(crate) fn escape(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let [argument] = args else { return Ok(None) };
    if m.contracts.is_none() || !matches!(name, "escape" | "quote")
        || !matches!(receiver, Value::Class(class) if class.as_ref() == "Regexp")
    {
        return Ok(None);
    }
    if let Some(value) = escape_literal(m, receiver, name, args, implicit)? {
        return returning(m, value, destination);
    }
    verify_escape(m, receiver, name, implicit)?;
    if expr::types(argument) == Some(Types::OPTIONAL_BYTES) {
        return Ok(Some(Step::Refine { value: argument.clone(), nil_test: true }));
    }
    if *argument == Value::Nil {
        return Err(Failure::Ruby(Value::error_with_message(
            "TypeError", Value::text("no implicit conversion of nil into String"),
        )));
    }
    if expr::types(argument) != Some(Types::BYTES) {
        return Ok(None);
    }
    let mode = match crate::string_encoding::resolve_mode(m, argument) {
        Ok(mode) => mode,
        Err(step) => return Ok(Some(step)),
    };
    if mode != Encoding::Binary {
        if let Some(step) = crate::string_encoding::validate_bytes(m, argument)? {
            return Ok(Some(step));
        }
    }
    // Regexp.escape produces US-ASCII for ASCII content. Keep the original
    // encoding otherwise, even for binary input. It never sets a backref.
    let ascii = if crate::branch_facts::ascii_content(m, argument) {
        true
    } else {
        let test = m.expressions.borrow_mut().apply(PureOp::AsciiOnly, vec![argument.clone()], Types::BOOL);
        let Some(result) = crate::branch_facts::known(m, &test) else {
            return Ok(Some(Step::Refine { value: test, nil_test: false }));
        };
        result
    };
    let mut words = Vec::new();
    let mut replacements = std::collections::HashMap::new();
    for byte in 0u8..128 {
        let replacement = quote_bytes(&[byte]);
        if replacement != [byte] {
            words.push(vec![byte]);
            replacements.insert(vec![byte], replacement);
        }
    }
    let pattern = crate::regexp_finite::Pattern { words, start: 0, end: 0 };
    let table = pattern.replacement_table_with_compact(&replacements, false);
    let aggregate = substitution_aggregate(m, argument, table);
    let mut arena = m.expressions.borrow_mut();
    let text = arena.intern(Expr::WireField {
        value: aggregate, index: 0, kind: Scalar::Bytes { utf8: mode != Encoding::Binary },
    }, Types::BYTES);
    let copy = arena.fresh_copy(text);
    let result = if ascii { arena.encoded(copy, Encoding::Ascii, Types::BYTES) } else { copy };
    drop(arena);
    returning(m, result, destination)
}

pub fn finite_match(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
) -> Result<Option<Value>, Failure> {
    if !matches!(name, "=~" | "match?") || *block != Value::Nil {
        return Ok(None);
    }
    let [argument] = args else {
        return Ok(None);
    };
    let (regexp, input) = if matches!(receiver, Value::Local(_)) {
        (receiver, argument)
    } else if name == "=~" {
        (argument, receiver)
    } else {
        return Ok(None);
    };
    let Value::Local(_) = regexp else {
        return Ok(None);
    };
    if crate::expr::types(input) != Some(Types::BYTES) {
        return Ok(None);
    }
    let object = m.state.object(regexp)?;
    if object.class != "Regexp" {
        return Ok(None);
    }
    let arena = m.expressions.borrow();
    if arena.encoding(input) != Some(Encoding::Binary) {
        return Ok(None);
    }
    let Some(source) = object
        .ivars
        .get("@source")
        .and_then(|v| arena.literal_bytes(v))
    else {
        return Ok(None);
    };
    let Some(flags) = object.ivars.get("@options").and_then(|v| v.small().ok()) else {
        return Ok(None);
    };
    drop(arena);
    let Some(pattern) = crate::regexp_finite::parse(&source, flags) else {
        return Ok(None);
    };
    if regexp != receiver {
        verify(m, "String", "=~", implicit)?;
    }
    verify(m, "Regexp", name, false)?;
    if name == "=~" {
        verify(m, "Regexp", "__search", true)?;
        verify(m, "MatchData", "begin", false)?;
        mark_backref(m)?;
    }
    if let Some(text) = m.expressions.borrow().literal_bytes(input).filter(|bytes| bytes.len() <= 4096) {
        let found = pattern.find(&text, 0);
        return Ok(Some(if name == "match?" { Value::Bool(found.is_some()) }
            else { found.map_or(Value::Nil, |(start, _)| Value::int(start as i64)) }));
    }
    let value = m.expressions.borrow_mut().fresh(
        Expr::FiniteMatch {
            value: input.clone(),
            table: Value::Bytes(pattern.table().into()),
            start: pattern.start,
            end: pattern.end,
            spans: false,
        },
        Types::INT.union(Types::NIL),
    );
    if name == "match?" {
        let mut arena = m.expressions.borrow_mut();
        let nil = arena.apply(crate::expr::PureOp::IsNil, vec![value], Types::BOOL);
        return Ok(Some(arena.apply(
            crate::expr::PureOp::Not,
            vec![nil],
            Types::BOOL,
        )));
    }
    Ok(Some(value))
}

pub(crate) fn mark_backref(m: &mut Machine) -> Result<(), Failure> {
    let frame = m.stack.last().ok_or("Regexp frame")?;
    let home = m
        .state
        .object(&frame.frame)?
        .ivars
        .get("backref_owner")
        .ok_or("Regexp lexical owner")?
        .clone();
    // Reading MatchData still requires the general matcher. Preserve the
    // dependency so that such a read refuses rather than returning stale data.
    m.state = m.state.write(
        &home,
        "backref",
        Value::Record(BACKREF.into(), Default::default()),
    )?;
    Ok(())
}
