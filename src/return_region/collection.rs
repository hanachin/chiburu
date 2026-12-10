//! Describe one exit's private Ruby objects in root-first discovery order.
//! The caller can share a continuation only when every exit has the same
//! keys, insertion order, and reference edges. Only leaves cross the region.
use crate::{
    expr::{self, Types},
    machine::Machine,
    state::{Instance, State},
    value::Value,
};
use indexmap::IndexSet;

#[derive(PartialEq, Eq)]
pub(crate) struct Shape(Vec<Node>);

#[derive(PartialEq, Eq)]
struct Node {
    // Keep the Ruby class, storage kind and Hash lookup metadata together.
    // All Ruby references are removed from this template and described below.
    template: Instance,
    ivars: Vec<(String, Field)>,
    data: Vec<Field>,
    pairs: Vec<(Value, Field)>,
    default: Field,
    frozen: bool,
}

#[derive(PartialEq, Eq)]
enum Field {
    Leaf(usize),
    Object(usize),
    Fixed(Value),
}

impl Shape {
    pub(super) fn capture(
        machine: &Machine,
        root: &Value,
        first_local: u64,
        first_expression: usize,
    ) -> Option<(Self, Vec<Value>)> {
        let root = root.local().ok()?;
        if root < first_local {
            return None;
        }
        let mut seen = IndexSet::new();
        seen.insert(root);
        let mut leaves = Vec::new();
        let mut objects = Vec::new();
        let state = &machine.state;
        while let Some(&id) = seen.get_index(objects.len()) {
            let object = state.heap.get(&id)?;
            if !matches!(object.kind.as_str(), "Array" | "Hash" | "Instance" | "Struct" | "Range")
                || state.escaped_arrays.contains(&id)
                || state.runtime_arrays.contains_key(&id)
                || state.runtime_hashes.contains_key(&id)
                || (!object.site.is_empty() && !(object.kind == "Hash"
                    && crate::hash_keys::stable_table_metadata(object)))
            {
                return None;
            }
            let mut field = |v: &Value| {
                let value = machine.resolve(v);
                if let Value::Local(child) = value {
                    // The caller already owns this identity. Region::unchanged
                    // also verifies the caller's heap on every accepted exit.
                    return Some(if child < first_local {
                        Field::Fixed(Value::Local(child))
                    } else {
                        Field::Object(seen.insert_full(child).0)
                    });
                }
                if matches!(value, Value::Symbol(_) | Value::Class(_) | Value::Saved(_)) {
                    return Some(Field::Fixed(value));
                }
                // Share an incoming String only when every exit keeps its identity.
                if stable_string(&value, first_expression) {
                    return Some(Field::Fixed(value));
                }
                let kind = expr::types(&value)?;
                let immediate = kind.subset(Types::NIL.union(Types::BOOL))
                    || kind == Types::INT && machine.expressions.borrow()
                        .integer_interval(&value, 64).is_some_and(|(low, high)| {
                            low >= crate::integer_limits::MINIMUM && high <= crate::integer_limits::MAXIMUM
                        });
                if !immediate {
                    return None;
                }
                let slot = leaves.len();
                leaves.push(value);
                Some(Field::Leaf(slot))
            };
            let mut template = object.as_ref().clone();
            let ivars = std::mem::take(&mut template.ivars).into_iter()
                .map(|(name, value)| Some((name, field(&value)?))).collect::<Option<_>>()?;
            let data = std::mem::take(&mut template.data).iter().map(&mut field).collect::<Option<_>>()?;
            let mut pairs = Vec::with_capacity(template.pairs.len());
            for (key, value) in std::mem::take(&mut template.pairs) {
                // A changed key could invalidate a cached hash or trigger Ruby callbacks.
                if !matches!(key, Value::Symbol(_) | Value::Nil | Value::Bool(_) | Value::Integer(_))
                    && !stable_string(&key, first_expression)
                {
                    return None;
                }
                pairs.push((key, field(&value)?));
            }
            let default = match std::mem::replace(&mut template.default, Value::Nil) {
                Value::Nil => Field::Fixed(Value::Nil),
                value => field(&value)?,
            };
            objects.push(Node {
                template, ivars, data, pairs, default,
                frozen: state.frozen.contains(&id),
            });
        }
        Some((Shape(objects), leaves))
    }

