//! ASCII delimiter classes, with the original split limit and backref rules.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, Expr, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};
use num_traits::ToPrimitive;
use std::rc::Rc;

fn delimiters(pattern: &[u8]) -> Option<(Vec<u8>, u8)> {
    let mut table = vec![0; 256];
    let spaces = pattern.strip_suffix(b" *");
    let pattern = spaces.unwrap_or(pattern);
    // Ruby's whitespace shorthand matches the six ASCII separators.
    // The byte table also works for UTF-8 because no continuation byte
    // can occur in this set. Keep the receiver tag on every field.
    let whitespace = |table: &mut [u8]| {
        for &byte in b" \t\r\n\x0b\x0c" { table[byte as usize] = 1; }
    };
    let repeat = pattern.ends_with(b"]+") || pattern == br"\s+";
    if repeat && spaces.is_some() {
        return None;
    }
    if matches!(pattern, br"\s" | br"\s+") {
        whitespace(&mut table);
    } else if let Some(mut bytes) = pattern
        .strip_prefix(b"[")
        .and_then(|pattern| pattern.strip_suffix(if repeat { &b"]+"[..] } else { &b"]"[..] }))
    {
        if bytes.is_empty() || !bytes.is_ascii() {
            return None;
        }
        while let Some((&byte, rest)) = bytes.split_first() {
            bytes = rest;
            let delimiter = match byte {
                b'\\' => {
                    let (&escaped, rest) = bytes.split_first()?;
                    bytes = rest;
                    match escaped {
                        b's' => { whitespace(&mut table); continue; }
                        b't' => b'\t',
                        b'n' => b'\n',
                        b'r' => b'\r',
                        b'f' => 12,
                        b'v' => 11,
                        b'\\' | b'[' | b']' | b'^' | b'-' => escaped,
                        _ => return None,
                    }
                }
                b'[' | b']' | b'^' | b'-' => return None,
                b'&' if bytes.starts_with(b"&") => return None,
                _ => byte,
            };
            table[delimiter as usize] = 1;
        }
    } else {
        let metacharacters = br".^$*+?{}[]()|\";
        let byte = match pattern {
            [byte] if byte.is_ascii() && !metacharacters.contains(byte) => *byte,
            [b'\\', byte] if spaces.is_some() && metacharacters.contains(byte) => *byte,
            _ => return None,
        };
        table[byte as usize] = 1;
    }
    let delimiter = if repeat {
        2
    } else if spaces.is_some() {
        3
    } else {
        1
    };
    // Short classes can use the bounded byte search also used by literals.
    // Larger classes keep the constant-time membership table.
    let bytes: Vec<_> = table.iter().enumerate().filter_map(|(byte, &member)| {
        (member != 0).then_some(byte as u8)
    }).collect();
    Some((if bytes.len() <= 2 { bytes } else { table }, delimiter))
}

pub(crate) const PENDING: &str = "pending Regexp split match";

pub(crate) fn pending(m: &mut Machine, pattern: &Value, receiver: &Value, spans: Value) -> Value {
    let subject = m.expressions.borrow_mut().fresh_copy(receiver.clone());
    m.state.frozen_bytes.insert(subject.clone());
    Value::Record(PENDING.into(), Rc::new(vec![pattern.clone(), subject, spans]))
}

fn home(m: &Machine) -> Result<Value, Failure> {
    let frame = &m.stack.last().ok_or("Regexp split continuation")?.frame;
    m.state.object(frame)?.ivars.get("backref_owner").cloned()
        .ok_or_else(|| "Regexp split lexical home".into())
}

fn match_data_contract(m: &mut Machine) -> Result<(), Failure> {
    let class = m.world.constant("Object", "MatchData", false)?
        .ok_or("Regexp split MatchData constant")?;
    if m.world.decode(&class)? != Value::Class("MatchData".into())
        || m.world.ancestors("MatchData")?.get(1).map(String::as_str) != Some("Object")
    {
        return Err("Regexp split MatchData layout changed".into());
    }
    Ok(())
}

#[derive(Clone, Debug)]
pub(crate) struct SplitYield {
    receiver: Value,
    block: Value,
}

impl SplitYield {
    pub(crate) fn apply(
        self,
        m: &mut Machine,
        fields: Value,
        destination: usize,
    ) -> Result<Step, Failure> {
        if matches!(&fields, Value::Local(_)) && m.state.object(&fields)?.data.is_empty() {
            return crate::arrays::returning(m, self.receiver, destination)?
                .ok_or("empty split continuation".into());
        }
        crate::host_each::analyze_string_parts(m, "String#split", fields, &self.block, self.receiver, destination)
    }
}

fn deliver(
    m: &mut Machine,
    fields: Value,
    split_yield: Option<SplitYield>,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    match split_yield {
        Some(next) => next.apply(m, fields, destination).map(Some),
        None => {
            crate::arrays::mark_fresh_split(m, &fields, destination);
            crate::arrays::returning(m, fields, destination)
        }
    }
}

