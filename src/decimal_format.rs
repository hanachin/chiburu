//! Format source-known decimal fields using the checked integer and String operations.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, PureOp, Types},
    integer_limits::{range_error, MAXIMUM, MINIMUM},
    machine::{Completion, Machine, Step},
    value::Value,
};

pub(crate) fn format_entry(
    m: &mut Machine,
    owner: &str,
    name: &str,
    receiver: &Value,
    args: &[Value],
    implicit: bool,
) -> Result<Option<(u64, &'static str)>, Failure> {
    let (entry, format) = match (owner, name, args) {
        ("String", "%", [_]) => ("String#%", receiver),
        (_, "__sprintf", [format, ..]) => ("Object#__sprintf", format),
        (_, "sprintf", [format, ..]) => ("Object#sprintf", format),
        (_, "format", [format, ..]) => ("Object#format", format),
        _ => return Ok(None),
    };
    let format = m.expressions.borrow().literal_bytes(format);
    let Some([b'%', digits @ .., b'd' | b'i' | b'u']) = format.as_deref() else {
        return Ok(None);
    };
    if digits.len() > 3 || !digits.iter().all(u8::is_ascii_digit) {
        return Ok(None);
    }
    let width = digits
        .iter()
        .fold(0u16, |width, digit| width * 10 + u16::from(digit - b'0'));
    let Some(rid) = m.world.snapshot["core_methods"][entry]
        .as_u64()
        .filter(|_| width <= 64)
    else {
        return Ok(None);
    };
    verify(m, owner, name, implicit)?;
    Ok(Some((rid, entry)))
}

pub(crate) fn integer_argument(
    m: &mut Machine,
    owner: &str,
    value: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if expr::types(value) != Some(Types::INT)
        || m.stack.last().and_then(|frame| frame.entry.as_deref()) != Some("Object#__sprintf")
    {
        return Ok(None);
    }
    let Some(rid) = m.world.snapshot["core_methods"]["Object#Integer"].as_u64() else {
        return Ok(None);
    };
    for name in ["Integer", "String"] {
        if m.world.resolve_constant(rid, name, None).ok() != Some(Value::Class(name.into())) {
            return Ok(None);
        }
    }
    verify(m, owner, "Integer", implicit)?;
    crate::arrays::returning(m, value.clone(), destination)
}

pub(crate) fn float_decimal(
    m: &mut Machine, owner: &str, receiver: &Value, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    use num_traits::ToPrimitive;
    let number = match receiver {
        Value::Float(bits) => f64::from_bits(*bits),
        Value::Integer(number) => number.to_f64().ok_or("decimal field needs a finite Float")?,
        _ => return Ok(None),
    };
    verify(m, owner, "__vm_float_decimal", implicit)?;
    let [precision, mode] = args else {
        return Err(crate::exceptions::wrong_arguments(args.len(), 2));
    };
    let precision = precision.small().ok().filter(|p| (0..=1024).contains(p))
        .ok_or("decimal field exceeds static precision budget")? as usize;
    if !number.is_finite() { return Err("decimal field needs a finite number".into()); }
    let magnitude = number.abs();
    let (mut digits, mut exponent) = if mode.small()? == 0 {
        let text = format!("{magnitude:.precision$}");
        let point = text.find('.').unwrap_or(text.len());
        let digits = text.replace('.', "");
        let first = digits.bytes().position(|b| b != b'0').unwrap_or(digits.len() - 1);
        (digits[first..].to_owned(), point as i64 - first as i64 - 1)
    } else {
        let text = format!("{magnitude:.precision$e}");
        let (mantissa, exponent) = text.split_once('e').ok_or("scientific decimal exponent missing")?;
        (mantissa.replace('.', ""), exponent.parse().map_err(|_| "invalid decimal exponent")?)
    };
    if magnitude == 0.0 { exponent = 0; }
    let significant = digits.trim_end_matches('0').len().max(1);
    digits.truncate(significant);
    let text = m.expressions.borrow_mut().fresh_copy(Value::text(&digits));
    let fields = crate::method_value::array(m, vec![text, Value::int(exponent)]);
    crate::arrays::returning(m, fields, destination)
}

