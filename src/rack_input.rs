//! Scalar transfer for the source-admitted Rack input resource.
//! Cursor state is persistent analysis state; request bytes remain runtime values.
use crate::{
    builtins::Failure,
    expr::{self, PureOp, Types},
    input_lengths::Length,
    machine::{Machine, Step},
    value::Value,
};
fn op(m: &mut Machine, op: PureOp, args: Vec<Value>, ty: Types) -> Value {
    m.expressions.borrow_mut().apply(op, args, ty)
}
fn returning(m: &mut Machine, value: Value, destination: usize) -> Result<Option<Step>, Failure> {
    m.reload()?;
    let caller = m.stack.last_mut().ok_or("Rack input continuation")?;
    caller.registers[destination] = value;
    caller.pc += 1;
    Ok(Some(Step::Continue))
}

fn refine(value: Value) -> Option<Step> {
    Some(Step::Refine {
        value,
        nil_test: false,
    })
}

pub(crate) fn update_position(
    m: &mut Machine, receiver: &Value, position: Value, shared: Option<&Value>,
) -> Result<Option<crate::runtime_hashes::Action>, Failure> {
    let Some(pointer) = shared else {
        m.state = set_position(&m.state, receiver, position)?;
        return Ok(None);
    };
    // All admitted cursor operations keep the position within the request's
    // u32-sized body, including reads at EOF.
    let position = op(m, PureOp::BoundedInteger { low: 0, high: i64::from(u32::MAX) },
        vec![position], Types::INT);
    let action = crate::request_environment::write_cell(
        m, pointer.clone(), &position, crate::request_environment::Domain::cursor(),
        |_| "native Rack input cursor domain changed".into(),
    )?;
    let key = crate::hash_read_facts::Key::Binding;
    m.iterator_hash_reads.edit(pointer.clone(), key, position, true);
    Ok(Some(action))
}

pub(crate) fn read_position(m: &mut Machine, stored: &Value)
    -> Result<Value, crate::runtime_hashes::Action> {
    let Some((pointer, _)) = crate::request_environment::shared(stored) else {
        return Ok(stored.clone());
    };
    let key = crate::hash_read_facts::Key::Binding;
    if let Some(position) = m.iterator_hash_reads.get(pointer, &key, false) {
        return Ok(position.clone());
    }
    let (position, action) = crate::request_environment::read_cell(
        m, pointer.clone(), crate::request_environment::Domain::cursor(),
    );
    m.iterator_hash_reads.observe(pointer.clone(), key, false, position);
    Err(action)
}

