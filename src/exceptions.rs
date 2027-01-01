//! Raise through the ordinary Ruby unwind path, with a scoped active exception.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Types},
    machine::{Completion, Machine, Step},
    value::Value,
};

pub(crate) fn wrong_arguments(given: usize, expected: impl std::fmt::Display) -> Failure {
    Failure::Ruby(Value::error_with_message("ArgumentError", Value::text(
        &format!("wrong number of arguments (given {given}, expected {expected})"),
    )))
}

pub(crate) fn super_without_method() -> Failure {
    Failure::Ruby(Value::error_with_message(
        "NoMethodError", Value::text("super called outside of method"),
    ))
}

pub(crate) fn argument_error(m: &mut Machine, message: Value) -> Result<Completion, Failure> {
    match raise(m, "Kernel", "raise", &[Value::Class("ArgumentError".into()), message], &Value::Nil, &[])? {
        Step::Complete(completion) => Ok(completion),
        _ => Err("operation requires a Ruby ArgumentError continuation".into()),
    }
}

pub(crate) fn raise(
    m: &mut Machine,
    owner: &str,
    name: &str,
    args: &[Value],
    block: &Value,
    keywords: &[(Value, Value)],
) -> Result<Step, Failure> {
    verify(m, owner, name, true)?;
    if *block != Value::Nil {
        return Err("raise with block needs exception protocol".into());
    }
    let inherited = crate::native_ambient::observe(&m.stack)?;
    let cause = match keywords {
        [] => inherited.clone(),
        [(Value::Symbol(key), cause @ (Value::Error { .. } | Value::Nil))]
            if key.as_ref() == "cause" =>
        {
            cause.clone()
        }
        [(Value::Symbol(key), cause)] if key.as_ref() == "cause"
            && crate::exception_union::Alternatives::exception(cause).is_some() => cause.clone(),
        _ => return Err("raise cause requires a known exception or nil".into()),
    };
    if let [error] = args {
        if matches!(error, Value::Error { .. })
            || crate::exception_union::Alternatives::exception(error).is_some()
        {
            let error = current_error(m, error);
            return crate::shared_exceptions::reraise(m, &error, cause);
        }
    }
    let (class, message, backtrace) = match args {
        [] if keywords.is_empty() => {
            if inherited != Value::Nil {
                return Ok(Step::Complete(Completion::Raise(inherited)));
            }
            ("RuntimeError".into(), Value::text(""), Value::Nil)
        }
        [value] if expr::types(value) == Some(Types::BYTES) => {
            ("RuntimeError".into(), value.clone(), Value::Nil)
        }
        [Value::Class(class), rest @ ..] if rest.len() <= 2 => {
            if !m
                .world
                .ancestors(class)?
                .iter()
                .any(|ancestor| ancestor == "Exception")
            {
                return Err("raise class must inherit Exception".into());
            }
            let class_owner = m.world.owner(&args[0], &m.state)?;
            for (owner, method) in [
                (&class_owner[..], "exception"),
                (&class_owner[..], "new"),
                (&class[..], "initialize"),
                (&class[..], "exception"),
            ] {
                verify(m, owner, method, true)?;
            }
            let message = match rest.first() {
                None | Some(Value::Nil) => Value::text(
                    m.world.classes[class.as_ref()]["display_name"]
                        .as_str()
                        .unwrap_or(class),
                ),
                Some(value) if expr::types(value) == Some(Types::BYTES) => value.clone(),
                _ => return Err("raise message must have a String value".into()),
            };
            let backtrace = match rest.get(1) {
                None => Value::Nil,
                Some(Value::Nil) => {
                    verify(m, class, "set_backtrace", false)?;
                    Value::Nil
                }
                Some(trace @ Value::Local(id)) => {
                    let array = m.state.object(trace)?;
                    if array.kind != "Array"
                        || array.class != "Array"
                        || m.state.runtime_arrays.contains_key(id)
                        || !array
                            .data
                            .iter()
                            .all(|item| expr::types(&m.resolve(item)) == Some(Types::BYTES))
                    {
                        return Err("raise backtrace needs a represented Array of Strings".into());
                    }
                    verify(m, class, "set_backtrace", false)?;
                    trace.clone()
                }
                Some(trace @ Value::Dynamic { id, types: Types::ARRAY })
                    if m.expressions.borrow().backtraces.contains(id) =>
                {
                    // An already validated backtrace keeps its runtime
                    // identity when another exception reuses it.
                    verify(m, class, "set_backtrace", false)?;
                    trace.clone()
                }
                Some(_) => {
                    return Err("raise backtrace needs a represented Array of Strings".into())
                }
            };
            (class.clone(), message, backtrace)
        }
        _ => return Err("raise arguments need exception protocol analysis".into()),
    };
    let (identity, state) =
        m.state
            .allocate(&class, "ExceptionIdentity", Default::default(), Vec::new());
    m.state = state;
    Ok(Step::Complete(Completion::Raise(Value::Error {
        class,
        message: Box::new(message),
        identity: Box::new(identity),
        backtrace: Box::new(backtrace),
        cause: Box::new(cause),
        cause_explicit: true,
    })))
}

