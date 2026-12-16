//! Probe-local object and expression IDs never enter the requesting heap.
use crate::{
    expr::{Encoding, Expr, Types},
    machine::Machine,
    state::Instance,
    value::Value,
};
use std::{collections::HashMap, rc::Rc};

#[derive(Debug)]
pub(super) struct Graph {
    nodes: Vec<Node>,
}

impl Graph {
    pub(super) fn instantiate(&self, m: &mut Machine) -> Vec<Value> {
        // Allocate all identities before wiring references, including cycles.
        let values = self.nodes.iter().map(|node| node.allocate(m)).collect::<Vec<_>>();
        for (node, value) in self.nodes.iter().zip(&values) {
            if let Node::Object { shape, fields, items, pairs, default, frozen } = node {
                let mut object = shape.as_ref().clone();
                object.ivars = fields.iter().map(|(name, slot)| (name.clone(), slot.get(&values))).collect();
                object.data = items.iter().map(|slot| slot.get(&values)).collect();
                object.pairs = pairs.iter().map(|(k, v)| (k.get(&values), v.get(&values))).collect();
                object.default = default.get(&values);
                let id = value.local().unwrap();
                m.state.heap.insert(id, Rc::new(object));
                if *frozen { m.state.frozen.insert(id); }
            }
        }
        values
    }
}

#[derive(Debug, Clone)]
pub(super) enum Slot {
    Fixed(Value),
    Fresh(usize),
}

impl Slot {
    pub(super) fn get(&self, values: &[Value]) -> Value {
        match self {
            Self::Fixed(value) => value.clone(),
            Self::Fresh(index) => values[*index].clone(),
        }
    }
}

#[derive(Debug)]
enum Node {
    String { bytes: Rc<Vec<u8>>, encoding: Encoding, frozen: bool },
    Object {
        shape: Box<Instance>,
        fields: Vec<(String, Slot)>,
        items: Vec<Slot>,
        pairs: Vec<(Slot, Slot)>,
        default: Slot,
        frozen: bool,
    },
}

impl Node {
    fn allocate(&self, m: &mut Machine) -> Value {
        match self {
            Self::String { bytes, encoding, frozen } => {
                let mut arena = m.expressions.borrow_mut();
                let mut value = arena.fresh_copy(Value::Bytes(bytes.clone()));
                if *encoding != Encoding::Utf8 {
                    value = arena.encoded(value, *encoding, Types::BYTES);
                }
                if *frozen { m.state.frozen_bytes.insert(value.clone()); }
                value
            }
            Self::Object { shape, .. } => {
                let (value, state) = m.state.allocate(&shape.class, &shape.kind, Default::default(), vec![]);
                m.state = state;
                value
            }
        }
    }
}

#[derive(Default)]
pub(super) struct Builder {
    slots: HashMap<Value, Slot>,
    pending: Vec<Value>,
    edges: usize,
}

impl Builder {
    pub(super) fn record_inputs(&mut self, m: &Machine) -> Option<()> {
        for (saved, local) in m.state.aliases.iter() {
            if !matches!(saved, Value::Saved(_)) { return None; }
            self.slots.insert(local.clone(), Slot::Fixed(saved.clone()));
        }
        Some(())
    }

    pub(super) fn slot(&mut self, value: &Value) -> Option<Slot> {
        self.edges += 1;
        if self.edges > 2048 { return None; }
        if super::stable(value) { return Some(Slot::Fixed(value.clone())); }
        if let Some(slot) = self.slots.get(value) { return Some(slot.clone()); }
        if self.pending.len() >= 256 { return None; }
        let slot = Slot::Fresh(self.pending.len());
        self.slots.insert(value.clone(), slot.clone());
        self.pending.push(value.clone());
        Some(slot)
    }

    pub(super) fn finish(mut self, m: &Machine) -> Option<Graph> {
        let mut nodes = Vec::new();
        let mut total_bytes = 0;
        while let Some(value) = self.pending.get(nodes.len()).cloned() {
            nodes.push(match &value {
                Value::Local(id) => {
                    let source = m.state.object(&value).ok()?;
                    match source.kind.as_str() {
                        "Array" if source.class == "Array" && source.site.is_empty() => {}
                        "Hash" if source.class == "Hash" && crate::hash_keys::stable_table_metadata(source)
                            && !crate::hash_keys::custom(source) => {}
                        "Instance" if source.site.is_empty() => {
                            crate::saved_instance::plain_layout(&m.world, &source.class, "Instance").ok()?;
                        }
                        _ => return None,
                    }
                    if source.data.len() + source.ivars.len() + source.pairs.len() > 2048 { return None; }
                    let mut shape = source.clone();
                    let fields = std::mem::take(&mut shape.ivars).into_iter()
                        .map(|(name, v)| Some((name, self.slot(&v)?))).collect::<Option<_>>()?;
                    let items = std::mem::take(&mut shape.data).iter()
                        .map(|v| self.slot(v)).collect::<Option<_>>()?;
                    let pairs = std::mem::take(&mut shape.pairs).iter()
                        .map(|(k, v)| Some((self.slot(k)?, self.slot(v)?))).collect::<Option<_>>()?;
                    let default = self.slot(&shape.default)?;
                    shape.default = Value::Nil;
                    Node::Object { shape: Box::new(shape), fields, items, pairs, default, frozen: m.state.frozen.contains(id) }
                }
                Value::Dynamic { id, types: Types::BYTES } => {
                    let arena = m.expressions.borrow();
                    if !matches!(arena.nodes.get(id.0 as usize)?, Expr::Copy { .. } | Expr::Encoded { .. }
                        | Expr::Apply { op: crate::expr::PureOp::Concat, .. })
                    { return None; }
                    let (bytes, encoding) = arena.literal_content(&value)?;
                    total_bytes += bytes.len();
                    if total_bytes > 65_536 { return None; }
                    let frozen = crate::string_mutability::frozen(m, &value);
                    Node::String { bytes: Rc::new(bytes), encoding, frozen }
                }
                _ => return None,
            });
        }
        Some(Graph { nodes })
    }
}
