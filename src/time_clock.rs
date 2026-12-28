//! The pinned Time facade uses the typed clock and timezone Host operations.
use crate::{
    builtins::Failure,
    expr::{self, Expr, Types},
    host::{self, Invocation, Scalar},
    machine::{Call, Machine, Step},
    value::Value,
};

const TIME_OWNER: &str = "SingletonClass:Time";

fn primitive(
    m: &mut Machine,
    selector: &str,
    args: &[Value],
    dest: usize,
) -> Result<Invocation, Failure> {
    crate::timestamp_host::invoke(m, crate::timestamp_lower::OWNER, selector, args, dest)
}

fn verify(m: &mut Machine, dependencies: &[(&str, &[&str])]) -> bool {
    let Some(contracts) = &mut m.contracts else {
        return false;
    };
    for (owner, selectors) in dependencies {
        for selector in *selectors {
            if contracts
                .intrinsic(
                    &mut m.world,
                    owner,
                    selector,
                    *owner == TIME_OWNER || selector.starts_with("__"),
                )
                .is_err()
            {
                return false;
            }
        }
    }
    true
}

fn lexical(m: &mut Machine, method: &str, constant: &str) -> bool {
    let Some(rid) = m.world.snapshot["core_methods"][method].as_u64() else {
        return false;
    };
    m.world.resolve_constant(rid, constant, None) == Ok(Value::Class(constant.into()))
}

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if !m.building_graph() {
        return Ok(None);
    }
    if *receiver == Value::Class("Time".into()) {
        return match (name, args) {
            ("now", []) => now(m, implicit, destination),
            ("__local_epoch", [_, _, _, _, _, _])
                if implicit && args.iter().all(|value| expr::types(value) == Some(Types::INT))
                    && m.world.lookup(TIME_OWNER, name, true, true, false, None)?.is_none() =>
            {
                Ok(Some(Step::Host(primitive(m, "local-epoch", args, destination)?)))
            }
            ("__local_offset" | "__local_dst", [seconds])
                if expr::types(seconds) == Some(Types::INT)
                    && m.world
                        .lookup(TIME_OWNER, name, implicit, true, false, None)?
                        .is_none() =>
            {
                let primitive_name = if name == "__local_offset" {
                    "local-offset"
                } else {
                    "local-dst"
                };
                Ok(Some(Step::Host(primitive(
                    m,
                    primitive_name,
                    args,
                    destination,
                )?)))
            }
            _ => Ok(None),
        };
    }
    if matches!(receiver, Value::Local(_)) && m.world.owner(receiver, &m.state)? == "Time" {
        match (name, args) {
            ("strftime", [format]) => {
                let incompatible = match format {
                    Value::Nil => Some("nil"),
                    Value::Bool(true) => Some("true"),
                    Value::Bool(false) => Some("false"),
                    Value::Integer(_) | Value::Dynamic { types: Types::INT, .. } => Some("Integer"),
                    Value::Float(_) => Some("Float"),
                    Value::Symbol(_) => Some("Symbol"),
                    _ => None,
                };
                if let Some(class) = incompatible {
                    crate::dynamic::verify(m, "Time", name, implicit)?;
                    return Err(Failure::Ruby(Value::error_with_message(
                        "TypeError", Value::text(&format!("{class} cannot be converted to String")),
                    )));
                }
                return format_time(m, receiver, format, destination);
            }
            ("to_i" | "tv_sec" | "nsec" | "tv_nsec" | "utc?" | "gmt?", []) => {
                crate::dynamic::verify(m, "Time", name, implicit)?;
                let field = match name {
                    "to_i" | "tv_sec" => "@seconds",
                    "nsec" | "tv_nsec" => "@nanos",
                    _ => "@utc",
                };
                let value = m.read_ivar(receiver, field)?;
                return returning(m, value, destination);
            }
            _ => {}
        }
    }
    Ok(None)
}

/// Use the captured Ruby facade for calendar arithmetic and formatting. Every
/// call is checked against its original method and uses regular Ruby dispatch.
pub(crate) fn body(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value],
    block: &Value, keywords: &[(Value, Value)], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    if !matches!(owner, "Time" | TIME_OWNER) {
        return Ok(None);
    }
    let entry = format!("{owner}#{name}");
    let Some(rid) = m.world.snapshot["core_methods"][&entry].as_u64() else {
        return Ok(None);
    };
    crate::dynamic::verify(m, owner, name, implicit)?;
    Ok(Some(Step::Call(Call {
        rid, receiver: receiver.clone(), args: args.to_vec(), closure: Value::Nil,
        block: block.clone(), entry: Some(entry), keywords: keywords.to_vec(), destination,
    })))
}