    pub(super) fn reason(&self) -> &'static str {
        match self.0.as_slice() {
            [node] if node.template.kind == "Array" => "joined_method_array_returns",
            _ => "joined_method_collection_returns",
        }
    }

    pub(crate) fn restore(self, state: &mut State, leaves: &[Value]) -> Result<Value, String> {
        let mut objects = Vec::with_capacity(self.0.len());
        // Reserve identities before installing edges so shared and cyclic
        // references keep the same Ruby object at every occurrence.
        for node in &self.0 {
            let (value, next) = state.allocate(&node.template.class, &node.template.kind, Default::default(), vec![]);
            *state = next;
            objects.push(value);
        }
        let resolve = |field| match field {
            Field::Leaf(i) => leaves[i].clone(),
            Field::Object(i) => objects[i].clone(),
            Field::Fixed(value) => value.clone(),
        };
        for (id, node) in objects.iter().zip(self.0) {
            *state = state.update(id, |object| {
                *object = node.template;
                object.data = node.data.into_iter().map(resolve).collect();
                object.ivars = node.ivars.into_iter().map(|(name, v)| (name, resolve(v))).collect();
                object.pairs = node.pairs.into_iter().map(|(key, v)| (key, resolve(v))).collect();
                object.default = resolve(node.default);
            })?;
            if node.frozen {
                state.frozen.insert(id.local()?);
            }
        }
        Ok(objects[0].clone())
    }
}

fn stable_string(value: &Value, first_expression: usize) -> bool {
    matches!(value, Value::Bytes(_)) || matches!(value, Value::Dynamic { id, types }
        if (id.0 as usize) < first_expression && *types == Types::BYTES)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::World;
    use serde_json::json;

    fn machine() -> Machine {
        Machine::new(
            World::new(json!({"classes": {}, "methods": {}, "objects": [], "ireps": []})).unwrap(),
        )
        .unwrap()
    }

    #[test]
    fn graph_identity_and_key_order_are_part_of_the_shape() {
        let mut m = machine();
        let (a, state) =
            m.state
                .allocate("Array", "Array", Default::default(), vec![Value::int(7)]);
        let (b, state) = state.allocate("Array", "Array", Default::default(), vec![Value::int(7)]);
        let (root, state) = state.allocate("Hash", "Hash", Default::default(), vec![]);
        let pairs = vec![(Value::int(1), a.clone()), (Value::int(2), a.clone())];
        m.state = state.update(&root, |h| h.pairs = pairs.clone()).unwrap();
        let (shape, leaves) = Shape::capture(&m, &root, 0, 0).unwrap();
        assert_eq!(leaves, [Value::int(7)]);
        let restored = shape.restore(&mut m.state, &[Value::int(9)]).unwrap();
        let result = &m.state.object(&restored).unwrap().pairs;
        assert_eq!(result[0].1, result[1].1);
        assert_ne!(result[0].1, a);
        assert_eq!(m.state.object(&result[0].1).unwrap().data, [Value::int(9)]);
        let (original, _) = Shape::capture(&m, &root, 0, 0).unwrap();
        let (borrowed, leaves) = Shape::capture(&m, &root, root.local().unwrap(), 0).unwrap();
        let shared = borrowed.restore(&mut m.state, &leaves).unwrap();
        assert_eq!(m.state.object(&shared).unwrap().pairs[0].1, a);
        assert!(Shape::capture(&m, &a, root.local().unwrap(), 0).is_none());
        m.state = state
            .update(&root, |h| h.pairs = pairs.into_iter().rev().collect())
            .unwrap();
        assert!(Shape::capture(&m, &root, 0, 0).unwrap().0 != original);
        m.state = state
            .update(&root, |h| {
                h.pairs = vec![(Value::int(1), a.clone()), (Value::int(2), b)]
            })
            .unwrap();
        assert!(Shape::capture(&m, &root, 0, 0).unwrap().0 != original);
        let (mutable, _) = Shape::capture(&m, &root, 0, 0).unwrap();
        m.state.frozen.insert(a.local().unwrap());
        let (frozen, leaves) = Shape::capture(&m, &root, 0, 0).unwrap();
        assert!(mutable != frozen);
        let copy = frozen.restore(&mut m.state, &leaves).unwrap();
        let inner = &m.state.object(&copy).unwrap().pairs[0].1;
        assert!(m.state.frozen.contains(&inner.local().unwrap()));
    }

    #[test]
    fn cycles_reuse_the_reserved_identity() {
        let mut m = machine();
        let (root, state) = m
            .state
            .allocate("Array", "Array", Default::default(), vec![]);
        m.state = state.update(&root, |a| a.data.push(root.clone())).unwrap();
        let (shape, leaves) = Shape::capture(&m, &root, 0, 0).unwrap();
        let restored = shape.restore(&mut m.state, &leaves).unwrap();
        assert_eq!(m.state.object(&restored).unwrap().data, [restored]);
    }
}
