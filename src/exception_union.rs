//! Finite exception alternatives indexed by a native result status.
use crate::{
    builtins::Failure,
    expr::{Expr, Types},
    machine::{Machine, Step},
    value::Value,
};
use std::{collections::BTreeMap, rc::Rc};

const EXCEPTION: &str = "native-exception-alternatives";
pub(crate) const CLASS: &str = "native-class-alternatives";

pub(crate) struct Alternatives<'a> {
    pub status: &'a Value,
    cases: &'a [Value],
}

impl<'a> Alternatives<'a> {
    pub fn read(kind: &str, value: &'a Value) -> Option<Self> {
        let Value::Record(tag, fields) = value else { return None };
        if tag.as_ref() != kind {
            return None;
        }
        let [status, Value::Sequence(cases)] = fields.as_slice() else { unreachable!() };
        Some(Self { status, cases })
    }

    pub fn exception(value: &'a Value) -> Option<Self> {
        Self::read(EXCEPTION, value)
    }

    pub fn make(kind: &str, status: Value, cases: impl IntoIterator<Item = (u32, Value)>) -> Value {
        let cases = cases.into_iter().map(|(code, value)| {
            Value::Sequence(Rc::new(vec![Value::int(i64::from(code)), value]))
        }).collect();
        Value::Record(kind.into(), Rc::new(vec![status, Value::Sequence(Rc::new(cases))]))
    }

    pub fn errors(status: Value, cases: Vec<Value>) -> Value {
        Self::indexed_errors(status, (1..).zip(cases))
    }

    pub(crate) fn indexed_errors(status: Value, cases: impl IntoIterator<Item = (u32, Value)>) -> Value {
        Self::make(EXCEPTION, status, cases)
    }

    pub(crate) fn first(&self) -> Option<&'a Value> {
        self.cases.first().map(|value| case(value).1)
    }

    pub fn possible(&self, m: &Machine) -> Vec<(u32, &'a Value)> {
        self.possible_in(&m.expressions.borrow(), &m.state)
    }

    pub(crate) fn possible_in(
        &self, arena: &crate::expr::Expressions, state: &crate::state::State,
    ) -> Vec<(u32, &'a Value)> {
        if state.assumptions.is_empty() {
            return self.cases.iter().map(case).collect();
        }
        let filters: Vec<_> = state.assumptions.iter().filter_map(|(test, truth)| {
            let (Value::Dynamic { id, .. }, Value::Bool(truth)) = (test, truth) else {
                return None;
            };
            match &arena.nodes[id.0 as usize] {
                Expr::NativeErrorIn { status, accepted } if status == self.status => {
                    Some((accepted, *truth))
                }
                _ => None,
            }
        }).collect();
        self.cases.iter().map(case).filter(|(code, _)| {
            filters.iter().all(|(codes, truth)| codes.contains(code) == *truth)
        }).collect()
    }

    pub fn test(&self, m: &Machine, mut accepted: Vec<u32>) -> Value {
        accepted.sort_unstable();
        accepted.dedup();
        m.expressions.borrow_mut().intern(
            Expr::NativeErrorIn { status: self.status.clone(), accepted },
            Types::BOOL,
        )
    }

    pub fn predicate(&self, m: &Machine, accepted: Vec<u32>, count: usize) -> Value {
        if accepted.is_empty() || accepted.len() == count {
            Value::Bool(!accepted.is_empty())
        } else {
            self.test(m, accepted)
        }
    }

    pub fn refine(&self, m: &Machine, codes: Vec<u32>) -> Step {
        Step::Refine { value: self.test(m, codes), nil_test: false }
    }
}

fn case(value: &Value) -> (u32, &Value) {
    let Value::Sequence(pair) = value else { unreachable!() };
    let [code, value] = pair.as_slice() else { unreachable!() };
    (code.small().expect("native status") as u32, value)
}

/// A native completion can keep its discriminant and object reference
/// when no alternative needs promotion or an adjusted field snapshot.
pub(crate) fn shared_return(m: &Machine, value: &Value) -> Option<Value> {
    let alternatives = Alternatives::exception(value)?;
    let cases = alternatives.possible(m);
    let (_, first) = cases.first()?;
    let pointer = crate::shared_exceptions::argument_pointer(first)?;
    if cases.len() < 2 {
        return None;
    }
    let mut forwarded = Vec::with_capacity(cases.len());
    for (code, error) in cases {
        let Value::Error { message, backtrace, cause, .. } = error else { return None; };
        if crate::shared_exceptions::argument_pointer(error) != Some(pointer)
            || **message == Value::Nil
            || m.resolve(backtrace) != **backtrace
            || crate::shared_exceptions::cause(m, error, cause) != **cause
            || crate::native_arguments::existing_shape(m, error, 0).is_none()
        {
            return None;
        }
        let mut error = error.clone();
        if **cause != Value::Nil {
            // A represented cause retains the existing payload but revokes
            // its private-message contract, as at a concrete native exit.
            let Value::Error { identity, .. } = &mut error else { unreachable!() };
            **identity = crate::exceptions::native_identity(pointer.clone(), false);
        }
        forwarded.push((code, error));
    }
    Some(Alternatives::indexed_errors(alternatives.status.clone(), forwarded))
}

