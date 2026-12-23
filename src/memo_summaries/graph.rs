//! Probe-local object and expression IDs never enter the requesting heap.
use crate::{
    expr::{Encoding, Expr, Scalar, Types},
    machine::Machine,
    residual::{Operand as Slot, Program},
    state::Instance,
    value::Value,
};
use std::{collections::HashMap, rc::Rc};

#[derive(Debug)]
pub(super) struct Graph {
    program: Program<Node>,
}

impl Graph {
    // verify_writes has already proved that slot targets are input objects.
    // A bound String may still be a saved reference in the parent. It can
    // flow through the result but cannot feed a residual scalar expression.
    pub(super) fn static_call_safe(&self) -> bool {
        self.program.writes.iter().all(|(target, _, _)| matches!(target, Slot::Slot(_)))
            && !self.program.nodes.iter().any(|node| matches!(node, Node::Expression(_)))
    }

    pub(super) fn has_writes(&self) -> bool { !self.program.writes.is_empty() }

    pub(super) fn verify_writes(&self, reads: &super::Dependencies) -> Option<()> {
        for (target, field, _) in &self.program.writes {
            match target {
                Slot::Current(owner @ Value::Saved(_)) if reads.wrote(owner, field) => {}
                Slot::Slot(i) if matches!(self.program.nodes.get(*i), Some(Node::Input(index))
                    if reads.wrote_input(*index, field)) => {}
                _ => return None,
            }
        }
        Some(())
    }

    pub(super) fn instantiate(&self, m: &mut Machine, args: &[Value]) -> Vec<Value> {
        // Allocate all identities before wiring references, including cycles.
        let mut values = Vec::with_capacity(self.program.nodes.len());
        for node in &self.program.nodes {
            values.push(node.instantiate(m, args, &values));
        }
        for (node, value) in self.program.nodes.iter().zip(&values) {
            if let Node::Object { shape, fields, items, pairs, default, frozen } = node {
                let mut object = shape.as_ref().clone();
                object.ivars = fields.iter().map(|(name, slot)| (name.clone(), slot.resolve(&values))).collect();
                object.data = items.iter().map(|slot| slot.resolve(&values)).collect();
                object.pairs = pairs.iter().map(|(k, v)| (k.resolve(&values), v.resolve(&values))).collect();
                object.default = default.resolve(&values);
                let id = value.local().unwrap();
                m.state.heap.insert(id, Rc::new(object));
                if *frozen { m.state.frozen.insert(id); }
            }
        }
        self.program.publish(m, &values).expect("verified residual field writes");
        values
    }
}

