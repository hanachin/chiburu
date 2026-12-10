//! Admit exact signed Ruby lengths and route negative values through Ruby unwind.
use crate::{
    builtins::Failure,
    expr::{Expr, PureOp, Types},
    machine::Machine,
    value::Value,
};

pub(crate) enum Length {
    Count(Value),
    Branch(Value),
    PositiveOverflow,
    Unsupported,
}

pub(crate) fn checked(m: &Machine, value: &Value) -> Result<Length, Failure> {
    let source = crate::decimal_integer::source(&m.expressions.borrow(), value).cloned();
    let value = if let Some(source) = source {
        // The parser uses i64::MIN only for positive overflow. Every negative
        // nonzero decimal is represented by -1, since read rejects them alike.
        let mut arena = m.expressions.borrow_mut();
        let parsed = arena.intern(Expr::InputLength { value: source }, Types::INT);
        let overflow = arena.apply(
            PureOp::Equal,
            vec![parsed.clone(), Value::int(i64::MIN)],
            Types::BOOL,
        );
        drop(arena);
        match crate::branch_facts::known(m, &overflow) {
            Some(true) => return Ok(Length::PositiveOverflow),
            None => return Ok(Length::Branch(overflow)),
            Some(false) => parsed,
        }
    } else {
        let Some((low, high)) = m.expressions.borrow().integer_interval(value, 64) else {
            return Ok(Length::Unsupported);
        };
        if high < 0 {
            return Err(negative());
        }
        if low < i64::MIN as i128 || high > i64::MAX as i128 {
            return Ok(Length::Unsupported);
        }
        if low >= 0 {
            return Ok(Length::Count(value.clone()));
        }
        value.clone()
    };
    let test = m.expressions.borrow_mut().apply(
        PureOp::Less,
        vec![value.clone(), Value::int(0)],
        Types::BOOL,
    );
    match crate::branch_facts::known(m, &test) {
        Some(false) => Ok(Length::Count(value)),
        None => Ok(Length::Branch(test)),
        Some(true) => Err(negative()),
    }
}

fn negative() -> Failure {
    error("ArgumentError", "negative length")
}

pub(crate) fn positive_overflow() -> Failure {
    error("RangeError", "bignum too big to convert into `long'")
}

fn error(class: &str, message: &str) -> Failure {
    Failure::Ruby(Value::Error {
        class: class.into(),
        message: Box::new(Value::text(message)),
        identity: Box::new(Value::Nil),
        backtrace: Box::new(Value::Nil),
        cause: Box::new(Value::Nil),
        cause_explicit: false,
    })
}