pub(crate) fn capture_cause(m: &mut Machine, error: &mut Value) {
    let Value::Error { class, cause, cause_explicit, identity, .. } = error else { return };
    let fresh = match identity.as_ref() {
        Value::Nil => true,
        Value::Record(kind, _) => kind.as_ref() == "host-error",
        _ => false,
    };
    if *cause_explicit || !fresh {
        return;
    }
    let active = crate::control_context::active(&m.stack);
    if matches!(active, Value::Error { .. })
        || crate::exception_union::Alternatives::exception(&active).is_some()
    {
        // Built-in failures can start without a Ruby object. Give each
        // fresh chained exception an identity before a handler, iterator
        // or native call can keep a reference to it.
        if **identity == Value::Nil {
            let (key, state) = m.state.allocate(class, "ExceptionIdentity", Default::default(), Vec::new());
            m.state = state;
            **identity = key;
        }
        *cause = Box::new(active);
    }
    *cause_explicit = true;
}

pub(crate) fn native_identity(pointer: Value, private_message: bool) -> Value {
    Value::Record("native-error".into(), std::rc::Rc::new(vec![pointer, Value::Bool(private_message)]))
}

pub(crate) const ITERATOR_FIELDS: &str = "iterator_exception_fields";

pub(crate) fn native_parts(identity: &Value) -> Option<(&Value, bool)> {
    let Value::Record(kind, values) = identity else { return None };
    if kind.as_ref() != "native-error" {
        return None;
    }
    let [value, Value::Bool(private)] = values.as_slice() else { return None };
    Some((value, *private))
}

pub(crate) fn same(m: &Machine, left: &Value, right: &Value) -> Option<Value> {
    fn concrete<'a>(m: &Machine, value: &'a Value) -> &'a Value {
        crate::exception_union::Alternatives::exception(value)
            .and_then(|alternatives| alternatives.possible(m).first().map(|&(_, error)| error))
            .unwrap_or(value)
    }
    let (Value::Error { identity: left, .. }, Value::Error { identity: right, .. }) =
        (concrete(m, left), concrete(m, right)) else { return None };
    if **left == Value::Nil || **right == Value::Nil {
        return None;
    }
    if left == right {
        return Some(Value::Bool(true));
    }
    let pointer = |identity: &Value| crate::shared_exceptions::pointer(m, identity);
    if let (Some(left), Some(right)) = (pointer(left), pointer(right)) {
        if left != right {
            return Some(m.expressions.borrow_mut().intern(
                expr::Expr::SamePointer { left, right },
                Types::BOOL,
            ));
        }
        return Some(Value::Bool(true));
    }
    Some(Value::Bool(left == right))
}

pub(crate) fn field(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
) -> Result<Option<Value>, Failure> {
    let Value::Error {
        class,
        message,
        cause,
        backtrace,
        identity,
        ..
    } = receiver
    else {
        return Ok(None);
    };
    let message = attributes(m, identity).and_then(|fields| fields.get("message")).unwrap_or(message).clone();
    let result = match (name, args) {
        ("message" | "to_s", []) if message == Value::Nil || expr::types(&message) == Some(Types::BYTES) => {
            if name == "message" {
                verify(m, class, "to_s", false)?;
            }
            if message == Value::Nil {
                Value::text(m.world.classes[class.as_ref()]["display_name"].as_str().unwrap_or(class))
            } else {
                m.resolve(&message)
            }
        }
        ("backtrace", []) if **backtrace == Value::Nil => Value::Nil,
        ("backtrace", []) if matches!(backtrace.as_ref(), Value::Local(_)) => {
            backtrace.as_ref().clone()
        }
        ("backtrace", []) if expr::types(backtrace) == Some(Types::ARRAY) => backtrace.as_ref().clone(),
        ("cause", []) if crate::native_arguments::caller_cause(cause) =>
            return Err("native body reads the caller's exception cause".into()),
        ("cause", []) if matches!(cause.as_ref(), Value::Nil | Value::Error { .. })
            || crate::exception_union::Alternatives::exception(cause).is_some() => {
            crate::shared_exceptions::cause(m, receiver, cause)
        }
        _ => return Ok(None),
    };
    verify(m, class, name, implicit)?;
    Ok(Some(if name == "backtrace" {
        crate::backtrace_values::expose(m, result)
    } else {
        result
    }))
}

