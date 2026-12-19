//! Allocate one pair of request-local resources before analyzing the Rack entry.
//!
//! Outlined calls and their continuations carry the same State. Reads use the
//! current environment binding and retain object identity and cursor writes.
use crate::{builtins::Failure, expr::{Encoding, Expr, Expressions, Types}, state::State, value::Value};
use indexmap::IndexMap;

const INPUT: &str = "rack.input";
const ERRORS: &str = "rack.errors";

pub(crate) fn is_default(key: &[u8]) -> bool {
    key == INPUT.as_bytes() || key == ERRORS.as_bytes()
}

const ORIGIN: &str = "canonical_request_resource";

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) enum Resource {
    Input,
    Errors,
}

impl Resource {
    pub(crate) fn for_key(key: &str) -> Option<Self> {
        match key {
            INPUT => Some(Self::Input),
            ERRORS => Some(Self::Errors),
            _ => None,
        }
    }
    pub(crate) fn key(self) -> &'static str {
        match self {
            Self::Input => INPUT,
            Self::Errors => ERRORS,
        }
    }

    fn class(self) -> &'static str {
        match self {
            Self::Input => "Host::Rack::Input",
            Self::Errors => "Host::Rack::Errors",
        }
    }

    pub(crate) fn identify(state: &State, value: &Value) -> Option<Self> {
        let resource = Self::recognize(state, value)?;
        let object = state.object(value).ok()?;
        (resource == Self::Errors || object.ivars.get("@position") == Some(&Value::int(0)))
            .then_some(resource)
    }

    // A retained input remains usable after env["rack.input"] is rebound.
    pub(crate) fn owns(self, object: &crate::state::Instance) -> bool {
        object.class == self.class() && object.kind == "Instance"
            && object.site.get(ORIGIN) == Some(&Value::Bool(true))
    }

    pub(crate) fn recognize(state: &State, value: &Value) -> Option<Self> {
        let object = state.object(value).ok()?;
        let resource = match object.class.as_str() {
            "Host::Rack::Input" => Self::Input,
            "Host::Rack::Errors" => Self::Errors,
            _ => return None,
        };
        let key = Value::text(resource.key());
        if state.env.get(&key) != Some(value)
            || state.env_presence.get(&key) != Some(&Value::Bool(true))
            || state.frozen.contains(&value.local().ok()?)
            || !resource.owns(object) || !object.data.is_empty()
            || !object.pairs.is_empty() || object.default != Value::Nil
        {
            return None;
        }
        let valid = match resource {
            Self::Input => object.ivars.len() == 2
                && object.ivars.contains_key("@bytes")
                && object.ivars.contains_key("@position")
                && bounded_cursor(object),
            Self::Errors => object.ivars.is_empty(),
        };
        valid.then_some(resource)
    }

    pub(crate) fn allocate(self, state: &mut State, body: Option<&Value>) -> Result<Value, Failure> {
        let fields = match self {
            Self::Input => IndexMap::from([
                ("@bytes".into(), body.ok_or("borrowed Rack input needs request bytes")?.clone()),
                ("@position".into(), Value::int(0)),
            ]),
            Self::Errors => IndexMap::new(),
        };
        let (value, next) = state.allocate(self.class(), "Instance", fields, vec![]);
        *state = next.update(&value, |object| {
            object.site.insert(ORIGIN.into(), Value::Bool(true));
            if self == Self::Input {
                object.site.insert("bounded_input_cursor".into(), Value::Bool(true));
            }
        })?;
        let key = Value::text(self.key());
        state.bind_env(key, value.clone(), true);
        Ok(value)
    }

    pub(crate) fn transport(
        self, machine: &mut crate::machine::Machine, reference: &Value,
    ) -> Result<(Value, Option<crate::runtime_hashes::Allocation>), Failure> {
        if Self::recognize(&machine.state, reference) != Some(self) {
            return Err("native Rack resource is not canonical".into());
        }
        if self == Self::Errors {
            return Ok((Value::Nil, None));
        }
        let source = body(&mut machine.expressions.borrow_mut(), machine.rack_binary);
        let object = machine.state.object(reference)?;
        if object.ivars.get("@bytes") != Some(&source) {
            return Err("native Rack input does not use the request body".into());
        }
        let position = object.ivars.get("@position").ok_or("missing Rack input cursor")?;
        use crate::request_environment::{Domain, prepare_cell, shared};
        if let Some((pointer, _)) = shared(position) {
            return Ok((pointer.clone(), None));
        }
        let (low, high) = machine.expressions.borrow().integer_interval(position, 64)
            .ok_or("native Rack input cursor needs a bounded Integer")?;
        if low < 0 || high > i128::from(u32::MAX) {
            return Err("native Rack input cursor exceeds the request size range".into());
        }
        let (binding, allocation) = prepare_cell(machine, position, Value::Bool(true), Domain::cursor());
        let pointer = shared(&binding).ok_or("missing shared Rack cursor")?.0.clone();
        machine.state = machine.state.write(reference, "@position", binding)?;
        Ok((pointer, Some(allocation)))
    }
}

pub(crate) fn bounded_cursor(object: &crate::state::Instance) -> bool {
    use crate::request_environment::{Domain, shared};
    object.site.get("bounded_input_cursor") == Some(&Value::Bool(true))
        || object.ivars.get("@position").and_then(shared)
            .is_some_and(|(_, domain)| domain == Domain::cursor())
}

pub(crate) fn body(arena: &mut Expressions, binary: bool) -> Value {
    let body = arena.intern(Expr::Body, Types::BYTES);
    if binary {
        arena.encoded(body, Encoding::Binary, Types::BYTES)
    } else {
        body
    }
}

pub(crate) fn seed(state: &mut State, body: Value) -> Result<(), Failure> {
    for resource in [Resource::Input, Resource::Errors] {
        resource.allocate(state, Some(&body))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_input_alias_keeps_its_origin_after_env_replacement() {
        let mut state = State::default();
        let input = Resource::Input.allocate(&mut state, Some(&Value::text("body"))).unwrap();
        assert_eq!(Resource::recognize(&state, &input), Some(Resource::Input));

        let fields = state.object(&input).unwrap().ivars.clone();
        let (replacement, mut state) = state.allocate("Host::Rack::Input", "Instance", fields, vec![]);
        state.bind_env(Value::text("rack.input"), replacement.clone(), true);
        assert!(Resource::Input.owns(state.object(&input).unwrap()));
        assert!(!Resource::Input.owns(state.object(&replacement).unwrap()));
        assert_eq!(Resource::recognize(&state, &input), None);
        assert_eq!(Resource::recognize(&state, &replacement), None);
    }
}