fn now(m: &mut Machine, implicit: bool, destination: usize) -> Result<Option<Step>, Failure> {
    if crate::dynamic::verify(m, TIME_OWNER, "now", implicit).is_err()
        || m.world
            .lookup(TIME_OWNER, "__clock_millis", true, true, false, None)?
            .is_some()
        || !verify(
            m,
            &[
                (TIME_OWNER, &["at", "__number", "__offset"]),
                (
                    "Float",
                    &[
                        "/",
                        "-",
                        "*",
                        "floor",
                        "round",
                        "finite?",
                        "respond_to?",
                        "__core_type",
                        "is_a?",
                    ],
                ),
                ("Integer", &["*", "+", "<", ">", "==", "round", "div", "%"]),
                ("Array", &["size", "length", "empty?", "[]", "each"]),
                ("Hash", &["each_key", "keys", "[]"]),
                ("NilClass", &["__core_nil", "nil?", "=="]),
                ("Symbol", &["===", "=="]),
                ("TrueClass", &["!"]),
            ],
        )
        || !m.world.constant("Object", "Time", false)?
            .is_some_and(|value| m.world.decode(&value) == Ok(Value::Class("Time".into())))
        || !lexical(m, "SingletonClass:Time#__number", "Numeric")
        || !lexical(m, "SingletonClass:Time#at", "Time")
    {
        return Ok(None);
    }
    let mut call = primitive(m, "now", &[], destination)?;
    let [seconds, nanoseconds] = &mut call.outputs[..] else {
        return Err("timestamp Host schema changed".into());
    };
    let Scalar::Integer { min, max, .. } = &mut seconds.kind else {
        return Err("timestamp seconds schema changed".into());
    };
    *min = -crate::timestamp_lower::CALENDAR_LIMIT;
    *max = crate::timestamp_lower::CALENDAR_LIMIT;
    {
        // The decoder rejects out-of-calendar replies on every backend.
        // Give the symbolic result exactly the bounds checked by that edge.
        let Value::Dynamic { id, .. } = &seconds.value else {
            return Err("timestamp seconds slot".into());
        };
        let mut arena = m.expressions.borrow_mut();
        let Expr::HostSlot { kind, .. } = &mut arena.nodes[id.0 as usize] else {
            return Err("timestamp seconds slot".into());
        };
        *kind = seconds.kind.clone();
    }
    if !verify(m, &[(TIME_OWNER, &["__make", "allocate"]), ("Time", &["__set", "__send__"])]) {
        let args = vec![seconds.value.clone(), nanoseconds.value.clone(), Value::Nil, Value::Bool(false)];
        let next = m.call(Value::Class("Time".into()), "__make", args, Value::Nil, true, vec![], destination)?;
        let Step::Call(next) = next else {
            return Err("Time constructor needs a Ruby continuation".into());
        };
        call.continue_with = Some(Box::new(host::ContinueWith::Call(next)));
        return Ok(Some(Step::Host(call)));
    }
    let fields = [
        ("@seconds".into(), seconds.value.clone()),
        ("@nanos".into(), nanoseconds.value.clone()),
        ("@offset".into(), Value::Nil),
        ("@utc".into(), Value::Bool(false)),
    ]
    .into_iter()
    .collect();
    let (value, state) = m.state.allocate("Time", "Instance", fields, vec![]);
    m.state = state;
    call.result = value;
    Ok(Some(Step::Host(call)))
}

// Use the captured month names, and the same offset lookup as the
// normal facade. A literal format is data, never executable JS.
fn calendar_fields(
    m: &mut Machine,
    receiver: &Value,
    format: &Value,
    dest: usize,
) -> Result<Option<Step>, Failure> {
    let Some(bytes) = m.expressions.borrow().literal_bytes(format) else { return Ok(None) };
    if bytes.len() > 128 || !bytes.is_ascii() || !bytes.contains(&b'%') {
        return Ok(None);
    }
    let mut fields = bytes.iter();
    let mut names = false;
    while let Some(c) = fields.next() {
        if *c != b'%' {
            continue;
        }
        match fields.next() {
            Some(b'Y' | b'm' | b'd' | b'H' | b'M' | b'S' | b'z' | b'%') => {}
            Some(b'b' | b'h') => names = true,
            _ => return Ok(None),
        }
    }
    if !verify(
        m,
        &[
            ("Time", &["strftime", "__fields", "utc_offset", "__zone_text", "__pad"]),
            (TIME_OWNER, &["__days"]),
            ("String", &["__to_str", "size", "[]", "==", ">=", "<=", "include?", "+", "rjust"]),
            ("Integer", &["div", "%", "to_s", "+", "-", "*", "<", "<=", "abs"]),
            ("Array", &["[]"]),
        ],
    ) || !lexical(m, "Time#__fields", "Time")
    {
        return Ok(None);
    }
    let seconds = m.read_ivar(receiver, "@seconds")?;
    let offset = m.read_ivar(receiver, "@offset")?;
    let limit = i128::from(crate::timestamp_lower::CALENDAR_LIMIT);
    if offset != Value::Nil
        || !m
            .expressions
            .borrow()
            .integer_interval(&seconds, 64)
            .is_some_and(|(lo, hi)| lo >= -limit && hi <= limit)
        || m.world.lookup(TIME_OWNER, "__local_offset", true, true, false, None)?.is_some()
    {
        return Ok(None);
    }
    let mut months = vec![];
    if names {
        let Some(rid) = m.world.snapshot["core_methods"]["Time#strftime"].as_u64() else { return Ok(None) };
        let Ok(value) = m.world.resolve_constant(rid, "MONTHS", None) else { return Ok(None) };
        let value = m.materialize(&value)?;
        let Ok(items) = crate::saved::activation_collection(&m.state, &m.world, &value, "Array", true) else {
            return Ok(None);
        };
        let entries = items.data.clone();
        if entries.len() != 12 {
            return Ok(None);
        }
        for item in entries {
            let item = m.materialize(&item)?;
            let Some(name) = m.expressions.borrow().literal_bytes(&item) else { return Ok(None) };
            if !name.is_ascii() || name.len() < 3 {
                return Ok(None);
            }
            months.extend_from_slice(&name[..3]);
        }
    }
    let mut zone = primitive(m, "local-offset", std::slice::from_ref(&seconds), dest)?;
    let args = [seconds, zone.result.clone(), format.clone(), Value::Bytes(months.into())];
    let calendar =
        host::prepare(m, &Value::Class("Process".into()), "__wit_calendar", &args, true, &Value::Nil, dest)?
            .ok_or("missing calendar service")?;
    zone.continue_with = Some(Box::new(host::ContinueWith::Host(calendar)));
    Ok(Some(Step::Host(zone)))
}