type R<T> = Result<T, Failure>;

pub(crate) fn object_send(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value],
    implicit: bool, destination: usize,
) -> R<Option<Step>> {
    if let Value::Class(class) = receiver {
        if !matches!(name, "new" | "exception") || !inherits(m, class, "Exception")? {
            return Ok(None);
        }
        verify(m, owner, name, implicit)?;
        // A Ruby initializer can set fields before or after super. Keep
        // one identity for the constructor, its readers and a later raise.
        if let Some((rid, saved, key)) = m.world.lookup(class, "initialize", true, true, false, None)? {
            if m.world.snapshot["core_methods"][&key].as_u64() != Some(rid) {
                let error = new_error(m, class, Default::default());
                let closure = m.saved_closure(&saved, rid, &error, true)?;
                return Ok(Some(Step::Construct(crate::machine::Call {
                    rid, receiver: error, closure, args: args.to_vec(), block: Value::Nil,
                    entry: Some(key), keywords: vec![], destination,
                })));
            }
        }
        verify(m, class, "initialize", true)?;
        let fields = initialization(m, class, args)?;
        let value = new_error(m, class, fields);
        return crate::arrays::returning(m, value, destination);
    }
    let Value::Error { class, identity, .. } = receiver else { return Ok(None) };
    if name == "backtrace" { crate::machine::edits::observe_trace(); }
    let value = match (name, args) {
        ("initialize", _) => {
            verify(m, owner, name, implicit)?;
            if attributes(m, identity).is_none() {
                return Err("Exception initialization needs a local exception".into());
            }
            let fields = initialization(m, class, args)?;
            m.state = m.state.update(identity, |error| error.ivars.extend(fields))?;
            // A super call checked the ancestor above, not the subclass
            // whose Ruby method is currently running.
            return crate::arrays::returning(m, receiver.clone(), destination);
        }
        ("exception", []) => receiver.clone(),
        ("exception", [other]) => {
            if same(m, receiver, other) == Some(Value::Bool(true)) {
                receiver.clone()
            } else {
                let mut value = current_error(m, receiver);
                let message = message_argument(m, other)?;
                let mut fields = attributes(m, identity).cloned().unwrap_or_default();
                fields.insert("message".into(), message.clone());
                let (copy, state) = m.state.allocate(class, "ExceptionIdentity", fields, Vec::new());
                m.state = state;
                if let Value::Error { identity, message: field, .. } = &mut value {
                    *identity = Box::new(copy);
                    *field = Box::new(message);
                }
                value
            }
        }
        ("name", []) if inherits(m, class, "NameError")? =>
            attributes(m, identity).and_then(|fields| fields.get("name")).cloned().unwrap_or(Value::Nil),
        ("result", []) if inherits(m, class, "StopIteration")? =>
            attributes(m, identity).and_then(|fields| fields.get("result")).cloned().unwrap_or(Value::Nil),
        ("tag" | "value", []) if inherits(m, class, "UncaughtThrowError")? =>
            attributes(m, identity).and_then(|fields| fields.get(name)).cloned().unwrap_or(Value::Nil),
        ("args", []) if inherits(m, class, "NoMethodError")? =>
            attributes(m, identity).and_then(|fields| fields.get("args")).cloned().unwrap_or(Value::Nil),
        ("inspect", []) => {
            let Value::Error { message, .. } = current_error(m, receiver) else { unreachable!() };
            let title = m.world.classes[class.as_ref()]["display_name"].as_str().unwrap_or(class);
            let mut arena = m.expressions.borrow_mut();
            if *message == Value::Nil || arena.literal_bytes(&message).is_some_and(|bytes| bytes.is_empty()) {
                Value::text(title)
            } else if expr::types(&message) == Some(Types::BYTES) {
                let opening = Value::text(&format!("#<{title}: "));
                if let Some(mut bytes) = arena.literal_bytes(&message) {
                    let mut result = match opening {
                        Value::Bytes(bytes) => bytes.as_ref().clone(),
                        _ => unreachable!("literal prefix"),
                    };
                    result.append(&mut bytes);
                    result.push(b'>');
                    Value::Bytes(result.into())
                } else {
                    let empty = arena.apply(expr::PureOp::Empty, vec![*message.clone()], Types::BOOL);
                    let text = arena.apply(expr::PureOp::Concat, vec![opening, *message], Types::BYTES);
                    let text = arena.apply(expr::PureOp::Concat, vec![text, Value::text(">")], Types::BYTES);
                    arena.select(empty, Value::text(title), text)?
                }
            } else {
                return Err("Exception inspect needs a represented message".into());
            }
        }
        ("exception", _) => return Err(Failure::Ruby(Value::error("ArgumentError"))),
        _ => return Ok(None),
    };
    verify(m, class, name, implicit)?;
    crate::arrays::returning(m, value, destination)
}

