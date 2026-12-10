//! Scalar replacement of read-only local object graphs passed to native calls.
use crate::{
    builtins::Failure, opaque_identity, request_resources::Resource,
    state::{Instance, State},
    value::Value,
};
use std::{collections::HashSet, rc::Rc};

const LIMIT: usize = 32;

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
enum Field {
    Scalar(Value),
    Object(usize),
    Identity(usize),
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct Object {
    class: String,
    kind: String,
    fields: Vec<(String, Field)>,
    site: Vec<(String, Field)>,
    frozen: bool,
    resource: Option<Resource>,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) struct Borrow {
    objects: Vec<Object>,
    roots: Vec<(Vec<u8>, usize)>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Formal {
    objects: Vec<(u64, Rc<Instance>, bool)>,
    roots: Vec<(Value, Value)>,
}

impl Borrow {
    pub(crate) fn environment(state: &State, other_inputs: &[&Value]) -> Option<Self> {
        let mut roots = state.env.iter().filter_map(|(key, value)| {
            let Value::Bytes(key) = key else { return None };
            let object = state.object(value).ok()?;
            (object.kind == "Instance" && !object.class.starts_with("Host::")
                && state.env_presence.get(&Value::Bytes(key.clone())) == Some(&Value::Bool(true)))
                .then_some((key.as_slice(), value))
        }).collect::<Vec<_>>();
        roots.sort_unstable_by(|(left, _), (right, _)| left.cmp(right));
        if roots.is_empty() || roots.len() > LIMIT {
            return None;
        }
        Self::capture_roots(state, &roots, other_inputs)
    }

    pub(crate) fn capture(state: &State, root: &Value, other_inputs: &[&Value]) -> Option<Self> {
        if state.object(root).ok()?.kind != "Instance" {
            return None;
        }
        let mut roots = state.env.iter().filter_map(|(key, value)| {
            match key {
                Value::Bytes(key) if value == root => Some((key.as_slice(), root)),
                _ => None,
            }
        }).collect::<Vec<_>>();
        roots.sort_unstable_by(|(left, _), (right, _)| left.cmp(right));
        if roots.is_empty() {
            roots.push((b"", root));
        }
        Self::capture_roots(state, &roots, other_inputs)
    }

    fn capture_roots(state: &State, roots: &[(&[u8], &Value)], other_inputs: &[&Value]) -> Option<Self> {
        let mut ids = Vec::new();
        let mut objects = Vec::new();
        let mut bindings = Vec::with_capacity(roots.len());
        for &(key, value) in roots {
            let Field::Object(index) = encode(state, value, &mut ids, &mut objects)? else { return None };
            bindings.push((key.to_vec(), index));
        }
        let objects = objects.into_iter().collect::<Option<Vec<_>>>()?;
        let borrowed = ids.into_iter().collect();
        let external_env = state.env.iter().filter(|(key, value)| {
            let Value::Bytes(bytes) = key else { return true };
            let admitted_root = roots.iter().any(|&(root_key, root)| {
                bytes.as_slice() == root_key && *value == root
            });
            !admitted_root && Resource::identify(state, value).is_none_or(|resource| {
                bytes.as_slice() != resource.key().as_bytes()
                    || !objects.iter().any(|node| node.resource == Some(resource))
            })
        });
        let external = external_env.flat_map(|(key, value)| [key, value])
            .chain(other_inputs.iter().copied()).chain(external_roots(state));
        if reaches(external, state, &borrowed) {
            return None;
        }
        Some(Self { objects, roots: bindings })
    }

    pub(crate) fn bind(
        &self, state: &mut State, environment: bool, body: Option<&Value>,
    ) -> Result<(Value, Formal), Failure> {
        let mut refs = Vec::with_capacity(self.objects.len());
        let mut roots = Vec::new();
        for object in &self.objects {
            let reference = if let Some(resource) = object.resource {
                let key = Value::text(resource.key());
                let reference = match state.env.get(&key) {
                    Some(value) if Resource::identify(state, value) == Some(resource) => value.clone(),
                    Some(_) => return Err("borrowed request resource binding differs".into()),
                    None => resource.allocate(state, body)?,
                };
                roots.push((key, reference.clone()));
                reference
            } else {
                let (reference, next) = state.allocate(&object.class, &object.kind, Default::default(), vec![]);
                *state = next;
                reference
            };
            refs.push(reference);
        }
        if environment {
            roots.extend(self.roots.iter().map(|(key, index)| {
                (Value::Bytes(Rc::new(key.clone())), refs[*index].clone())
            }));
        }
        for (key, value) in &roots {
            state.bind_env(key.clone(), value.clone(), true);
        }
        let decode = |field: &Field| match field {
            Field::Scalar(value) => value.clone(),
            Field::Object(index) => refs[*index].clone(),
            Field::Identity(index) => opaque_identity::token(&refs[*index]),
        };
        let mut objects = Vec::with_capacity(refs.len());
        for (reference, object) in refs.iter().zip(&self.objects) {
            let id = reference.local()?;
            if object.resource.is_none() {
                let entry = Rc::make_mut(state.heap.get_mut(&id).expect("borrowed object allocation"));
                entry.ivars.extend(object.fields.iter().map(|(name, field)| (name.clone(), decode(field))));
                entry.site.extend(object.site.iter().map(|(name, field)| (name.clone(), decode(field))));
                if object.frozen {
                    state.frozen.insert(id);
                }
            }
            objects.push((id, state.heap[&id].clone(), object.frozen));
        }
        Ok((refs[self.roots[0].1].clone(), Formal { objects, roots }))
    }

    pub(crate) fn keys(&self) -> Vec<String> {
        let mut keys = self.roots.iter().map(|(key, _)| String::from_utf8_lossy(key).into_owned()).collect::<Vec<_>>();
        keys.extend(self.objects.iter().filter_map(|node| Some(node.resource?.key().to_owned())));
        keys
    }
}

impl Formal {
    pub(crate) fn verify(&self, state: &State, value: &Value) -> Result<(), Failure> {
        for (id, original, frozen) in &self.objects {
            if state.heap.get(id) != Some(original) || state.frozen.contains(id) != *frozen
                || state.runtime_arrays.contains_key(id) || state.runtime_hashes.contains_key(id)
                || state.escaped_arrays.contains(id)
            {
                return Err("native body changes a borrowed environment object".into());
            }
        }
        for (key, original) in &self.roots {
            if state.env.get(key) != Some(original) || state.env_presence.get(key) != Some(&Value::Bool(true)) {
                return Err("native body changes a borrowed environment binding".into());
            }
        }
        let borrowed = self.objects.iter().map(|(id, ..)| *id).collect();
        let env = state.env.iter().filter(|(key, _)| !self.roots.iter().any(|(root, _)| root == *key))
            .map(|(_, value)| value);
        if reaches(std::iter::once(value).chain(env).chain(external_roots(state)), state, &borrowed) {
            return Err("native body exposes a borrowed environment object".into());
        }
        Ok(())
    }
}

fn encode(
    state: &State, value: &Value, ids: &mut Vec<u64>, objects: &mut Vec<Option<Object>>,
) -> Option<Field> {
    let id = match value {
        Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Symbol(_) => {
            return Some(Field::Scalar(value.clone()));
        }
        Value::Record(kind, fields) if kind.as_ref() == opaque_identity::KIND => {
            let [reference @ Value::Local(_)] = fields.as_slice() else { return None };
            let Field::Object(index) = encode(state, reference, ids, objects)? else { return None };
            return Some(Field::Identity(index));
        }
        Value::Local(id) => *id,
        _ => return None,
    };
    if let Some(index) = ids.iter().position(|known| *known == id) {
        return Some(Field::Object(index));
    }
    let object = state.object(value).ok()?;
    let resource = Resource::identify(state, value);
    if ids.len() == LIMIT || object.ivars.len() > LIMIT || object.site.len() > LIMIT
        || !matches!(object.kind.as_str(), "Instance" | "Hash" | "Array" | "OpaqueMonitor")
        || !object.pairs.is_empty() || !object.data.is_empty() || object.default != Value::Nil
        || state.escaped_arrays.contains(&id)
        || object.class.starts_with("Host::") && resource.is_none()
    {
        return None;
    }
    let index = ids.len();
    ids.push(id);
    objects.push(None);
    let mut fields = |fields: &indexmap::IndexMap<String, Value>| {
        fields.iter().map(|(key, value)| Some((key.clone(), encode(state, value, ids, objects)?)))
            .collect::<Option<Vec<_>>>()
    };
    let (fields, site) = if resource.is_some() {
        (vec![], vec![])
    } else {
        (fields(&object.ivars)?, fields(&object.site)?)
    };
    objects[index] = Some(Object {
        class: object.class.clone(), kind: object.kind.clone(),
        fields, site, frozen: state.frozen.contains(&id), resource,
    });
    Some(Field::Object(index))
}

fn external_roots(state: &State) -> impl Iterator<Item = &Value> {
    state.world_ivars.iter().flat_map(|(owner, fields)| std::iter::once(owner).chain(fields.values()))
        .chain(state.aliases.iter().flat_map(|(key, value)| [key, value]))
        .chain(state.capture_cells.values())
}

fn reaches<'a>(roots: impl Iterator<Item = &'a Value>, state: &State, borrowed: &HashSet<u64>) -> bool {
    let mut scan = crate::reference_scan::Scan::default();
    let mut pending = Vec::new();
    for value in roots {
        scan.value(value, &mut pending);
    }
    let mut seen = HashSet::new();
    while let Some(id) = pending.pop() {
        if borrowed.contains(&id) {
            return true;
        }
        if seen.insert(id) {
            if let Some(object) = state.heap.get(&id) {
                scan.object(object, &mut pending);
            }
            for value in state.runtime_arrays.get(&id).into_iter().chain(state.runtime_hashes.get(&id)) {
                scan.value(value, &mut pending);
            }
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bind(state: &mut State, key: &str, value: &Value) {
        let key = Value::text(key);
        state.bind_env(key, value.clone(), true);
    }

    fn graph(mut state: State) -> (State, Value, Value, Value) {
        let body = Value::text("body");
        let errors = Resource::Errors.allocate(&mut state, Some(&body)).unwrap();
        let input = Resource::Input.allocate(&mut state, Some(&body)).unwrap();
        let (left, state) = state.allocate("Left", "Instance", Default::default(), vec![]);
        let (right, state) = state.allocate("Right", "Instance", Default::default(), vec![]);
        let mut state = state.write(&left, "@child", right.clone()).unwrap()
            .write(&right, "@parent", left.clone()).unwrap()
            .write(&right, "@identity", opaque_identity::token(&left)).unwrap()
            .write(&left, "@errors", errors).unwrap()
            .write(&right, "@input", input.clone()).unwrap()
            .freeze(&right).unwrap();
        bind(&mut state, "x.left", &left);
        bind(&mut state, "x.alias", &left);
        bind(&mut state, "x.right", &right);
        (state, left, right, input)
    }

    #[test]
    fn binds_multiple_roots_cycles_and_resources_independent_of_allocation_ids() {
        let (state, ..) = graph(State::default());
        let (_, offset) = State::default().allocate("Offset", "Instance", Default::default(), vec![]);
        let (shifted, ..) = graph(offset);
        let borrow = Borrow::environment(&state, &[]).unwrap();
        assert_eq!(borrow, Borrow::environment(&shifted, &[]).unwrap());

        let (_, mut child) = State::default().allocate("Offset", "Instance", Default::default(), vec![]);
        let body = Value::text("child request bytes");
        let errors = Resource::Errors.allocate(&mut child, None).unwrap();
        let (_, formal) = borrow.bind(&mut child, true, Some(&body)).unwrap();
        let left = child.env[&Value::text("x.left")].clone();
        let right = child.env[&Value::text("x.right")].clone();
        let input = child.env[&Value::text("rack.input")].clone();
        assert_eq!(child.env[&Value::text("x.alias")], left);
        assert_eq!(child.object(&left).unwrap().ivars["@child"], right);
        assert_eq!(child.object(&right).unwrap().ivars["@parent"], left);
        assert_eq!(child.object(&right).unwrap().ivars["@identity"], opaque_identity::token(&left));
        assert_eq!(child.object(&left).unwrap().ivars["@errors"], errors);
        assert_eq!(child.object(&right).unwrap().ivars["@input"], input);
        assert_eq!(child.object(&input).unwrap().ivars["@bytes"], body);
        assert!(child.frozen.contains(&right.local().unwrap()));
        assert!(formal.verify(&child, &Value::Bool(true)).is_ok());
        assert!(formal.verify(&child, &opaque_identity::token(&left)).is_err());
        assert!(formal.verify(&child.write(&left, "@child", Value::Nil).unwrap(), &Value::Nil).is_err());
        assert!(formal.verify(&child.write(&input, "@position", Value::int(1)).unwrap(), &Value::Nil).is_err());
        bind(&mut child, "x.alias", &Value::Nil);
        assert!(formal.verify(&child, &Value::Nil).is_err());
    }

    #[test]
    fn declines_external_aliases_noncanonical_resources_and_unrepresented_storage() {
        let (state, left, right, input) = graph(State::default());
        let (array, with_array) = state.allocate("Array", "Array", Default::default(), vec![left.clone()]);
        assert!(Borrow::environment(&with_array, &[&array]).is_none());
        let mut captured = state.clone();
        captured.capture_cells.insert(0, right);
        assert!(Borrow::environment(&captured, &[]).is_none());
        let mut modified = state.write(&input, "@position", Value::int(1)).unwrap();
        assert!(Borrow::environment(&modified, &[]).is_none());
        bind(&mut modified, "rack.input", &Value::Nil);
        assert!(Borrow::environment(&modified, &[]).is_none());
        let invalid = state.write(&left, "@field", Value::text("non-scalar")).unwrap();
        assert!(Borrow::environment(&invalid, &[]).is_none());
        let mut external = state;
        bind(&mut external, "outside", &input);
        assert!(Borrow::environment(&external, &[]).is_none());
    }
}