fn format_time(
    m: &mut Machine,
    receiver: &Value,
    format: &Value,
    dest: usize,
) -> Result<Option<Step>, Failure> {
    let literal = m.expressions.borrow().literal_bytes(format);
    let separator = match literal.as_deref() {
        Some(b"%Y-%m-%d %H:%M:%S") => b' ',
        Some(b"%Y-%m-%dT%H:%M:%S") => b'T',
        _ => return calendar_fields(m, receiver, format, dest),
    };
    if !matches!(receiver, Value::Local(_))
        || !verify(
            m,
            &[
                ("Time", &["strftime", "__fields", "utc_offset"]),
                (TIME_OWNER, &["__days"]),
                (
                    "String",
                    &[
                        "__to_str", "size", "[]", "==", ">=", "<=", "include?", "+", "rjust",
                    ],
                ),
                ("Integer", &["div", "%", "to_s", "+", "-", "*", "<", "<="]),
                ("Array", &["[]"]),
            ],
        )
        || !lexical(m, "Time#__fields", "Time")
    {
        return Ok(None);
    }
    let seconds = m.read_ivar(receiver, "@seconds")?;
    let offset = m.read_ivar(receiver, "@offset")?;
    let seconds_bounds = m
        .expressions
        .borrow()
        .integer_interval(&seconds, 64)
        .filter(|&(low, high)| low >= -(1 << 60) && high < 1 << 60);
    let Some((low, high)) = seconds_bounds else {
        return Ok(None);
    };
    let (min_offset, max_offset) = offset.small().map_or((-86_399, 86_399), |value| (value, value));
    let use_vm = crate::time_vm_format::enabled()
        && low + i128::from(min_offset) >= -(1 << 60)
        && high + i128::from(max_offset) < 1 << 60
        && crate::admission::validate_singleton(&m.world, TIME_OWNER).is_ok()
        && verify(m, &[
            (TIME_OWNER, &["__make", "allocate"]),
            ("Time", &["__set", "__send__"]),
            ("String", &["!=", "===", "*", "empty?", "length", "dup"]),
            ("Integer", &["__to_int", "/", "=="]),
        ])
        && crate::dynamic::verify(m, "String", "initialize_copy", true).is_ok();
    if offset == Value::Nil {
        if m.world
            .lookup(TIME_OWNER, "__local_offset", true, true, false, None)?
            .is_some()
        {
            return Ok(None);
        }
        let mut call = primitive(
            m,
            "local-offset",
            std::slice::from_ref(&seconds),
            dest,
        )?;
        if use_vm {
            // Pass the resolved offset to the VM. The clock and timezone
            // operations remain in the AOT graph and run only once.
            let format = crate::time_vm_format::invoke(m, seconds, call.result.clone(), separator, dest)?;
            call.continue_with = Some(Box::new(host::ContinueWith::Host(format)));
        } else {
            call.result = expression(m, seconds, call.result, separator);
        }
        return Ok(Some(Step::Host(call)));
    }
    if !offset
        .small()
        .is_ok_and(|value| (-86399..=86399).contains(&value))
    {
        return Ok(None);
    }
    if use_vm {
        return Ok(Some(Step::Host(crate::time_vm_format::invoke(m, seconds, offset, separator, dest)?)));
    }
    let value = expression(m, seconds, offset, separator);
    returning(m, value, dest)
}

fn returning(m: &mut Machine, value: Value, dest: usize) -> Result<Option<Step>, Failure> {
    m.reload()?;
    let caller = m.stack.last_mut().ok_or("Time continuation")?;
    caller.registers[dest] = value;
    caller.pc += 1;
    Ok(Some(Step::Continue))
}

fn expression(m: &Machine, seconds: Value, offset: Value, separator: u8) -> Value {
    m.expressions.borrow_mut().fresh(
        Expr::CalendarTime {
            seconds,
            offset,
            separator,
        },
        Types::BYTES,
    )
}