pub(crate) fn set_position(
    state: &crate::state::State, receiver: &Value, position: Value,
) -> Result<crate::state::State, String> {
    state.write(receiver, "@position", position)?.update(receiver, |object| {
        object.site.insert("bounded_input_cursor".into(), Value::Bool(true));
    })
}

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if !m.rack_resources || !matches!(receiver, Value::Local(_)) {
        return Ok(None);
    }
    let id = receiver.local()?;
    if m.state.runtime_arrays.contains_key(&id) || m.state.runtime_hashes.contains_key(&id) {
        return Ok(None);
    }
    let o = m.state.heap.get(&id).ok_or("Rack input object")?.clone();
    if o.class != "Host::Rack::Input"
        || o.kind != "Instance"
        || !matches!(name, "read" | "gets" | "each" | "rewind" | "close")
    {
        return Ok(None);
    }
    if name == "read" && args.len() > 2 || name != "read" && !args.is_empty() {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    }
    if name != "close"
        && (m.state.frozen.contains(&id)
            || !crate::request_resources::bounded_cursor(&o))
    {
        return Ok(None);
    }
    if name != "each" && *block != Value::Nil {
        return Err("Rack input block unsupported".into());
    }
    let Some((_, closure, entry)) = m.world.lookup("Host::Rack::Input", name, implicit, true, false, None)? else {
        return Err("Rack input adapter method missing".into());
    };
    if entry != format!("Host::Rack::Input#{name}") || !closure.is_null() {
        return Err("Rack input adapter dispatch changed".into());
    }
    if name == "each" && *block == Value::Nil {
        return Err("Rack input each requires a source block".into());
    }
    if matches!(name, "read" | "gets" | "each") {
        for selector in ["bytesize", "byteslice"] {
            crate::dynamic::verify(m, "String", selector, false)?;
        }
        let selectors: &[_] = if name == "read" {
            &["<", ">", ">=", "+", "-"]
        } else {
            crate::dynamic::verify(m, "String", "getbyte", false)?;
            &["<", ">=", "+", "-", "!="]
        };
        for selector in selectors {
            crate::dynamic::verify(m, "Integer", selector, false)?;
        }
    }
    let buffer = args.get(1).filter(|v| v.truth_known() != Some(false));
    if buffer.is_some_and(|v| expr::types(v) != Some(Types::BYTES)) {
        return Ok(None);
    }
    if name == "close" {
        return returning(m, Value::Nil, destination);
    }
    let stored = o.ivars.get("@position").cloned().ok_or("Rack input cursor")?;
    let shared = crate::request_environment::shared(&stored).map(|(pointer, _)| pointer);
    if shared.is_some() && (buffer.is_some() || name == "each") {
        return Err("shared Rack cursor needs a sequence of input effects".into());
    }
    let update;
    let value = if name == "rewind" {
        update = update_position(m, receiver, Value::int(0), shared)?;
        Value::int(0)
    } else {
        let bytes = o.ivars.get("@bytes").cloned().ok_or("Rack input bytes")?;
        let position = match read_position(m, &stored) {
            Ok(position) => position,
            Err(action) => return Ok(Some(Step::IteratorHash(action))),
        };
        if expr::types(&bytes) != Some(Types::BYTES) || expr::types(&position) != Some(Types::INT) {
            return Err("Rack input state types".into());
        }
        if name == "each" {
            let gets = m.world.lookup("Host::Rack::Input", "gets", false, true, false, None)?;
            if gets.is_none_or(|(_, closure, entry)| entry != "Host::Rack::Input#gets" || !closure.is_null()) {
                return Err("Rack input gets adapter dispatch changed".into());
            }
            return crate::host_each::analyze_input(m, bytes, position, block, receiver, destination).map(Some);
        }
        let size = op(m, PureOp::ByteSize, vec![bytes.clone()], Types::INT);
        let end = |m: &mut Machine| {
            op(
                m,
                PureOp::GreaterEqual,
                vec![position.clone(), size.clone()],
                Types::BOOL,
            )
        };
        let limit = if name == "read" {
            match args.first() {
                None | Some(Value::Nil) => None,
                Some(value) => match crate::input_lengths::checked(m, value)? {
                    Length::Count(value) => Some(value),
                    Length::Branch(test) => return Ok(refine(test)),
                    Length::PositiveOverflow => {
                        let at_end = end(m);
                        match crate::branch_facts::known(m, &at_end) {
                            Some(true) => Some(Value::int(1)),
                            Some(false) => return Err(crate::input_lengths::positive_overflow()),
                            None => return Ok(refine(at_end)),
                        }
                    }
                    Length::Unsupported => return Ok(None),
                },
            }
        } else {
            None
        };
        if buffer.is_some() {
            // An ordinary override must be invoked by the Ruby source body.
            let found = m
                .world
                .lookup("String", "replace", false, true, false, None)?;
            if found.as_ref().is_some_and(|(rid, _, key)| {
                m.world.snapshot["core_methods"][key].as_u64() != Some(*rid)
            }) {
                return Ok(None);
            }
            crate::dynamic::verify(m, "String", "replace", false)?;
        }

        let count = if name == "gets" {
            let end = op(
                m,
                PureOp::LineEnd,
                vec![bytes.clone(), position.clone()],
                Types::INT,
            );
            op(m, PureOp::Subtract, vec![end, position.clone()], Types::INT)
        } else if let Some(limit) = &limit {
            limit.clone()
        } else {
            op(
                m,
                PureOp::Subtract,
                vec![size.clone(), position.clone()],
                Types::INT,
            )
        };
        let eof = if name == "gets" || limit.is_some() {
            let at_end = end(m);
            if name == "gets" {
                at_end
            } else if matches!(count, Value::Integer(_)) {
                if count == Value::int(0) {
                    Value::Bool(false)
                } else {
                    at_end
                }
            } else {
                let zero = op(
                    m,
                    PureOp::Equal,
                    vec![count.clone(), Value::int(0)],
                    Types::BOOL,
                );
                m.expressions
                    .borrow_mut()
                    .select(zero, Value::Bool(false), at_end)?
            }
        } else {
            Value::Bool(false)
        };
        let known_eof = crate::branch_facts::known(m, &eof);
        if let Some(buffer) = buffer {
            // A non-nil return is the buffer itself. Keep that identity in each
            // continuation, including subsequent mutations through either name.
            let Some(eof) = known_eof else {
                return Ok(refine(eof));
            };
            if eof {
                let (_, action) = crate::string_replace::apply(m, buffer, &Value::text(""))?;
                return crate::string_replace::finish(m, Value::Nil, action, destination);
            }
        }
        let slice = op(
            m,
            PureOp::Slice,
            vec![bytes, position.clone(), count],
            Types::BYTES,
        );
        let length = op(m, PureOp::ByteSize, vec![slice.clone()], Types::INT);
        let next = op(m, PureOp::Add, vec![position, length], Types::INT);
        if let Some(buffer) = buffer {
            let (result, action) = crate::string_replace::apply(m, buffer, &slice)?;
            m.state = set_position(&m.state, receiver, next)?;
            return crate::string_replace::finish(m, result, action, destination);
        }
        update = update_position(m, receiver, next, shared)?;
        match known_eof {
            Some(true) => Value::Nil,
            Some(false) => slice,
            None => m.expressions.borrow_mut().select(eof, Value::Nil, slice)?,
        }
    };
    let result = returning(m, value, destination)?;
    Ok(update.map_or(result, |action| Some(Step::IteratorHash(action))))
}