pub(crate) fn matches(m: &Machine, alternatives: &Alternatives<'_>, target: &str) -> Result<Value, Failure> {
    let variants = alternatives.possible(m);
    let mut accepted = Vec::new();
    for &(code, value) in &variants {
        if m.world.ancestors(value.class())?.iter().any(|ancestor| ancestor == target) {
            accepted.push(code);
        }
    }
    Ok(alternatives.predicate(m, accepted, variants.len()))
}

pub(crate) fn intrinsic(m: &mut Machine, owner: &str, name: &str, implicit: bool) -> Result<bool, Failure> {
    let found = m.world.lookup(owner, name, implicit, true, false, None)?;
    Ok(found.is_none_or(|(rid, closure, entry)| {
        closure.is_null() && m.world.snapshot["core_methods"][&entry].as_u64() == Some(rid)
    }))
}

pub(crate) fn send(
    m: &mut Machine, alternatives: &Alternatives<'_>, name: &str, args: &[Value], implicit: bool,
) -> Result<Option<Value>, Failure> {
    if !matches!((name, args),
        ("class" | "message" | "to_s" | "backtrace" | "cause", [])
        | ("is_a?" | "kind_of?", [Value::Class(_)]) | ("equal?", [_])
        | ("respond_to?", [_] | [_, _]))
    {
        return Ok(None);
    }
    let variants = alternatives.possible(m);
    for &(_, error) in &variants {
        if !intrinsic(m, error.class(), name, implicit)?
            || (name == "message" && !intrinsic(m, error.class(), "to_s", false)?)
            || (name == "respond_to?" && crate::reflection::response_hook(&mut m.world, error.class())?.is_some())
        {
            return Ok(None);
        }
    }
    let result = match (name, args) {
        ("class", []) => crate::class_union::make(alternatives.status.clone(),
            variants.iter().map(|&(code, error)| (code, Value::Class(error.class().into()))).collect()),
        ("is_a?" | "kind_of?", [Value::Class(target)]) => matches(m, alternatives, target)?,
        ("respond_to?", _) => {
            let mut accepted = Vec::new();
            for &(code, error) in &variants {
                if crate::reflection::static_response(m, error.class(), args)? == Value::Bool(true) {
                    accepted.push(code);
                }
            }
            alternatives.predicate(m, accepted, variants.len())
        }
        ("equal?", [other]) => {
            let first = variants.first().ok_or("empty exception alternatives")?.1;
            crate::exceptions::same(m, first, other).unwrap_or(Value::Bool(false))
        }
        ("message" | "to_s" | "backtrace" | "cause", []) => {
            if name == "cause" && variants.iter().any(|(_, error)|
                matches!(error, Value::Error { cause, .. } if crate::native_arguments::caller_cause(cause))) {
                return Err("native body reads the caller's exception cause".into());
            }
            let field = |error: &Value| -> Option<Value> {
                let Value::Error { message, backtrace, cause, .. } = error else { return None };
                Some(match name {
                    "message" | "to_s" => m.resolve(message),
                    "backtrace" => backtrace.as_ref().clone(),
                    _ => crate::shared_exceptions::cause(m, error, cause),
                })
            };
            let Some(first) = variants.first().and_then(|&(_, error)| field(error)) else {
                return Ok(None);
            };
            let first = if variants.iter().all(|&(_, error)| field(error).as_ref() == Some(&first)) {
                first
            } else if matches!(name, "message" | "to_s") {
                let fields = variants.iter().map(|&(_, error)| field(error)).collect::<Option<Vec<_>>>();
                let Some(shared) = fields.and_then(|fields| shared_message(m, &fields)) else {
                    return Ok(None);
                };
                shared
            } else {
                return Ok(None);
            };
            if name == "message" {
                for &(_, error) in &variants {
                    crate::dynamic::verify(m, error.class(), "to_s", false)?;
                }
            }
            if name == "backtrace" {
                crate::backtrace_values::expose(m, first)
            } else {
                first
            }
        }
        _ => return Ok(None),
    };
    for &(_, error) in &variants {
        crate::dynamic::verify(m, error.class(), name, implicit)?;
    }
    Ok(Some(result))
}

