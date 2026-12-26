//! Exact identities returned by every normal exit of a native activation.
use crate::{builtins::Failure, machine::Machine, state::State, value::Value};

const PROJECTED_OBJECT: &str = "native projected object";
const PROJECTED_ARRAY: &str = "native projected Array";

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Exact {
    Argument(usize),
    Constant(Value),
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct ResultFact {
    exact: Option<Exact>,
    runtime: bool,
    opaque: bool,
    differs: bool,
}

impl ResultFact {
    pub(crate) fn observe(&mut self, value: Option<Exact>) {
        self.opaque |= value.as_ref().is_some_and(|value| matches!(value,
            Exact::Constant(value) if opaque(value)));
        match value {
            None => self.runtime = true,
            Some(value) => match &self.exact {
                Some(previous) => self.differs |= *previous != value,
                None => self.exact = Some(value),
            },
        }
    }

    pub(crate) fn validate(&self) -> Result<(), Failure> {
        if self.opaque && (self.runtime || self.differs) {
            return Err("native normal results do not share one exact identity".into());
        }
        Ok(())
    }

    pub(crate) fn resolve(&self, args: &[Value]) -> Option<Value> {
        if self.runtime || self.differs {
            return None;
        }
        match self.exact.as_ref()? {
            Exact::Argument(index) => args.get(*index).cloned(),
            Exact::Constant(value) => Some(value.clone()),
        }
    }

    pub(crate) fn description(&self) -> Option<&'static str> {
        if self.runtime || self.differs { return None; }
        match self.exact.as_ref()? {
            Exact::Argument(_) => Some("argument"),
            Exact::Constant(Value::Saved(_) | Value::Class(_)) => Some("saved_identity"),
            Exact::Constant(value) if is_projected_object(value) => Some("projected_object"),
            Exact::Constant(value) if is_projected_array(value) => Some("projected_array"),
            Exact::Constant(_) => Some("literal"),
        }
    }
}

pub(crate) fn identify(args: &[Value], value: &Value) -> Option<Exact> {
    if matches!(value, Value::Nil | Value::Bool(_) | Value::Integer(_)) || opaque(value) {
        return Some(Exact::Constant(value.clone()));
    }
    let index = args.iter().position(|argument| argument == value)?;
    // This shortcut applies only to unmodified byte inputs. Integer and
    // Boolean literals are handled above and other values use the wire result.
    crate::expr::types(value).is_some_and(|types| types.subset(crate::expr::Types::OPTIONAL_BYTES))
        .then_some(Exact::Argument(index))
}

/// A new Array of projected fields can return their original Ruby identities,
/// including a Hash subclass whose runtime storage carries only a Hash tag.
pub(crate) fn projected_array(
    machine: &Machine, receiver: &Value, value: &Value, first_local: u64,
) -> Option<Value> {
    let id = value.local().ok()?;
    let state = &machine.state;
    if id < first_local || state.frozen.contains(&id) || state.escaped_arrays.contains(&id) {
        return None;
    }
    let tuple = state.object(value).ok()?;
    if tuple.class != "Array" || tuple.kind != "Array" || !tuple.ivars.is_empty() || !tuple.site.is_empty() {
        return None;
    }
    let fields = &state.object(receiver).ok()?.ivars;
    let mut includes_shared_subclass = false;
    let items = tuple.data.iter().map(|item| {
        let item = machine.resolve(item);
        let field = fields.iter().find(|(_, value)| **value == item);
        if let Some((name, _)) = field {
            includes_shared_subclass |= item.local().ok().is_some_and(|id|
                state.runtime_hashes.contains_key(&id) &&
                    state.heap.get(&id).is_some_and(|object| object.class != "Hash"));
            return Some(Value::Symbol(name.as_str().into()));
        }
        matches!(item, Value::Nil | Value::Bool(_) | Value::Integer(_)).then_some(item)
    }).collect::<Option<Vec<_>>>()?;
    includes_shared_subclass.then_some(Value::Record(PROJECTED_ARRAY.into(), items.into()))
}

fn projected_items(value: &Value) -> Option<&[Value]> {
    match value {
        Value::Record(kind, items) if kind.as_ref() == PROJECTED_ARRAY => Some(items),
        _ => None,
    }
}

pub(crate) fn is_projected_array(value: &Value) -> bool {
    projected_items(value).is_some()
}

