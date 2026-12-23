//! Canonicalize a rooted, ordered object graph. First encounter assigns
//! a slot, including for an object still being traversed. Only the caller
//! keeps the parallel vector of actual identities.
use super::{Machine, Value};
use super::super::{complete_object, Dependencies};
use crate::{
    expr::{Encoding, Expr, Types}, residual::Operand as Slot, state::Instance,
};
use std::{collections::HashMap, rc::Rc};

const MAX_NODES: usize = 128;
const MAX_EDGES: usize = 2048;
const MAX_BYTES: usize = 65536;

#[derive(Debug, Eq, PartialEq, Hash)]
pub(super) struct Graph {
    roots: Vec<Slot>,
    nodes: Vec<Node>,
    projected: bool,
    pub(super) linked: bool,
}

#[derive(Debug, Eq, PartialEq, Hash)]
enum Node {
    Object {
        class: String,
        kind: String,
        fields: Vec<(String, Slot)>,
        elements: Vec<Slot>,
        pairs: Vec<(Slot, Slot)>,
        default: Slot,
        indexed: bool,
        metadata: Vec<(String, Value)>,
        frozen: bool,
    },
    String { bytes: Rc<Vec<u8>>, encoding: Encoding, frozen: bool },
}

#[derive(Default)]
struct Capture {
    slots: HashMap<Value, usize>,
    actuals: Vec<Value>,
    edges: usize,
    bytes: usize,
    alias_self: bool,
    linked: bool,
}

impl Capture {
    fn slot(&mut self, m: &Machine, value: &Value) -> Option<Slot> {
        self.edges += 1;
        if self.edges > MAX_EDGES || m.resolve(value) != *value { return None; }
        match value {
            Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Symbol(_) | Value::Class(_) =>
                return Some(Slot::Current(value.clone())),
            Value::Local(_) | Value::Saved(_) | Value::Dynamic { types: Types::BYTES, .. } => {}
            _ => return None,
        }
        if let Some(&i) = self.slots.get(value) {
            self.linked = true;
            self.alias_self |= i == 0;
            return Some(Slot::Slot(i));
        }
        let i = self.actuals.len();
        if i >= MAX_NODES || !complete_object(m, value)
            || m.state.aliases.values().any(|v| v == value)
        { return None; }
        self.actuals.push(value.clone());
        self.slots.insert(value.clone(), i);
        Some(Slot::Slot(i))
    }

    fn string(&mut self, bytes: Vec<u8>, encoding: Encoding, frozen: bool) -> Option<Node> {
        self.bytes += bytes.len();
        (self.bytes <= MAX_BYTES).then(|| Node::String { bytes: Rc::new(bytes), encoding, frozen })
    }

    fn node(&mut self, m: &Machine, index: usize, projection: Option<&[String]>) -> Option<Node> {
        let value = self.actuals[index].clone();
        let mut saved;
        let (object, frozen) = match &value {
            Value::Dynamic { id, types: Types::BYTES } => {
                let arena = m.expressions.borrow();
                if !matches!(arena.nodes.get(id.0 as usize)?, Expr::Copy { .. })
                    || crate::string_mutability::shared(m, &value)
                { return None; }
                let (bytes, encoding) = arena.literal_content(&value)?;
                return self.string(bytes, encoding, crate::string_mutability::frozen(m, &value));
            }
            Value::Local(id) => {
                if m.state.escaped_arrays.contains(id) || m.state.world_ivars.contains_key(&value) {
                    return None;
                }
                (m.state.object(&value).ok()?, m.state.frozen.contains(id))
            }
            Value::Saved(id) => {
                let data = m.world.objects.get(id)?;
                let frozen = data["frozen"] == true;
                if !data["singleton_class"].is_null() { return None; }
                let kind = data["kind"].as_str()?;
                match kind {
                    "String" if data["class"] == "String" || data["class"].is_null() => {
                        if data["ivars"].as_object().is_some_and(|row| !row.is_empty())
                            || m.state.world_ivars.contains_key(&value)
                            || data["bytes"].as_str()?.len() > 2 * MAX_BYTES
                        { return None; }
                        let (bytes, encoding) = crate::saved::string_content(data).ok()?;
                        return self.string(bytes, encoding, frozen);
                    }
                    "Instance" => crate::saved_instance::readable(&m.world, *id).ok()?,
                    "Array" => {}
                    "Hash" if data["compare_by_identity"] != true && data["default_proc"].is_null() => {}
                    _ => return None,
                }
                if data["elements"].as_array().is_some_and(|a| a.len() > MAX_EDGES)
                    || data["entries"].as_array().is_some_and(|a| a.len() > MAX_EDGES / 2)
                { return None; }
                saved = crate::saved::saved_contents(&m.world, data, kind).ok()?;
                if let Some(row) = m.state.world_ivars.get(&value) {
                    if kind != "Instance" { return None; }
                    saved.ivars.extend(row.clone());
                }
                (&saved, frozen)
            }
            _ => return None,
        };
        self.object(m, object, frozen, projection)
    }