/// Read the same String header through a single runtime-encoding view.
/// Keep distinct headers and mixed frozen states in source control flow.
fn shared_message(m: &Machine, fields: &[Value]) -> Option<Value> {
    let mut arena = m.expressions.borrow_mut();
    if !arena.shared_string_retags {
        return None;
    }
    let view = |value: &Value| {
        let Value::Dynamic { id, types: Types::BYTES } = value else { return None };
        let Expr::NativeErrorField { pointer, field: 2, frozen, .. } = arena.nodes.get(id.0 as usize)?
        else { return None };
        Some((pointer.clone(), *frozen))
    };
    let first = view(fields.first()?)?;
    if !fields.iter().all(|value| view(value).as_ref() == Some(&first)) {
        return None;
    }
    let (pointer, frozen) = first;
    Some(arena.intern(Expr::NativeErrorField { pointer, field: 2, encoding: None, frozen }, Types::BYTES))
}

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, serde::Serialize, serde::Deserialize)]
pub(crate) struct ArgumentCase {
    code: u32,
    class: Rc<str>,
    encoding: Option<crate::expr::Encoding>,
    frozen: bool,
    pub(crate) cause: Option<Box<crate::native_arguments::Shape>>,
}

impl ArgumentCase {
    pub(crate) fn code(&self) -> u32 { self.code }

    pub(crate) fn with_code(&self, code: u32) -> Self {
        Self { code, ..self.clone() }
    }

    pub(crate) fn from_concrete(shape: &crate::native_arguments::Shape, code: u32) -> Option<Self> {
        if shape.depends_on_caller() { return None; }
        let crate::native_arguments::Shape::Concrete {
            class, encoding, frozen, cause, message: true, trace: true,
        } = shape else { return None };
        Some(Self { code, class: class.clone(), encoding: *encoding, frozen: *frozen, cause: cause.clone() })
    }

}

pub(crate) fn argument(
    m: &Machine, alternatives: &Alternatives<'_>, keep_codes: bool,
) -> Result<(Value, Value, Vec<ArgumentCase>), Failure> {
    let mut pointer = None;
    let mut shape = Vec::new();
    for (code, error) in alternatives.possible(m) {
        let Value::Error { class, message, identity, cause, .. } = error else { unreachable!() };
        let (source, _) = crate::exceptions::native_parts(identity).ok_or("native exception argument identity")?;
        if m.resolve(message) != **message
            || pointer.replace(source).is_some_and(|prior| prior != source)
        {
            return Err("native exception argument needs a shared unmodified exception".into());
        }
        let cause = crate::shared_exceptions::cause(m, error, cause);
        let arena = m.expressions.borrow();
        shape.push(ArgumentCase {
            code, class: class.clone(), encoding: arena.encoding(message),
            frozen: m.state.frozen_bytes.contains(message),
            cause: crate::native_arguments::describe_cause(&arena, &m.state, &cause, 0)?,
        });
    }
    let pointer = pointer.ok_or("empty native exception argument")?.clone();
    // A partitioned formal already has a local numbering. Bind directly
    // to the original status rather than building two consecutive maps.
    if keep_codes || shape.len() > 16 {
        return Ok((alternatives.status.clone(), pointer, shape));
    }

    // Transport a local exception discriminant. A status number assigned
    // by an upstream native function is not part of this callee's shape.
    let mut groups = BTreeMap::<ArgumentCase, Vec<u32>>::new();
    for mut case in shape {
        let original = std::mem::take(&mut case.code);
        groups.entry(case).or_default().push(original);
    }
    let (shape, codes): (Vec<_>, Vec<_>) = groups.into_iter().enumerate()
        .map(|(index, (mut case, codes))| {
            case.code = index as u32 + 1;
            (case, codes)
        }).unzip();
    if shape.iter().zip(&codes).all(|(case, codes)| codes.as_slice() == [case.code]) {
        return Ok((alternatives.status.clone(), pointer, shape));
    }
    let mut remapped = Value::int(shape.len() as i64);
    // Reaching the send proves one of the remaining source codes. The
    // last group is the default without introducing a new error path.
    for (case, codes) in shape.iter().zip(codes).rev().skip(1) {
        let condition = alternatives.test(m, codes);
        remapped = m.expressions.borrow_mut().select(
            condition, Value::int(i64::from(case.code)), remapped,
        )?;
    }
    Ok((remapped, pointer, shape))
}