pub(crate) fn restore_projected_array(
    state: &mut State, receiver: &Value, template: Value,
) -> Result<Value, Failure> {
    let Some(items) = projected_items(&template) else { return Ok(template) };
    let object = state.object(receiver)?;
    let values = items.iter().map(|item| match item {
        Value::Symbol(field) => object.ivars.get(field.as_ref()).cloned().ok_or("native result field is missing"),
        literal => Ok(literal.clone()),
    }).collect::<Result<Vec<_>, _>>()?;
    let (array, next) = state.allocate("Array", "Array", Default::default(), values);
    *state = next;
    Ok(array)
}

// A result can name an input by a stable root and path. Allocation IDs
// belong to one activation and must never enter a reusable result fact.
pub(crate) fn projected_object(argument: Option<usize>, path: &[String]) -> Value {
    let root = argument.map_or(Value::Nil, |index| Value::int(index as i64));
    let fields = std::iter::once(root).chain(path.iter().map(|s| Value::Symbol(s.as_str().into()))).collect();
    Value::Record(PROJECTED_OBJECT.into(), std::rc::Rc::new(fields))
}

pub(crate) fn is_projected_object(value: &Value) -> bool {
    matches!(value, Value::Record(name, _) if name.as_ref() == PROJECTED_OBJECT)
}

pub(crate) fn restore_projection(
    state: &mut State, call: &crate::machine::Call, template: Value,
) -> Result<Value, Failure> {
    if !is_projected_object(&template) {
        return restore_projected_array(state, &call.receiver, template);
    }
    let Value::Record(_, parts) = &template else { unreachable!() };
    let mut current = match &parts[0] {
        Value::Nil => &call.receiver,
        index => call.args.get(index.small()? as usize).ok_or("missing projected result argument")?,
    };
    for field in &parts[1..] {
        let Value::Symbol(name) = field else { return Err("invalid projected result path".into()) };
        current = crate::projection_reads::field_value(state.object(current)?, name)
            .ok_or("missing projected result field")?;
    }
    Ok(current.clone())
}

pub(crate) fn opaque(value: &Value) -> bool {
    matches!(value, Value::Saved(_) | Value::Class(_) | Value::Symbol(_) | Value::Environment)
        || matches!(value, Value::Integer(_) if value.small().is_err())
        || is_projected_array(value) || is_projected_object(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::expr::{Expr, Types};
    use serde_json::json;

    #[test]
    fn rebuilds_a_fresh_array_using_each_callers_original_fields() {
        let world = crate::world::World::new(json!({
            "classes": {}, "methods": {}, "objects": [], "ireps": []
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let allocate_receiver = |machine: &mut Machine, status, body: Value| {
            let (headers, state) = machine.state.allocate("HeaderTable", "Hash", Default::default(), vec![]);
            let (receiver, state) = state.allocate("Response", "Instance", [
                ("@status".into(), Value::int(status)), ("@headers".into(), headers.clone()),
                ("@body".into(), body),
            ].into_iter().collect(), vec![]);
            machine.state = state;
            let pointer = machine.expressions.borrow_mut().fresh(Expr::HeapParameter { values: Types::BYTES }, Types::HASH);
            machine.state.runtime_hashes.insert(headers.local().unwrap(), pointer);
            (receiver, headers)
        };

        let body = Value::text("formal");
        let (formal, headers) = allocate_receiver(&mut machine, 200, body.clone());
        let first = machine.state.next_id;
        let (array, state) = machine.state.allocate("Array", "Array", Default::default(),
            vec![Value::int(200), headers, body]);
        machine.state = state;

        let result = projected_array(&machine, &formal, &array, first).unwrap();
        assert!(opaque(&result));
        assert!(projected_array(&machine, &formal, &array, first + 1).is_none());
        machine.state.frozen.insert(first);
        assert!(projected_array(&machine, &formal, &array, first).is_none());

        let mut summary = ResultFact::default();
        summary.observe(Some(Exact::Constant(result.clone())));
        summary.observe(Some(Exact::Constant(result.clone())));
        assert!(summary.validate().is_ok());
        let mut fallback = summary.clone();
        fallback.observe(None);
        assert!(fallback.validate().is_err());
        summary.observe(Some(Exact::Constant(Value::Nil)));
        assert!(summary.validate().is_err());

        for (status, message) in [(200, "first"), (403, "second")] {
            let body = Value::text(message);
            let (receiver, headers) = allocate_receiver(&mut machine, status, body.clone());
            let returned = restore_projected_array(&mut machine.state, &receiver, result.clone()).unwrap();
            assert_ne!(array, returned);
            assert_eq!(
                machine.state.object(&returned).unwrap().data,
                [Value::int(status), headers, body]
            );
        }
    }
}