fn host_split(
    m: &mut Machine,
    receiver: &Value,
    pattern: &Value,
    source: Value,
    flags: i64,
    limit: i32,
    split_yield: Option<SplitYield>,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let mode = |mode| match mode {
        Encoding::Utf8 => (mode, 0),
        Encoding::Binary => (mode, 4),
        Encoding::Ascii => (mode, 8),
    };
    let (encoding, input_mode) = mode(match crate::heap_strings::replacement_mode(m, receiver)? {
        Some(encoding) => encoding,
        None => match crate::string_encoding::resolve_mode(m, receiver) {
            Ok(encoding) => encoding,
            Err(step) => return Ok(Some(step)),
        },
    });
    if encoding == Encoding::Binary {
        return Err("Regexp split binary input needs a native delimiter".into());
    }
    let (_, source_mode) = match crate::string_encoding::resolve_mode(m, &source) {
        Ok(tag) => mode(tag),
        Err(step) => return Ok(Some(step)),
    };
    let (mut call, fields, spans) = host_state(
        m,
        &[source, Value::int(flags), receiver.clone(), Value::int(i64::from(limit)),
            Value::int(source_mode), Value::int(input_mode)],
        encoding,
        destination,
    )?;
    match_data_contract(m)?;
    let home = home(m)?;
    call.continue_with = Some(Box::new(crate::host::ContinueWith::Backref {
        home,
        value: pending(m, pattern, receiver, spans),
        split_yield,
    }));
    call.result = fields;
    if call.continue_with.as_ref().is_some_and(|continuation| matches!(
        continuation.as_ref(), crate::host::ContinueWith::Backref { split_yield: None, .. }
    )) {
        crate::arrays::mark_fresh_split(m, &call.result, destination);
    }
    Ok(Some(Step::Host(call)))
}

fn verify_split(m: &mut Machine) -> Result<(), Failure> {
    const OWNER: &str = "SingletonClass:Host::Regexp";
    for (owner, name, expected) in [
        ("Object", "Host", "Host"),
        ("Host", "Regexp", "Host::Regexp"),
    ] {
        let constant = m.world.constant(owner, name, false)?
            .ok_or("Regexp split Host constant missing")?;
        if m.world.decode(&constant)? != Value::Class(expected.into()) {
            return Err("Regexp split Host constant rebound".into());
        }
    }
    let Some(contracts) = &mut m.contracts else {
        return Err("Regexp split Host contract unavailable".into());
    };
    for name in ["split_state", "split"] {
        contracts.source_method(&mut m.world, OWNER, name)?;
    }
    for (owner, method) in [("Array", "map"), ("Hash", "[]")] {
        verify(m, owner, method, false)?;
    }
    if m.world.lookup(OWNER, "__wit_split", true, true, false, None)?.is_some() {
        return Err("Regexp split Host primitive overridden".into());
    }
    Ok(())
}

pub(crate) fn split_state(
    m: &mut Machine, args: &[Value], destination: usize,
) -> Result<Step, Failure> {
    let [source, flags, input, limit, source_mode, input_mode] = args else {
        return Err("split Host arity".into());
    };
    let static_int61 = |value: &Value| value.small().is_ok_and(|n| (-(1i64 << 60)..(1i64 << 60)).contains(&n));
    if expr::types(source) != Some(Types::BYTES) || expr::types(input) != Some(Types::BYTES)
        || ![flags, limit, source_mode, input_mode].into_iter().all(static_int61)
    {
        return Err("split Host requires byte strings and static int61 arguments".into());
    }
    // The split facade describes the returned fields with the explicit input
    // mode. It may differ from the Ruby String's original encoding.
    let encoding = if input_mode.small()? == Encoding::Ascii as i64 {
        Encoding::Ascii
    } else {
        Encoding::Utf8
    };
    let (mut call, fields, spans) = host_state(m, args, encoding, destination)?;
    let (result, state) = m.state.allocate("Array", "Array", Default::default(), vec![fields, spans]);
    m.state = state;
    call.result = result;
    Ok(Step::Host(call))
}