pub(crate) fn send(
    m: &mut Machine,
    owner: &str,
    args: &[Value],
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let [value, kind, width, precision, flags] = args else {
        return Ok(None);
    };
    let Ok(width @ 0..=64) = width.small() else {
        return Ok(None);
    };
    let Ok(flags @ (0 | 8)) = flags.small() else {
        return Ok(None);
    };
    if !matches!(kind.small(), Ok(100 | 105 | 117)) || precision.small() != Ok(-1) {
        return Ok(None);
    }
    let bounds = match value {
        Value::Integer(_) => None,
        Value::Dynamic {
            types: Types::INT, ..
        } => {
            let bounds = m.expressions.borrow().integer_interval(value, 64);
            let Some(bounds) = bounds.filter(|(low, high)| *low >= MINIMUM && *high <= MAXIMUM)
            else {
                return Ok(None);
            };
            Some(bounds)
        }
        _ => return Ok(None),
    };

    verify(m, owner, "__vm_format_field", implicit)?;
    for selector in ["<", "abs", "to_s", "-@"] {
        verify(m, "Integer", selector, false)?;
    }
    crate::string_padding::verify_padding(m, "rjust", false)?;
    if let Value::Integer(number) = value {
        for selector in [">", "==", "!=", "&"] {
            verify(m, "Integer", selector, false)?;
        }
        if !value
            .small()
            .is_ok_and(|n| (MINIMUM < i128::from(n)) && i128::from(n) <= MAXIMUM)
        {
            return Err("integer formatting range needs wider representation".into());
        }
        let text = number.to_string();
        let length = (width as usize).saturating_sub(text.len());
        let text = if flags == 0 {
            " ".repeat(length) + &text
        } else if let Some(digits) = text.strip_prefix('-') {
            String::from("-") + &"0".repeat(length) + digits
        } else {
            "0".repeat(length) + &text
        };
        let result = m.expressions.borrow_mut().fresh_copy(Value::text(&text));
        return crate::arrays::returning(m, result, destination);
    }
    let (low, high) = bounds.expect("dynamic decimal field bounds");
    if high == MINIMUM {
        return Err(Failure::Ruby(range_error()));
    }
    let mut arena = m.expressions.borrow_mut();
    let pad = |width, pad| PureOp::Pad {
        width,
        pad,
        right: false,
    };
    let width = width as u16;
    let result = if flags == 0 || width == 0 {
        let text = arena.apply(PureOp::ToString, vec![value.clone()], Types::BYTES);
        let text = arena.apply(PureOp::Concat, vec![Value::text(""), text], Types::BYTES);
        arena.apply(pad(width, b' '), vec![text], Types::BYTES)
    } else {
        let magnitude = arena.apply(
            PureOp::Absolute,
            vec![value.clone(), Value::int(0)],
            Types::INT,
        );
        let digits = arena.apply(PureOp::ToString, vec![magnitude], Types::BYTES);
        let positive = arena.apply(pad(width, b'0'), vec![digits.clone()], Types::BYTES);
        let positive = arena.apply(
            PureOp::Concat,
            vec![Value::text(""), positive],
            Types::BYTES,
        );
        let negative = arena.apply(pad(width - 1, b'0'), vec![digits], Types::BYTES);
        let negative = arena.apply(
            PureOp::Concat,
            vec![Value::text("-"), negative],
            Types::BYTES,
        );
        let sign = arena.apply(
            PureOp::Less,
            vec![value.clone(), Value::int(0)],
            Types::BOOL,
        );
        match sign {
            Value::Bool(true) => negative,
            Value::Bool(false) => positive,
            _ => arena.select(sign, negative, positive)?,
        }
    };
    if low == MINIMUM {
        let test = arena.apply(
            PureOp::Greater,
            vec![value.clone(), Value::int(MINIMUM as i64)],
            Types::BOOL,
        );
        return Ok(Some(Step::Checked {
            success_alias: None,
            test,
            result,
            failure: Completion::Raise(range_error()),
            destination,
        }));
    }
    drop(arena);
    crate::arrays::returning(m, result, destination)
}