#[derive(Debug)]
enum Node {
    Input(usize),
    Expression(Scalar<Slot>),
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
    fn instantiate(&self, m: &mut Machine, args: &[Value], values: &[Value]) -> Value {
        match self {
            Self::Input(index) => args[*index].clone(),
            Self::Expression(expr) => {
                let value = expr.instantiate(&mut m.expressions.borrow_mut(), |s| s.resolve(values));
                // Path assumptions belong to this invocation, never to the
                // proof. Fold a known predicate before it feeds a selection.
                if matches!(value, Value::Dynamic { types: Types::BOOL, .. }) {
                    if let Some(truth) = crate::branch_facts::known(m, &value) { return Value::Bool(truth); }
                }
                value
            }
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
    program: Program<Pending>,
    edges: usize,
}

enum Pending {
    Ready(Node),
    Object(Value),
}

// Predicates erase path-local type tags. The expression, including a
// bounded formal, still denotes the very same operand.
fn key(value: &Value) -> Value {
    match value {
        Value::Dynamic { id, .. } => Value::Dynamic { id: *id, types: Types(0) },
        _ => value.clone(),
    }
}

impl Builder {
    pub(super) fn has_runtime_inputs(&self) -> bool {
        !self.program.nodes.is_empty()
    }

    pub(super) fn input(&mut self, value: Value, index: usize) {
        let slot = self.program.define(Pending::Ready(Node::Input(index)));
        self.slots.insert(key(&value), slot);
    }

    pub(super) fn record_inputs(&mut self, m: &Machine) -> Option<()> {
        for (saved, local) in m.state.aliases.iter() {
            if !matches!(saved, Value::Saved(_)) { return None; }
            self.slots.insert(key(local), Slot::Current(saved.clone()));
        }
        Some(())
    }

    pub(super) fn slot(&mut self, m: &Machine, value: &Value) -> Option<Slot> {
        self.operand(m, value, 64)
    }

    fn scalar(&mut self, m: &Machine, value: &Value, depth: usize) -> Option<Slot> {
        crate::expr::types(value)?;
        if matches!(value, Value::Bytes(_)) { return Some(Slot::Current(value.clone())); }
        let slot = self.operand(m, value, depth)?;
        // record_inputs may have recovered a saved identity for a local
        // materialization. It is not an expression in the caller's arena.
        if let Slot::Current(v) = &slot { crate::expr::types(v)?; }
        Some(slot)
    }

    // Residual operands are in dependency order. Only total scalar operations
    // that completed without a checked edge can be moved to the caller.
    fn operand(&mut self, m: &Machine, value: &Value, depth: usize) -> Option<Slot> {
        self.edges += 1;
        if self.edges > 2048 { return None; }
        if super::stable(value) { return Some(Slot::Current(value.clone())); }
        if let Some(slot) = self.slots.get(&key(value)) { return Some(slot.clone()); }
        if depth == 0 { return None; }
        let node = match value {
            Value::Dynamic { id, types } if types.subset(Types::INT.union(Types::BOOL).union(Types::NIL)) => {
                let arena = m.expressions.borrow();
                let expr = arena.nodes.get(id.0 as usize)?
                    .residual(*types, |arg| self.scalar(m, arg, depth - 1))?;
                Pending::Ready(Node::Expression(expr))
            }
            _ => Pending::Object(value.clone()),
        };
        if self.program.nodes.len() >= 256 { return None; }
        let slot = self.program.define(node);
        self.slots.insert(key(value), slot.clone());
        Some(slot)
    }

    pub(super) fn store(&mut self, m: &Machine, receiver: &Value, field: String, value: &Value) -> Option<()> {
        let operand = self.slot(m, value)?;
        self.program.store(Slot::Current(receiver.clone()), field, operand);
        Some(())
    }

    // Continuations and nested calls can borrow local inputs. Compare the full
    // object apart from the fields, then stage stores to its original slot.
    pub(super) fn local_changes(&mut self, m: &mut Machine, initial: &crate::state::State,
        receiver: &Value) -> Option<()> {
        let id = receiver.local().ok()?;
        let before = initial.heap.get(&id)?;
        let after = m.state.heap.get(&id)?.clone();
        if !after.ivars.keys().take(before.ivars.len()).eq(before.ivars.keys()) { return None; }
        if before == &after { return Some(()); }
        if initial.frozen.contains(&id) || before.kind != "Instance" { return None; }
        crate::saved_instance::plain_layout(&m.world, &before.class, "Instance").ok()?;
        let mut shape = after.as_ref().clone();
        shape.ivars.clone_from(&before.ivars);
        if &shape != before.as_ref() { return None; }
        let target = self.slots.get(receiver)?.clone();
        for (name, value) in &after.ivars {
            if before.ivars.get(name) == Some(value) { continue; }
            let operand = self.slot(m, value)?;
            self.program.store(target.clone(), name.clone(), operand);
        }
        m.state.heap.insert(id, before.clone());
        Some(())
    }

    pub(super) fn finish(mut self, m: &Machine) -> Option<Graph> {
        let mut nodes = Vec::new();
        let mut total_bytes = 0;
        while nodes.len() < self.program.nodes.len() {
            let value = match std::mem::replace(&mut self.program.nodes[nodes.len()], Pending::Object(Value::Nil)) {
                Pending::Ready(node) => { nodes.push(node); continue; }
                Pending::Object(value) => value,
            };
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
                        .map(|(name, v)| Some((name, self.slot(m, &v)?))).collect::<Option<_>>()?;
                    let items = std::mem::take(&mut shape.data).iter()
                        .map(|v| self.slot(m, v)).collect::<Option<_>>()?;
                    let pairs = std::mem::take(&mut shape.pairs).iter()
                        .map(|(k, v)| Some((self.slot(m, k)?, self.slot(m, v)?))).collect::<Option<_>>()?;
                    let default = self.slot(m, &shape.default)?;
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
        Some(Graph { program: Program { nodes, writes: self.program.writes } })
    }
}