fn host_state(
    m: &mut Machine, args: &[Value], encoding: Encoding, destination: usize,
) -> Result<(crate::host::Invocation, Value, Value), Failure> {
    verify_split(m)?;
    let call = crate::host::prepare(
        m, &Value::Class("Host::Regexp".into()), "__wit_split", args, true, &Value::Nil, destination,
    )?.ok_or("Regexp split Host primitive missing")?;
    let [fields, spans] = call.outputs.as_slice() else {
        return Err("Regexp split Host result layout changed".into());
    };
    let (fields, spans) = {
        let mut arena = m.expressions.borrow_mut();
        let fields = arena.fresh(Expr::SplitFields {
            value: fields.value.clone(), encoding,
        }, Types::ARRAY);
        let spans = arena.fresh(Expr::SpanPairs {
            value: spans.value.clone(), captureless: false, capture_origin: None, capture_alphabets: None,
        }, Types::ARRAY.union(Types::NIL));
        (fields, spans)
    };
    Ok((call, fields, spans))
}

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some(pattern) = args.first() else {
        return Ok(None);
    };
    if m.world.owner(pattern, &m.state)? != "Regexp" {
        return Ok(None);
    }
    let split_yield = (*block != Value::Nil).then(|| SplitYield {
        receiver: receiver.clone(),
        block: block.clone(),
    });
    verify(m, "String", "split", implicit)?;
    if split_yield.is_some() {
        verify(m, "String", "__core_block_given", true)?;
        verify(m, "Array", "length", true)?;
        verify(m, "Array", "[]", true)?;
    }
    for helper in ["__core_ruby_string_split", "__core_string_split_regexp", "empty?"] {
        verify(m, "String", helper, true)?;
    }
    verify(m, "Integer", "__to_int", false)?;
    let limit = match args {
        [_] => 0,
        [_, Value::Integer(limit)] => limit.to_i32().ok_or_else(|| {
            let direction = if limit.sign() == num_bigint::Sign::Minus { "small" } else { "big" };
            Failure::Ruby(Value::Error {
                class: "RangeError".into(),
                message: Box::new(Value::text(&format!("integer {limit} too {direction} to convert to 'int'"))),
                identity: Box::new(Value::Nil),
                backtrace: Box::new(Value::Nil),
                cause: Box::new(Value::Nil),
                cause_explicit: false,
            })
        })?,
        _ => return Err("Regexp split arity/limit".into()),
    };
    if limit == 1 {
        verify(m, "String", "dup", true)?;
        let value = m.expressions.borrow_mut().fresh(Expr::Split {
            value: receiver.clone(), separator: Value::text(""), limit, delimiter: 0,
        }, Types::ARRAY);
        return deliver(m, value, split_yield, destination);
    }

    let source = m.read_ivar(pattern, "@source")?;
    let source = m.materialize(&source)?;
    let flags = m.read_ivar(pattern, "@options")?.small()?;
    if let Some(step) = crate::string_encoding::validate_bytes(m, receiver)? {
        return Ok(Some(step));
    }
    let charset = {
        let arena = m.expressions.borrow();
        arena.literal_bytes(&source)
            .filter(|_| matches!(flags, 0 | 32))
            .filter(|_| matches!(arena.encoding(&source), Some(Encoding::Utf8 | Encoding::Ascii)))
            .and_then(|source| delimiters(&source))
    };
    let home = home(m)?;
    if let Some((table, delimiter)) = charset {
        // Every supported class consumes a delimiter, even in the repeat
        // and trailing-space forms. A miss yields one independent String.
        let misses = |bytes: Rc<Vec<u8>>| !bytes.is_empty() && bytes.iter().all(|&byte| {
            if table.len() <= 2 { !table.contains(&byte) } else { table[byte as usize] == 0 }
        });
        if split_yield.is_none() && crate::request_environment::known_ascii(m, receiver).is_some_and(misses) {
            if limit > 1 { match_data_contract(m)?; }
            m.state = m.state.write(&home, "backref", Value::Nil)?;
            let item = m.expressions.borrow_mut().fresh_copy(receiver.clone());
            let (item, action) = match crate::predicate_values::capture(m, &item)? {
                Some((saved, action)) => (saved, Some(action)),
                None => (item, None),
            };
            let (array, state) = m.state.allocate("Array", "Array", Default::default(), vec![item]);
            m.state = state;
            return crate::arrays::returning_with_action(m, array, destination, action);
        }
        let value = m.expressions.borrow_mut().fresh(Expr::Split {
            value: receiver.clone(), separator: Value::Bytes(table.into()), limit, delimiter,
        }, Types::ARRAY);
        // A block split already evaluates its source at iterator entry.
        // For an ordinary return, let the Array and its match span refer
        // to the same computation at the source send.
        let saved = if split_yield.is_none() {
            crate::predicate_values::capture_split(m, &value)?
        } else {
            None
        };
        let (value, action) = match saved {
            Some((value, action)) => (value, Some(action)),
            None => (value, None),
        };
        let backref = if limit > 1 {
            match_data_contract(m)?;
            let spans = m.expressions.borrow_mut().fresh(Expr::SplitSpans { value: value.clone() },
                Types::ARRAY.union(Types::NIL));
            pending(m, pattern, receiver, spans)
        } else {
            Value::Nil
        };
        m.state = m.state.write(&home, "backref", backref)?;
        if let Some(action) = action {
            crate::arrays::mark_fresh_split(m, &value, destination);
            return crate::arrays::returning_with_action(m, value, destination, Some(action));
        }
        return deliver(m, value, split_yield, destination);
    }

    let empty = {
        let mut arena = m.expressions.borrow_mut();
        if let Some(bytes) = arena.literal_bytes(receiver) {
            Value::Bool(bytes.is_empty())
        } else {
            arena.apply(PureOp::Empty, vec![receiver.clone()], Types::BOOL)
        }
    };
    match crate::branch_facts::known(m, &empty) {
        Some(false) => host_split(m, receiver, pattern, source, flags, limit, split_yield, destination),
        Some(true) => {
            let (array, state) = m.state.allocate("Array", "Array", Default::default(), vec![]);
            m.state = state.write(&home, "backref", Value::Nil)?;
            deliver(m, array, split_yield, destination)
        }
        None => Ok(Some(Step::Refine { value: empty, nil_test: false })),
    }
}