pub(crate) fn formal(m: &Machine, shape: &[ArgumentCase], status: Value, pointer: Value) -> Value {
    let mut arena = m.expressions.borrow_mut();
    let trace = arena.fresh(
        Expr::NativeErrorField { pointer: pointer.clone(), field: 3, encoding: None, frozen: false }, Types::ARRAY,
    );
    let mut messages = Vec::new();
    let mut causes = Vec::new();
    let cases = shape.iter().map(|case| {
        let key = (case.encoding, case.frozen);
        let message = if let Some((_, value)) = messages.iter().find(|(shape, _)| *shape == key) {
            Value::clone(value)
        } else {
            let value = arena.fresh(
                Expr::NativeErrorField { pointer: pointer.clone(), field: 2, encoding: case.encoding, frozen: case.frozen },
                Types::BYTES,
            );
            messages.push((key, value.clone()));
            value
        };
        let cause = case.cause.as_deref().map_or(Value::Nil, |shape| {
            if let Some((_, value)) = causes.iter().find(|(other, _)| *other == shape) {
                return Value::clone(value);
            }
            let pointer = crate::shared_exceptions::field(&mut arena, pointer.clone(), 4, Types(0));
            let value = shape.view(&mut arena, pointer);
            causes.push((shape, value.clone()));
            value
        });
        (case.code, Value::Error {
            class: case.class.clone(), message: Box::new(message),
            identity: Box::new(crate::exceptions::native_identity(pointer.clone(), false)),
            backtrace: Box::new(trace.clone()), cause: Box::new(cause), cause_explicit: true,
        })
    }).collect::<Vec<_>>();
    Alternatives::make(EXCEPTION, status, cases)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::World;

    #[test]
    fn forwarding_preserves_identity_and_normalizes_the_cause_contract() {
        let m = Machine::new(World::new(serde_json::json!({
            "classes": {}, "methods": {}, "objects": [], "ireps": []
        })).unwrap()).unwrap();
        let error = |class: &str, pointer, cause| Value::Error {
            class: class.into(), message: Box::new(Value::text("message")),
            identity: Box::new(crate::exceptions::native_identity(Value::int(pointer), true)),
            backtrace: Box::new(Value::Nil), cause: Box::new(cause), cause_explicit: true,
        };
        let cause = error("ArgumentError", 17, Value::Nil);
        let first = error("RuntimeError", 42, cause.clone());
        let make = |other| Alternatives::indexed_errors(Value::int(2), [(1, first.clone()), (2, other)]);
        assert!(shared_return(&m, &make(error("RangeError", 85, cause.clone()))).is_none());

        let forwarded = shared_return(&m, &make(error("RangeError", 42, cause))).unwrap();
        for (_, error) in Alternatives::exception(&forwarded).unwrap().possible(&m) {
            let Value::Error { identity, .. } = error else { panic!("missing exception"); };
            assert_eq!(crate::exceptions::native_parts(identity), Some((&Value::int(42), false)));
        }
    }

    #[test]
    fn native_argument_shape_ignores_the_producers_status_numbers() {
        let m = Machine::new(World::new(serde_json::json!({
            "classes": {}, "methods": {}, "objects": [], "ireps": []
        })).unwrap()).unwrap();
        let pointer = Value::int(42);
        let error = |class: &str| Value::Error {
            class: class.into(), message: Box::new(Value::text("message")),
            identity: Box::new(crate::exceptions::native_identity(pointer.clone(), false)),
            backtrace: Box::new(Value::Nil), cause: Box::new(Value::Nil), cause_explicit: true,
        };
        let make = |first, second| Alternatives::make(EXCEPTION, Value::int(11), [
            (first, error("RuntimeError")), (second, error("ArgumentError")),
        ]);
        let first = make(11, 12);
        let second = make(9, 11);
        let (status_a, pointer_a, shape_a) = argument(&m, &Alternatives::exception(&first).unwrap(), false).unwrap();
        let (status_b, pointer_b, shape_b) = argument(&m, &Alternatives::exception(&second).unwrap(), false).unwrap();
        assert_eq!(pointer_a, pointer);
        assert_eq!(pointer_a, pointer_b);
        assert_eq!(shape_a, shape_b);
        assert_eq!(shape_a.iter().map(|case| (case.code, case.class.as_ref())).collect::<Vec<_>>(),
            [(1, "ArgumentError"), (2, "RuntimeError")]);
        assert_ne!(status_a, status_b);
    }
}
