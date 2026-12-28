//! A clock read is an effect. Keep each binary64 value as one immutable
//! payload across Ruby calls, captures and deferred response-body close.
use crate::{
    builtins::Failure,
    dynamic::verify,
    host,
    machine::{Machine, Step},
    value::Value,
};

pub(crate) const BINARY64: &str = "binary64";
fn invoke(
    m: &mut Machine,
    name: &str,
    args: &[Value],
    dest: usize,
    float: bool,
) -> Result<Step, Failure> {
    let mut call = host::prepare(
        m,
        &Value::Class("Process".into()),
        name,
        args,
        true,
        &Value::Nil,
        dest,
    )?
    .ok_or("missing process clock primitive")?;
    if float {
        call.result = Value::Record(BINARY64.into(), vec![call.result].into());
    }
    Ok(Step::Host(call))
}

pub(crate) fn read(
    m: &mut Machine,
    owner: &str,
    args: &[Value],
    implicit: bool,
    dest: usize,
) -> Result<Step, Failure> {
    let class = m
        .world
        .classes
        .get("Process")
        .ok_or("missing Process module")?;
    if class["builtin"] != true
        || !class["native_methods"]
            .as_array()
            .is_some_and(|methods| methods.iter().any(|method| method == "clock_gettime"))
    {
        return Err("Process.clock_gettime requires the initialized native method".into());
    }
    verify(m, owner, "clock_gettime", implicit)?;
    let (clock, unit) = match args {
        [clock] => (clock, "float_second"),
        [clock, Value::Symbol(unit)] => (clock, unit.as_ref()),
        _ => return Err("clock_gettime needs a known clock and optional unit".into()),
    };
    let mut id = |name| -> Result<Value, Failure> {
        let entry = m
            .world
            .constant("Process", name, true)?
            .ok_or("missing clock ID")?;
        Ok(m.world.decode(&entry)?)
    };
    let realtime = if *clock == id("CLOCK_MONOTONIC")? {
        false
    } else if *clock == id("CLOCK_REALTIME")? {
        true
    } else {
        return Err("unsupported Process clock ID".into());
    };
    let scale = match unit {
        "float_second" | "second" => 1,
        "float_millisecond" | "millisecond" => 1000,
        "float_microsecond" | "microsecond" => 1_000_000,
        "nanosecond" if !realtime => 1_000_000_000,
        "nanosecond" => return Err("realtime nanoseconds exceed the runtime integer range".into()),
        _ => return Err(Failure::Ruby(Value::error("ArgumentError"))),
    };
    let float = unit.starts_with("float_");
    invoke(
        m,
        if float {
            "__wit_seconds"
        } else {
            "__wit_ticks"
        },
        &[Value::Bool(realtime), Value::int(scale)],
        dest,
        float,
    )
}

fn payload(value: &Value) -> Option<Value> {
    match value {
        Value::Record(kind, fields) if kind.as_ref() == BINARY64 => fields.first().cloned(),
        _ => None,
    }
}

fn operand(value: &Value) -> Option<Value> {
    let bits = match value {
        Value::Float(bits) => *bits,
        Value::Integer(_) => (value.small().ok()? as f64).to_bits(),
        _ => return payload(value),
    };
    Some(Value::Bytes(bits.to_le_bytes().to_vec().into()))
}

pub(crate) fn send(
    m: &mut Machine,
    owner: &str,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
    dest: usize,
) -> Result<Option<Step>, Failure> {
    if !m.building_graph() {
        return Ok(None);
    }
    match (name, args) {
        ("Float", [value]) if payload(value).is_some() => {
            verify(m, owner, name, implicit)?;
            return crate::arrays::returning(m, value.clone(), dest);
        }
        ("__vm_format_field", [value, kind, width, precision, flags])
            if payload(value).is_some() && matches!(kind.small(), Ok(102 | 70)) =>
        {
            let (Ok(w @ 0..=1024), Ok(p @ -1..=1024), Ok(f @ 0..=31)) =
                (width.small(), precision.small(), flags.small())
            else {
                return Err("dynamic Float format exceeds static field budget".into());
            };
            verify(m, owner, name, implicit)?;
            return invoke(
                m,
                "__wit_fixed",
                &[
                    payload(value).unwrap(),
                    Value::int(if p == -1 { 6 } else { p }),
                    Value::int(w),
                    Value::int(f),
                ],
                dest,
                false,
            )
            .map(Some);
        }
        ("to_f", []) if payload(receiver).is_some() => {
            verify(m, owner, name, implicit)?;
            return crate::arrays::returning(m, receiver.clone(), dest);
        }
        ("to_s" | "inspect" | "to_i" | "to_int", []) if payload(receiver).is_some() => {
            verify(m, owner, name, implicit)?;
            let op = if matches!(name, "to_s" | "inspect") {
                "__wit_display"
            } else {
                "__wit_integer"
            };
            return invoke(m, op, &[payload(receiver).unwrap()], dest, false).map(Some);
        }
        (op @ ("+" | "-" | "*" | "/" | "==" | "!=" | ">" | ">=" | "<" | "<="), [rhs])
            if payload(receiver).is_some() || payload(rhs).is_some() =>
        {
            let (Some(left), Some(right)) = (operand(receiver), operand(rhs)) else {
                return Ok(None);
            };
            verify(m, owner, name, implicit)?;
            let float = matches!(op, "+" | "-" | "*" | "/");
            return invoke(
                m,
                if float {
                    "__wit_calculate"
                } else {
                    "__wit_compare"
                },
                &[Value::text(op), left, right],
                dest,
                float,
            )
            .map(Some);
        }
        _ => {}
    }
    Ok(None)
}