    fn object(&mut self, m: &Machine, object: &Instance, frozen: bool,
        projection: Option<&[String]>) -> Option<Node> {
        match object.kind.as_str() {
            "Instance" if object.site.is_empty() && !object.class.starts_with("Host::")
                && object.data.is_empty() && object.pairs.is_empty() && object.default == Value::Nil => {}
            "Array" if object.class == "Array" && object.site.is_empty() => {}
            "Hash" if object.class == "Hash" && crate::hash_keys::stable_table_metadata(object)
                && !crate::hash_keys::custom(object) => {}
            _ => return None,
        }
        let fields = if let Some(names) = projection {
            if object.kind != "Instance" { return None; }
            // GETIV observes nil for a missing field. Record the actual
            // read only after the proof succeeds, through replay_inputs.
            names.iter().map(|k| Some((k.clone(), self.slot(m, object.ivars.get(k).unwrap_or(&Value::Nil))?)))
                .collect::<Option<_>>()?
        } else {
            object.ivars.iter().map(|(k, v)| Some((k.clone(), self.slot(m, v)?))).collect::<Option<_>>()?
        };
        let elements = object.data.iter().map(|v| self.slot(m, v)).collect::<Option<_>>()?;
        let pairs = object.pairs.iter().map(|(k, v)| {
            let key = self.slot(m, k)?;
            // Object keys can invoke user hash/eql? code or use an identity table.
            if let Value::Saved(id) = k {
                if m.world.objects.get(id)?["kind"] != "String" { return None; }
            }
            Some((key, self.slot(m, v)?))
        }).collect::<Option<_>>()?;
        Some(Node::Object {
            class: object.class.clone(), kind: object.kind.clone(), fields, elements, pairs,
            default: self.slot(m, &object.default)?, frozen, indexed: object.hash_indexed,
            metadata: object.site.iter().map(|(k, v)| (k.clone(), v.clone())).collect(),
        })
    }
}

impl Graph {
    pub(super) fn capture(m: &Machine, receiver: &Value, operands: &[Value],
        projection: Option<&[String]>) -> Option<(Self, Vec<Value>)> {
        let mut capture = Capture::default();
        let roots = std::iter::once(receiver).chain(operands)
            .map(|v| capture.slot(m, v)).collect::<Option<Vec<_>>>()?;
        if capture.actuals.is_empty() { return None; }
        let projection = match receiver {
            Value::Class(_) => None,
            Value::Saved(id) if m.world.objects.get(id)?["kind"] != "Instance" => None,
            Value::Local(_) if m.state.object(receiver).ok()?.kind != "Instance" => None,
            _ => projection,
        };
        let root_objects = capture.actuals.len();
        let mut nodes = Vec::new();
        while nodes.len() < capture.actuals.len() {
            let i = nodes.len();
            nodes.push(capture.node(m, i, if i == 0 { projection } else { None })?);
        }
        // A second path to self may observe any field, even when the block
        // itself uses only GETIV. Restart once with its complete layout.
        if projection.is_some() && capture.alias_self {
            return Self::capture(m, receiver, operands, None);
        }
        let linked = capture.linked || nodes.len() > root_objects;
        Some((Self { roots, nodes, projected: projection.is_some(), linked }, capture.actuals))
    }

    pub(super) fn bind(&self, m: &mut Machine) -> Option<(Vec<Value>, Vec<Value>)> {
        let mut inputs = Vec::with_capacity(self.nodes.len());
        for node in &self.nodes {
            let value = match node {
                Node::Object { class, kind, frozen, .. } => {
                    let (v, state) = m.state.allocate(class, kind, Default::default(), vec![]);
                    m.state = state;
                    if *frozen { m.state.frozen.insert(v.local().ok()?); }
                    v
                }
                Node::String { bytes, encoding, frozen } => {
                    let mut arena = m.expressions.borrow_mut();
                    let mut v = arena.fresh_copy(Value::Bytes(bytes.clone()));
                    if *encoding != Encoding::Utf8 { v = arena.encoded(v, *encoding, Types::BYTES); }
                    if *frozen { m.state.frozen_bytes.insert(v.clone()); }
                    v
                }
            };
            inputs.push(value);
        }
        for (v, node) in inputs.iter().zip(&self.nodes) {
            if let Node::Object { fields, elements, pairs, default, indexed, metadata, .. } = node {
                m.state = m.state.update(v, |o| {
                    o.ivars = fields.iter().map(|(k, x)| (k.clone(), x.resolve(&inputs))).collect();
                    o.data = elements.iter().map(|x| x.resolve(&inputs)).collect();
                    o.pairs = pairs.iter().map(|(k, x)| (k.resolve(&inputs), x.resolve(&inputs))).collect();
                    o.default = default.resolve(&inputs);
                    o.hash_indexed = *indexed;
                    o.site = metadata.iter().cloned().collect();
                }).ok()?;
            }
        }
        let roots = self.roots.iter().map(|x| x.resolve(&inputs)).collect();
        Some((roots, inputs))
    }

    pub(super) fn guard(&self, m: &Machine, inputs: &[Value], reads: &Dependencies,
        field_only: bool) -> Option<()> {
        // An independently loaded constant must not alias a copied input.
        // The private heap cannot see such a connection.
        if reads.owners().any(|owner| inputs.contains(owner)) { return None; }
        if !reads.permits(m) || !reads.permits_inputs(m, inputs) { return None; }
        let whole = &inputs[usize::from(self.projected)..];
        for v in whole {
            if let Value::Saved(id) = v {
                if m.world.objects.get(id)?["kind"] == "Hash" {
                    m.generated_code.borrow_mut().staging.observe(*id).ok()?;
                }
            }
        }
        {
            let mut capture = m.projection_capture.as_ref()?.borrow_mut();
            let outer = capture.saved.as_mut()?;
            outer.include_saved(reads);
            for v in whole {
                if let Value::Saved(id) = v {
                    if !field_only || m.world.objects[id]["kind"] != "Instance" {
                        outer.whole(v.clone());
                    }
                }
            }
        }
        reads.replay_inputs(m, inputs);
        Some(())
    }
}