fn inherits(m: &Machine, class: &str, ancestor: &str) -> R<bool> {
    Ok(m.world.ancestors(class)?.iter().any(|name| name == ancestor))
}

pub(crate) fn storage(value: &Value) -> &Value {
    match value {
        Value::Error { identity, .. } if matches!(**identity, Value::Local(_)) => identity,
        _ => value,
    }
}

fn attributes<'a>(m: &'a Machine, identity: &Value) -> Option<&'a indexmap::IndexMap<String, Value>> {
    let object = m.state.object(identity).ok()?;
    (object.kind == "ExceptionIdentity").then_some(&object.ivars)
}

fn message_argument(m: &Machine, message: &Value) -> R<Value> {
    let value = m.resolve(message);
    match value {
        Value::Nil => Ok(Value::text("")),
        value if expr::types(&value) == Some(Types::BYTES) => Ok(value),
        _ => Err("Exception message conversion needs a represented String".into()),
    }
}

fn initialization(m: &Machine, class: &str, args: &[Value]) -> R<indexmap::IndexMap<String, Value>> {
    let named = inherits(m, class, "NameError")?;
    let no_method = inherits(m, class, "NoMethodError")?;
    if args.len() > 1 + usize::from(named) + usize::from(no_method) {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    }
    let mut fields = indexmap::IndexMap::new();
    if let Some(message) = args.first() {
        fields.insert("message".into(), message_argument(m, message)?);
    } else if named {
        fields.insert("message".into(), Value::text(""));
    }
    if named {
        fields.insert("name".into(), args.get(1).cloned().unwrap_or(Value::Nil));
    }
    if no_method {
        fields.insert("args".into(), args.get(2).cloned().unwrap_or(Value::Nil));
    }
    Ok(fields)
}

pub(crate) fn new_error(m: &mut Machine, class: &str, attributes: indexmap::IndexMap<String, Value>) -> Value {
    let message = attributes.get("message").cloned().unwrap_or(Value::Nil);
    let (identity, state) = m.state.allocate(class, "ExceptionIdentity", attributes, Vec::new());
    m.state = state;
    Value::Error {
        class: class.into(), message: Box::new(message), identity: Box::new(identity),
        backtrace: Box::new(Value::Nil), cause: Box::new(Value::Nil), cause_explicit: false,
    }
}

fn current_error(m: &Machine, value: &Value) -> Value {
    let mut value = value.clone();
    if let Value::Error { message, identity, .. } = &mut value {
        if let Some(current) = attributes(m, identity).and_then(|fields| fields.get("message")) {
            *message = Box::new(current.clone());
        }
    }
    value
}

pub(crate) fn record_missing(
    m: &mut Machine, mut error: Value, name: &str, mut args: Vec<Value>, keywords: Vec<(Value, Value)>,
) -> Result<Value, Failure> {
    let Value::Error { class, identity, .. } = &mut error else { return Ok(error) };
    if class.as_ref() != "NoMethodError" { return Ok(error); }
    if !keywords.is_empty() {
        let count = keywords.len();
        args.push(crate::hash_constructor::build(m, "Hash", keywords, count)?);
    }
    let (argv, state) = m.state.allocate("Array", "Array", Default::default(), args);
    let (id, state) = state.allocate(class, "ExceptionIdentity", indexmap::IndexMap::from([
        ("name".into(), Value::Symbol(name.into())),
        ("args".into(), argv),
    ]), Vec::new());
    m.state = state;
    *identity = Box::new(id);
    Ok(error)
}
