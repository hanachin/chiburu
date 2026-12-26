//! Bind concrete exceptions and status-correlated alternatives to native arguments.
use crate::{
    builtins::Failure,
    exception_union::{self, Alternatives, ArgumentCase},
    expr::{self, Encoding, Expr, Types},
    machine::Machine,
    runtime_hashes::Allocation,
    value::Value,
};
use std::rc::Rc;

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, serde::Serialize, serde::Deserialize)]
pub(crate) enum Shape {
    // A non-nil tail of the sole exception parameter. The pointer already
    // carries this chain. Only its caller knows the concrete field types.
    CallerCause,
    Alternatives(Vec<ArgumentCase>),
    Concrete {
        class: Rc<str>,
        encoding: Option<Encoding>,
        frozen: bool,
        message: bool,
        trace: bool,
        cause: Option<Box<Shape>>,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Argument {
    pub alias: usize,
    pub status: Option<usize>,
    pub shape: Shape,
}

pub(crate) struct Actual {
    pub pointer: Value,
    pub status: Option<Value>,
    pub shape: Shape,
}

pub(crate) fn exception(value: &Value) -> bool {
    matches!(value, Value::Error { .. }) || Alternatives::exception(value).is_some()
}

pub(crate) fn has_cause(m: &Machine, value: &Value) -> bool {
    let error = if let Some(cases) = Alternatives::exception(value) {
        let possible = cases.possible(m);
        let [(_, only)] = possible.as_slice() else { return false };
        *only
    } else {
        value
    };
    matches!(error, Value::Error { cause, .. } if **cause != Value::Nil
        || crate::shared_exceptions::cause(m, error, cause) != Value::Nil)
}

pub(crate) fn prepare(
    machine: &mut Machine,
    value: &Value,
    allocations: &mut Vec<Allocation>,
    keep_codes: bool,
) -> Result<Actual, Failure> {
    if let Some(alternatives) = Alternatives::exception(value) {
        if let [(_, only)] = alternatives.possible(machine).as_slice() {
            // At this call site the source guards already proved the shape.
            // Use the same ABI as a concrete exception and keep its pointer.
            return prepare_cause(machine, only, allocations, 0);
        }
        let (status, pointer, shape) = exception_union::argument(machine, &alternatives, keep_codes)?;
        return Ok(Actual { pointer, status: Some(status), shape: Shape::Alternatives(shape) });
    }
    prepare_cause(machine, value, allocations, 0)
}

/// A newly raised exception can store one shared cause reference even
/// when its precise cause class depends on the caller's native status.
pub(crate) fn pack_shared_cause(
    m: &mut Machine, error: &Value, allocations: &mut Vec<Allocation>,
) -> Result<Option<Value>, Failure> {
    let Value::Error { cause, identity, .. } = error else { return Ok(None); };
    if m.state.exception_pointers.contains_key(identity)
        || m.state.exception_causes.contains_key(identity)
        || (!matches!(identity.as_ref(), Value::Local(_))
            && !matches!(identity.as_ref(), Value::Record(kind, _) if kind.as_ref() == "host-error"))
    {
        return Ok(None);
    }
    let Some(causes) = Alternatives::exception(cause) else { return Ok(None); };
    let cases = causes.possible(m);
    let [(_, first), rest @ ..] = cases.as_slice() else { return Ok(None); };
    let Some((source, shape)) = existing_shape(m, first, 0) else { return Ok(None); };
    if rest.is_empty() {
        return Ok(None);
    }
    let mut common_shape = Some(shape);
    for (_, value) in rest {
        let Some((pointer, shape)) = existing_shape(m, value, 0) else { return Ok(None); };
        if pointer != source {
            return Ok(None);
        }
        common_shape = common_shape.and_then(|before| before.join_encoding(shape));
    }
    let common_shape = common_shape.filter(|_| m.expressions.borrow().shared_string_retags);
    let mut packed = error.clone();
    let Value::Error { class, message, cause, backtrace, .. } = &mut packed else { unreachable!(); };
    // The same object can be described with different encoding facts on
    // incoming paths. Its String headers still carry the live encoding.
    **cause = common_shape.as_ref().map_or_else(|| (*first).clone(), |shape| {
        shape.view(&mut m.expressions.borrow_mut(), source)
    });
    **message = m.resolve(message);
    if **message == Value::Nil {
        **message = Value::text(class);
    }
    **backtrace = m.resolve(backtrace);
    let actual = prepare_cause(m, &packed, allocations, 0)?;
    let Value::Error { identity, .. } = &mut packed else { unreachable!(); };
    **identity = crate::exceptions::native_identity(actual.pointer, false);
    if common_shape.is_some() {
        return Ok(Some(packed));
    }
    let choices = cases.into_iter().map(|(status, value)| {
        let mut variant = packed.clone();
        let Value::Error { cause, .. } = &mut variant else { unreachable!(); };
        **cause = value.clone();
        (status, variant)
    });
    Ok(Some(Alternatives::indexed_errors(causes.status.clone(), choices)))
}

pub(crate) fn prepare_cause(
    m: &mut Machine, value: &Value, allocations: &mut Vec<Allocation>, depth: usize,
) -> Result<Actual, Failure> {
    let (pointer, shape) = concrete(m, value, allocations, depth)?;
    Ok(Actual { pointer, status: None, shape })
}

fn concrete(
    m: &mut Machine, value: &Value, allocations: &mut Vec<Allocation>, depth: usize,
) -> Result<(Value, Shape), Failure> {
    if depth == 64 {
        return Err("native exception cause chain exceeds analysis limit".into());
    }
    let Value::Error { class, message, identity, backtrace, cause, .. } = value else {
        return Err("native exception argument needs a concrete cause".into());
    };
    let original_message = message.as_ref();
    let message = m.resolve(original_message);
    if &message != original_message && (crate::exceptions::native_parts(identity).is_some()
        || m.state.exception_pointers.contains_key(identity))
    {
        return Err("native exception message changed after promotion".into());
    }
    if message != Value::Nil && expr::types(&message) != Some(Types::BYTES) {
        return Err("native exception argument needs a represented message".into());
    }
    let cause = crate::shared_exceptions::cause(m, value, cause);
    let (cause_pointer, cause_shape) = if caller_cause(&cause) {
        if crate::exceptions::native_parts(identity).is_none() {
            return Err("a forwarded cause needs its original exception pointer".into());
        }
        // No allocation consumes this field. The native pointer below
        // still identifies the original object with its cause attached.
        (Value::Nil, Some(Box::new(Shape::CallerCause)))
    } else if cause == Value::Nil {
        (Value::Nil, None)
    } else {
        let cause = if let Some(alternatives) = Alternatives::exception(&cause) {
            let possible = alternatives.possible(m);
            let [(_, value)] = possible.as_slice() else {
                return Err("native exception argument needs a concrete cause".into());
            };
            (*value).clone()
        } else {
            cause
        };
        let actual = prepare_cause(m, &cause, allocations, depth + 1)?;
        let (pointer, shape) = (actual.pointer, actual.shape);
        (pointer, Some(Box::new(shape)))
    };
    let backtrace = m.resolve(backtrace);
    let trace = if backtrace == Value::Nil {
        Value::Nil
    } else if expr::types(&backtrace) == Some(Types::ARRAY) {
        backtrace.clone()
    } else if matches!(&backtrace, Value::Local(_)) {
        let (pointer, mut promoted) = crate::runtime_hashes::native_trace(m, &backtrace)?;
        allocations.append(&mut promoted);
        pointer
    } else {
        return Err("native exception argument needs a represented trace".into());
    };
    let shape = Shape::Concrete {
        class: class.clone(),
        encoding: m.expressions.borrow().encoding(&message),
        frozen: crate::string_mutability::frozen(m, &message),
        message: message != Value::Nil,
        trace: trace != Value::Nil,
        cause: cause_shape,
    };
    if let Some((pointer, _)) = crate::exceptions::native_parts(identity) {
        return Ok((pointer.clone(), shape));
    }
    if !matches!(identity.as_ref(), Value::Local(_))
        && !matches!(identity.as_ref(), Value::Record(kind, _) if kind.as_ref() == "host-error")
    {
        return Err("native exception argument needs a stable identity".into());
    }
    if let Some(pointer) = m.state.exception_pointers.get(identity) {
        return Ok((pointer.clone(), shape));
    }
    if message != Value::Nil {
        m.expressions.borrow_mut().note_string_escape(&message);
        m.state.escaped_bytes.insert(message.clone());
    }
    let mut arena = m.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    let pointer = arena.fresh(Expr::CollectionSlot { event, values: None }, Types(0));
    if let Some(cause) = m.state.exception_causes.remove(identity) {
        m.state.exception_causes.insert(pointer.clone(), cause);
    }
    m.state.exception_pointers.insert(identity.as_ref().clone(), pointer.clone());
    allocations.push(Allocation::Exception { event, fields: [message, trace, cause_pointer] });
    Ok((pointer, shape))
}

/// Describe an already materialized native exception without allocating a
/// trace, changing cause aliases, or merging alternative object identities.
pub(crate) fn existing_shape(m: &Machine, value: &Value, depth: u8) -> Option<(Value, Shape)> {
    if depth == 64 { return None; }
    let Value::Error { class, message, identity, backtrace, cause, .. } = value else { return None };
    let (pointer, _) = crate::exceptions::native_parts(identity)?;
    if m.resolve(message) != **message || (**message != Value::Nil && expr::types(message) != Some(Types::BYTES)) {
        return None;
    }
    let trace = m.resolve(backtrace);
    if trace != Value::Nil && expr::types(&trace) != Some(Types::ARRAY) { return None; }
    let cause = crate::shared_exceptions::cause(m, value, cause);
    let cause = if cause == Value::Nil { None } else { Some(Box::new(existing_shape(m, &cause, depth + 1)?.1)) };
    Some((pointer.clone(), Shape::Concrete {
        class: class.clone(), encoding: m.expressions.borrow().encoding(message),
        frozen: crate::string_mutability::frozen(m, message), message: **message != Value::Nil,
        trace: trace != Value::Nil, cause,
    }))
}

pub(crate) fn describe_cause(
    arena: &expr::Expressions, state: &crate::state::State, value: &Value, depth: usize,
) -> Result<Option<Box<Shape>>, Failure> {
    if *value == Value::Nil {
        return Ok(None);
    }
    if depth == 64 {
        return Err("native exception cause chain exceeds analysis limit".into());
    }
    if caller_cause(value) {
        return Ok(Some(Box::new(Shape::CallerCause)));
    }
    let value = if let Some(alternatives) = Alternatives::exception(value) {
        let possible = alternatives.possible_in(arena, state);
        let [(_, value)] = possible.as_slice() else {
            return Err("native exception result needs a concrete cause shape".into());
        };
        *value
    } else {
        value
    };
    let Value::Error { class, message, identity, backtrace, cause, .. } = value else {
        return Err("native exception result needs a concrete cause shape".into());
    };
    let pointer = crate::exceptions::native_parts(identity).map(|(pointer, _)| pointer)
        .or_else(|| state.exception_pointers.get(identity));
    let cause = pointer.and_then(|key| state.exception_causes.get(key))
        .or_else(|| state.exception_causes.get(identity)).unwrap_or(cause);
    Ok(Some(Box::new(Shape::Concrete {
        class: class.clone(),
        encoding: arena.encoding(message),
        frozen: crate::string_encoding::known_frozen(arena, message, state),
        message: **message != Value::Nil,
        trace: **backtrace != Value::Nil,
        cause: describe_cause(arena, state, cause, depth + 1)?,
    })))
}

/// Share the same class and header layout across paths. Only the encoding
/// fact may be widened, since the runtime String header keeps its mode.
pub(crate) fn join_cause_encodings(
    left: Option<&Shape>, right: Option<&Shape>,
) -> Option<Option<Box<Shape>>> {
    match (left, right) {
        (None, None) => Some(None),
        (Some(left), Some(right)) => Some(Some(Box::new(left.clone().join_encoding(right.clone())?))),
        _ => None,
    }
}

const CALLER_CAUSE: &str = "native-caller-cause";

// Only a formal or a rethrown exception can contain this marker. It is
// never a Ruby value and must not become a shared binding or case tag.
pub(crate) fn caller_cause(value: &Value) -> bool {
    matches!(value, Value::Record(kind, _) if kind.as_ref() == CALLER_CAUSE)
}

impl Shape {
    // The runtime header already points at this tail. Keep nil distinct:
    // Ruby can install a cause on re-raise only when it is absent.
    pub(crate) fn forward_cause(&mut self) -> Option<Self> {
        let Self::Concrete { cause: Some(tail), .. } = self else { return None };
        Some(std::mem::replace(tail.as_mut(), Self::CallerCause))
    }

    pub(crate) fn depends_on_caller(&self) -> bool {
        match self {
            Self::Concrete { cause, .. } => cause.as_deref().is_some_and(Self::depends_on_caller),
            Self::Alternatives(cases) => cases.iter().any(|case| case.cause.as_deref().is_some_and(Self::depends_on_caller)),
            Self::CallerCause => true,
        }
    }

    pub(crate) fn bind_cause(&mut self, actual: &Shape) {
        match self {
            Self::Concrete { cause: Some(cause), .. } => cause.bind_cause(actual),
            Self::CallerCause => *self = actual.clone(),
            _ => {}
        }
    }

    pub(crate) fn use_runtime_message_encoding(&mut self) {
        if let Self::Concrete { encoding, .. } = self {
            *encoding = None;
        }
    }

    pub(crate) fn accepts(&self, actual: &Self) -> bool {
        if self == actual {
            return true;
        }
        let Self::Concrete { class, encoding, frozen, message, trace, cause } = self else { return false; };
        let Self::Concrete {
            class: actual_class, encoding: actual_encoding, frozen: actual_frozen,
            message: actual_message, trace: actual_trace, cause: actual_cause,
        } = actual else { return false; };
        // The same object layout supports an encoding read from the String
        // header. Keep every other exception fact used by the compiled body.
        (class, frozen, message, trace) == (actual_class, actual_frozen, actual_message, actual_trace)
            && (encoding.is_none() || encoding == actual_encoding)
            && match (cause, actual_cause) {
                (None, None) => true,
                (Some(expected), Some(actual)) => expected.accepts(actual),
                _ => false,
            }
    }

    fn join_encoding(self, other: Self) -> Option<Self> {
        if matches!((&self, &other), (Self::CallerCause, Self::CallerCause)) {
            return Some(Self::CallerCause);
        }
        let Self::Concrete { class, encoding, frozen, message, trace, cause } = self else { return None };
        let Self::Concrete {
            class: other_class, encoding: other_encoding, frozen: other_frozen,
            message: other_message, trace: other_trace, cause: other_cause,
        } = other else { return None };
        if (class.as_ref(), frozen, message, trace) != (other_class.as_ref(), other_frozen, other_message, other_trace) {
            return None;
        }
        let cause = match (cause, other_cause) {
            (None, None) => None,
            (Some(left), Some(right)) => Some(Box::new(left.join_encoding(*right)?)),
            _ => return None,
        };
        let encoding = if encoding == other_encoding { encoding } else { None };
        Some(Self::Concrete { class, encoding, frozen, message, trace, cause })
    }

    pub(crate) fn formal(&self, m: &Machine, status: Option<Value>, pointer: Value) -> Value {
        if let Self::Alternatives(shape) = self {
            return exception_union::formal(m, shape, status.expect("exception status parameter"), pointer);
        }
        self.view(&mut m.expressions.borrow_mut(), pointer)
    }

    pub(crate) fn view(&self, arena: &mut expr::Expressions, pointer: Value) -> Value {
        let marker = || Value::Record(CALLER_CAUSE.into(), Rc::new(vec![]));
        if matches!(self, Self::CallerCause) {
            return marker();
        }
        let Self::Concrete { class, encoding, frozen, message, trace, cause } = self else { unreachable!() };
        let mut field = |field, encoding, frozen, types| arena.fresh(
            Expr::NativeErrorField { pointer: pointer.clone(), field, encoding, frozen }, types,
        );
        let message = if *message { field(2, *encoding, *frozen, Types::BYTES) } else { Value::Nil };
        let backtrace = if *trace { field(3, None, false, Types::ARRAY) } else { Value::Nil };
        let cause = match cause.as_deref() {
            None => Value::Nil,
            Some(Self::CallerCause) => marker(),
            Some(shape) => {
                let pointer = field(4, None, false, Types(0));
                shape.view(arena, pointer)
            }
        };
        Value::Error {
            class: class.clone(), message: Box::new(message), backtrace: Box::new(backtrace),
            identity: Box::new(crate::exceptions::native_identity(pointer, false)),
            cause: Box::new(cause), cause_explicit: true,
        }
    }
}

pub(crate) fn protect(m: &mut Machine, value: &Value) {
    if let Some(alternatives) = Alternatives::exception(value) {
        for (_, error) in alternatives.possible(m) {
            protect(m, error);
        }
    } else if let Value::Error { message, cause, .. } = value {
        if let Value::Dynamic { id, .. } = message.as_ref() {
            m.expressions.borrow_mut().note_string_escape(message);
            m.state.escaped_bytes.insert(message.as_ref().clone());
            if matches!(m.expressions.borrow().nodes[id.0 as usize], Expr::NativeErrorField { frozen: true, .. }) {
                m.state.frozen_bytes.insert(message.as_ref().clone());
            }
        }
        protect(m, cause);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn forwarded_causes_are_local_to_one_call_and_never_alias_nil() {
        let error = |class: &str, cause| Shape::Concrete {
            class: class.into(), encoding: Some(Encoding::Utf8), frozen: true, message: true, trace: true, cause,
        };
        let mut absent = error("ArgumentError", None);
        assert_eq!(absent.forward_cause(), None);

        let mut first = error("ArgumentError", Some(Box::new(error("TypeError", None))));
        let mut second = error("ArgumentError", Some(Box::new(error("RangeError", None))));
        let a = first.forward_cause().unwrap();
        let b = second.forward_cause().unwrap();
        assert_eq!(first, second);
        assert!(!first.accepts(&absent));
        assert!(ArgumentCase::from_concrete(&first, 1).is_none());

        let summary = error("RuntimeError", Some(Box::new(first)));
        for tail in [a, b] {
            let mut result = summary.clone();
            result.bind_cause(&tail);
            let inner = error("ArgumentError", Some(Box::new(tail)));
            assert_eq!(result, error("RuntimeError", Some(Box::new(inner))));
            assert!(!result.depends_on_caller());
        }
        assert!(summary.depends_on_caller());
    }

    #[test]
    fn concrete_exception_contract_can_accept_more_precise_encodings() {
        let error = |class: &str, encoding, frozen, trace, cause| Shape::Concrete {
            class: class.into(), encoding, frozen, message: true, trace, cause,
        };
        let unknown = error("ArgumentError", None, false, true, None);
        let utf8 = error("ArgumentError", Some(Encoding::Utf8), false, true, None);
        assert!(unknown.accepts(&utf8));
        assert!(!utf8.accepts(&unknown));
        assert!(!unknown.accepts(&error("TypeError", None, false, true, None)));
        assert!(!unknown.accepts(&error("ArgumentError", None, true, true, None)));
        assert!(!unknown.accepts(&error("ArgumentError", None, false, false, None)));
        assert!(!utf8.accepts(&error("ArgumentError", Some(Encoding::Binary), false, true, None)));

        let with_cause = |cause| error("RuntimeError", Some(Encoding::Utf8), false, true, Some(Box::new(cause)));
        assert!(with_cause(unknown.clone()).accepts(&with_cause(utf8.clone())));
        assert!(!with_cause(utf8.clone()).accepts(&with_cause(unknown.clone())));
        let mut dynamic_message = with_cause(utf8.clone());
        dynamic_message.use_runtime_message_encoding();
        assert_eq!(dynamic_message, error("RuntimeError", None, false, true, Some(Box::new(utf8.clone()))));
        assert!(!unknown.accepts(&with_cause(utf8)));
    }

    #[test]
    fn one_allocation_keeps_the_original_cause_and_its_status() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "objects": [], "ireps": []
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let error = |class: &str, identity: Value, cause: Value| Value::Error {
            class: class.into(),
            message: Box::new(Value::text(class)),
            identity: Box::new(identity),
            backtrace: Box::new(Value::Nil),
            cause: Box::new(cause),
            cause_explicit: true,
        };
        let (root_identity, state) = machine.state.allocate("RuntimeError", "ExceptionIdentity",
            Default::default(), vec![]);
        machine.state = state;
        let status = machine.expressions.borrow_mut().fresh(
            Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false },
            Types::INT,
        );
        let cause = |class, pointer| error(class, crate::exceptions::native_identity(Value::int(pointer), false), Value::Nil);
        let exception = |second_pointer| error("RuntimeError", root_identity.clone(), Alternatives::indexed_errors(
            status.clone(), [(7, cause("ArgumentError", 41)), (11, cause("RangeError", second_pointer))],
        ));
        let mut allocations = vec![];
        assert_eq!(pack_shared_cause(&mut machine, &exception(42), &mut allocations).unwrap(), None);
        assert!(allocations.is_empty());

        let packed = pack_shared_cause(&mut machine, &exception(41), &mut allocations).unwrap().unwrap();
        let [Allocation::Exception { fields: [_, _, pointer], .. }] = allocations.as_slice() else { panic!("expected one allocation"); };
        assert_eq!(pointer, &Value::int(41));
        let alternatives = Alternatives::exception(&packed).unwrap();
        assert_eq!(alternatives.status, &status);
        let cases = alternatives.possible(&machine);
        assert_eq!(cases.iter().map(|(tag, _)| *tag).collect::<Vec<_>>(), vec![7, 11]);
        assert_eq!(crate::shared_exceptions::argument_pointer(cases[0].1),
            crate::shared_exceptions::argument_pointer(cases[1].1));
        for ((_, variant), class) in cases.into_iter().zip(["ArgumentError", "RangeError"]) {
            let Value::Error { cause, .. } = variant else { panic!("missing error"); };
            assert_eq!(cause.class(), class);
        }
    }
}
