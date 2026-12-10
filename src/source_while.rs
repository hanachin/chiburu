//! Outline a tail-position Ruby loop as a Wasm loop. Live registers written
//! in its body become loop parameters, and the original branches decide exit.
use crate::{
    builtins::Failure,
    expr::{self, Expr, PureOp, Types},
    flow::Record,
    host_each::{EachExit, EachStep},
    ids::{ExprId, NodeId},
    machine::{Completion, Machine},
    opcode::Opcode,
    plan::{ArrayEach, EachNode, Node},
    runtime_hashes::Action,
    value::Value,
};
use std::rc::Rc;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Stop {
    pub frame: Value,
    pub pc: usize,
    slots: Vec<usize>,
    pub boundary: usize,
}

impl Stop {
    pub fn result(&self, m: &Machine) -> Option<Value> {
        let frame = m.stack.last()?;
        (frame.frame == self.frame && frame.pc == self.pc).then(|| Value::Record(
            "while backedge".into(),
            self.slots.iter().map(|&slot| {
                let value = m.resolve(&frame.registers[slot]);
                let bound = crate::integer_limits::loop_interval(m, &value);
                if let (Value::Dynamic { types: Types::INT, .. }, Some((low, high))) = (&value, bound) {
                    m.expressions.borrow_mut().apply(PureOp::BoundedInteger { low, high }, vec![value], Types::INT)
                } else {
                    value
                }
            }).collect::<Vec<_>>().into(),
        ))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Operand {
    types: Types,
    integer: Option<(i64, i64)>,
    array_items: Types,
    hash_items: Types,
}

impl Operand {
    fn from_value(m: &Machine, value: &Value) -> Option<Self> {
        let types = expr::types(value)?;
        let integer = crate::integer_limits::loop_interval(m, value);
        if types.contains(Types::INT) && integer.is_none() {
            return None;
        }
        let array_items = if types.contains(Types::ARRAY) {
            if !crate::runtime_hashes::collection_origin(m, value) { return None; }
            crate::runtime_hashes::array_domain(m, value)
        } else { Types(0) };
        let hash_items = if types.contains(Types::HASH.union(Types::INDIFFERENT_HASH)) {
            if !crate::runtime_hashes::collection_origin(m, value) { return None; }
            let arena = m.expressions.borrow();
            [Types::HASH, Types::INDIFFERENT_HASH].into_iter().filter(|&kind| types.contains(kind))
                .fold(Types(0), |items, kind| {
                    let Value::Dynamic { id, .. } = value else { unreachable!() };
                    items.union(crate::runtime_hashes::value_domain(&arena, &Value::Dynamic { id: *id, types: kind }))
                })
        } else { Types(0) };
        Some(Self { types, integer, array_items, hash_items })
    }

    fn add(&mut self, value: Self) {
        self.types = self.types.union(value.types);
        self.array_items = self.array_items.union(value.array_items);
        self.hash_items = self.hash_items.union(value.hash_items);
        self.integer = match (self.integer, value.integer) {
            (Some((low, high)), Some((a, b))) => {
                // Widen a moving endpoint. Validate the resulting bound
                // for every transition before emitting the Wasm loop.
                Some((if a < low { a.min(i32::MIN as i64) } else { low },
                      if b > high { b.max(i32::MAX as i64) } else { high }))
            }
            (bound, None) | (None, bound) => bound,
        };
    }
}

fn eligible(record: &Record, header: usize, backedge: usize, flow: &crate::flow::Flow) -> bool {
    if !record.children.is_empty() || !record.catch_handlers.is_empty() || !flow.valid || record.nregs > 256 {
        return false;
    }
    record.instructions.iter().enumerate().skip(header).all(|(pc, row)| {
        !matches!(row.op, Opcode::GetUpvar | Opcode::SetUpvar | Opcode::BlockPush
            | Opcode::BlockCall | Opcode::JumpUnwind | Opcode::Break | Opcode::ArgumentArray)
            && flow.targets[pc].is_none_or(|to| {
                (to > pc && to >= header) || (pc == backedge && to == header)
            })
    })
}

/// The entry shape and the live registers at a source backedge depend only
/// on the bytecode and are shared by all activations of this record.
#[derive(Clone, Debug)]
pub(crate) struct Shape {
    header: usize,
    slots: std::cell::OnceCell<Rc<[usize]>>,
}

fn outline_shape<'a>(m: &Machine, frame: &'a crate::machine::Activation) -> Option<&'a Shape> {
    if !m.rack_resources || m.source_loop.is_some() || frame.closure != Value::Nil
        || m.world.request_dispatch_changed || m.world.request_constants_changed
        || !matches!(frame.return_to, crate::machine::ReturnTo::Caller)
    {
        return None;
    }
    frame.flow.loop_shapes.get_or_init(|| {
        frame.flow.targets.iter().enumerate().filter_map(|(pc, &target)| {
            let header = target.filter(|&header| header < pc)?;
            (frame.record.instructions[pc].op == Opcode::Jump
                && eligible(&frame.record, header, pc, &frame.flow))
                .then(|| (pc, Shape { header, slots: Default::default() }))
        }).collect()
    }).get(&frame.pc)
}

pub(crate) fn can_outline(m: &Machine, frame: &crate::machine::Activation) -> bool {
    outline_shape(m, frame).is_some()
}

pub(crate) fn outline(m: &mut Machine) -> Result<Option<(EachStep, u64)>, Failure> {
    let Some(frame) = m.stack.last() else { return Ok(None) };
    let backedge = frame.pc;
    if !frame.record.instructions.get(backedge).is_some_and(|row| row.op == Opcode::Jump)
        || !frame.flow.targets[backedge].is_some_and(|header| header < backedge)
    {
        return Ok(None);
    }
    let Some(shape) = outline_shape(m, frame) else { return Ok(None) };
    let header = shape.header;
    let slots = shape.slots.get_or_init(|| crate::frame_liveness::loop_slots(
        &frame.record, &frame.flow, header, backedge,
    ).into()).clone();
    let initial = slots.iter().map(|&slot| m.resolve(&frame.registers[slot])).collect::<Vec<_>>();
    if !initial.iter().any(|value| matches!(value, Value::Dynamic { .. })) {
        return Ok(None);
    }
    let Some(mut types) = initial.iter().map(|value| Operand::from_value(m, value)).collect::<Option<Vec<_>>>() else { return Ok(None) };
    // The first traversal has run normally. Widen only from values the
    // source actually carries on a succeeding edge.
    let home = frame.frame.clone();
    let scope = m.expressions.borrow().scope;
    let state = m.state.clone();
    let mut visits = 0;
    for _ in 0..=8 {
        let outcome = iteration(m, header, backedge, &slots, &types, &initial, &home);
        m.expressions.borrow_mut().scope = scope;
        let (result, incoming, effort) = outcome?;
        visits += effort;
        if incoming == types {
            return Ok(Some((result, visits)));
        }
        m.state = state.clone();
        types = incoming;
    }
    Err("Ruby loop register domains did not converge".into())
}

fn iteration(
    m: &mut Machine, header: usize, backedge: usize, slots: &[usize], types: &[Operand],
    initial: &[Value], home: &Value,
) -> Result<(EachStep, Vec<Operand>, u64), Failure> {
    let mut child = m.clone();
    child.effects.clear();
    child.counts = Default::default();
    child.node_budget = 16_384;
    child.nested_analysis_visits = 0;
    child.array_callback_depth = child.array_callback_depth.max(2);
    child.source_loop = Some(Stop { frame: home.clone(), pc: backedge, slots: slots.to_vec(), boundary: m.stack.len() - 1 });
    child.iterator_return = None;
    let lexical = m.state.object(home)?.ivars.get("backref_owner").ok_or("loop lexical scope")?.clone();
    child.state = child.state.write(&lexical, "backref", crate::loop_backref::unknown())?;
    let outer_scope = m.expressions.borrow().scope;
    let (parameter, operands) = {
        let mut arena = m.expressions.borrow_mut();
        let event = arena.nodes.len() as u32;
        arena.scope = Some(ExprId(event));
        let operands: Vec<_> = types.iter().enumerate().map(|(field, domain)| {
            let read = arena.fresh(Expr::HandlerValue {
                event, field: field as u8, joined_string: false, shared_heap_read: true,
                encoding: None, modes: None, element: None,
            }, domain.types);
            if domain.array_items != Types(0) || domain.hash_items != Types(0) {
                arena.set_heap_regions(&read, crate::heap_regions::Regions::shared(domain.array_items, domain.hash_items));
            }
            match domain.integer {
                Some((low, high)) => arena.apply(PureOp::BoundedInteger { low, high }, vec![read], domain.types),
                None => read,
            }
        }).collect();
        (ExprId(event), operands)
    };
    let frame = child.stack.last_mut().expect("loop frame");
    frame.pc = header;
    frame.visits.clear();
    for (&slot, formal) in slots.iter().zip(operands) {
        frame.registers[slot] = formal;
    }
    let entry = child.state.clone();
    let immutable_facts = entry.assumptions.clone();
    // Read mutable objects afresh in each iteration.
    child.iterator_hash_reads.clear();
    child.forget_array_reads();
    child.flush()?;
    let plan = crate::symbolic::analyze(child)?;
    m.expressions.borrow_mut().scope = outer_scope;
    let mut nodes = Vec::with_capacity(plan.nodes.len());
    let mut transfers = Vec::new();
    let tail_start = plan.nodes.len() as u32;
    let mut exceptions = Vec::new();
    let mut normal = Types(0);
    let mut widened = types.to_vec();
    for node in plan.nodes {
        let node = match node {
            Node::Jump(next) => EachNode::Jump(next),
            Node::Branch { test, yes, no } => EachNode::Branch { test, yes, no },
            Node::Host { call, success, error, range } => EachNode::Host { call, success, error, range },
            Node::IteratorHash { action, next } if readonly(&action)
                || matches!(action.as_ref(), Action::FreezeString { value, .. }
                    if private_copy(&m.expressions.borrow(), value, parameter)) =>
                EachNode::Hash { action, next },
            Node::RegionExit(usize::MAX) => EachNode::Invalid,
            Node::Exit(exit) if exit.effects.is_empty() => {
                let mut state = exit.state.clone();
                state.assumptions = immutable_facts.clone();
                crate::loop_backref::restore_for_projection(&entry, &mut state, &mut Default::default())?;
                let arena = m.expressions.borrow();
                let returned = match &exit.completion {
                    Completion::Return(Value::Record(tag, values)) if tag.as_ref() == "while backedge" =>
                        values.as_slice(),
                    Completion::Return(value) => std::slice::from_ref(value),
                    _ => &[],
                };
                let mut sources = std::collections::HashSet::new();
                let mut pending = returned.to_vec();
                while let Some(value) = pending.pop() {
                    if let Value::Dynamic { id, .. } = value {
                        if sources.insert(id) {
                            arena.nodes[id.0 as usize].visit_inputs(|value| pending.push(value.clone()));
                        }
                    }
                }
                state.frozen_bytes.retain(|value| entry.frozen_bytes.contains(value)
                    || matches!(value, Value::Dynamic { id, .. } if sources.contains(id))
                    || !private_copy(&arena, value, parameter));
                state.escaped_bytes.retain(|value| entry.escaped_bytes.contains(value)
                    || !matches!(value, Value::Dynamic { id, .. } if arena.scopes.get(id) == Some(&parameter)
                        && matches!(arena.nodes[id.0 as usize], Expr::HashLookup { .. } | Expr::HashReadSlot { .. })));
                drop(arena);
                // Remove the unobservable frame before tracing roots; its
                // dead temporary registers must not keep loop allocations live.
                let frame_id = home.local()?;
                let mut baseline = entry.clone();
                baseline.heap.remove(&frame_id);
                state.heap.remove(&frame_id);
                let mut projected = state.project(&[], &baseline, false);
                projected.next_id = baseline.next_id;
                projected.aliases.retain(|key, value| {
                    baseline.aliases.contains_key(key)
                        || if private_copy(&m.expressions.borrow(), key, parameter)
                            && !matches!(key, Value::Dynamic { id, .. } if sources.contains(id))
                        {
                            false
                        } else { match (key, value) {
                            (Value::Dynamic { id: before, .. }, Value::Dynamic { id: after, .. }) => before != after,
                            (_, Value::Nil | Value::Bool(_)) => false,
                            _ => true,
                        } }
                });
                if projected != baseline {
                    let fields = [
                        ("heap", projected.heap != baseline.heap),
                        ("arrays", projected.runtime_arrays != baseline.runtime_arrays),
                        ("hashes", projected.runtime_hashes != baseline.runtime_hashes),
                        ("aliases", projected.aliases != baseline.aliases),
                        ("frozen", projected.frozen_bytes != baseline.frozen_bytes || projected.frozen != baseline.frozen),
                        ("escaped", projected.escaped_bytes != baseline.escaped_bytes),
                        ("assumptions", projected.assumptions != baseline.assumptions),
                        ("cells", projected.capture_cells != baseline.capture_cells),
                    ];
                    let changes = fields.into_iter().filter_map(|(name, changed)| changed.then_some(name)).collect::<Vec<_>>();
                    let heap = projected.heap.iter().filter(|(id, value)| baseline.heap.get(id) != Some(*value))
                        .take(4).map(|(id, value)| (*id, value.kind.as_str(), value.ivars.keys().collect::<Vec<_>>()))
                        .collect::<Vec<_>>();
                    let added_frozen = projected.frozen_bytes.iter().filter(|value| !baseline.frozen_bytes.contains(*value))
                        .take(4).map(|value| match value {
                            Value::Dynamic { id, .. } => format!("{:?}", m.expressions.borrow().nodes[id.0 as usize]),
                            _ => format!("{value:?}"),
                        }).collect::<Vec<_>>();
                    return Err(format!("Ruby loop changes caller state: {} (record {}); heap {heap:?}; frozen {added_frozen:?}",
                        changes.join(", "), m.stack.last().unwrap().record.id).into());
                }
                match &exit.completion {
                    Completion::Return(Value::Record(tag, values)) if tag.as_ref() == "while backedge" => {
                        for (domain, value) in widened.iter_mut().zip(values.iter()) {
                            domain.add(Operand::from_value(m, value).ok_or("loop operand is not represented")?);
                        }
                        let next = NodeId(tail_start + transfers.len() as u32);
                        transfers.push(EachNode::Advance { append: None, cursor: None });
                        EachNode::Hash { action: Rc::new(Action::HandlerValues {
                            event: parameter.0, values: values.to_vec(),
                        }), next }
                    }
                    Completion::Return(value) => {
                        let types = expr::types(value).filter(|types| types.subset(Types::NIL.union(Types::BOOL).union(Types::INT)))
                            .ok_or("loop return needs a represented scalar")?;
                        normal = normal.union(types);
                        EachNode::Stop { index: 0, value: Some(value.clone()), append: None, cursor: None }
                    }
                    Completion::Raise(error) => {
                        let event = m.expressions.borrow().nodes.len() as u32;
                        let mut export = Export { outer: m, state: &exit.state, event, values: Vec::new(), outputs: std::collections::HashMap::new() };
                        let error = export.error(error)?;
                        let index = exceptions.len() + 1;
                        exceptions.push(EachExit::Raise(error));
                        let stop = EachNode::Stop { index, value: None, append: None, cursor: None };
                        if export.values.is_empty() {
                            stop
                        } else {
                            let next = NodeId(tail_start + transfers.len() as u32);
                            transfers.push(stop);
                            EachNode::Hash { action: Rc::new(Action::HandlerValues { event, values: export.values }), next }
                        }
                    }
                    _ => return Err("Ruby loop has an unsupported exit".into()),
                }
            }
            Node::IteratorHash { action, .. } => {
                let arena = m.expressions.borrow();
                let input = match action.as_ref() {
                    Action::FreezeString { value: Value::Dynamic { id, .. }, .. } => Some(&arena.nodes[id.0 as usize]),
                    _ => None,
                };
                return Err(format!("Ruby loop has an unsupported runtime effect: {action:?} ({input:?})").into());
            }
            node => return Err(format!("Ruby loop has an unsupported plan node: {node:?}").into()),
        };
        nodes.push(node);
    }
    nodes.extend(transfers);
    if normal == Types(0) {
        return Err("Ruby loop needs a normal exit".into());
    }
    let returned = m.expressions.borrow_mut().fresh(Expr::EachValue {
        event: parameter, encoding: None, pair: None, shared: false,
    }, normal);
    let exits = std::iter::once(EachExit::Return { home: home.clone(), value: returned })
        .chain(exceptions).collect();

    let array = Value::Record("while initial registers".into(), initial.to_vec().into());
    Ok((EachStep { iteration: ArrayEach {
        array, hash_input: false, shared_array_input: false, reverse: false, map_in_place: false,
        input_start: None, hash: None, collect: false, shared_output: false,
        parameter, root: plan.root.ok_or("loop body is empty")?, nodes,
    }, exits, receiver: Value::Nil, destination: 0, after: None }, widened, plan.instruction_visits))
}

fn private_copy(arena: &expr::Expressions, value: &Value, scope: ExprId) -> bool {
    let Value::Dynamic { id, .. } = value else { return false };
    if arena.scopes.get(id) != Some(&scope) || arena.saved_strings.contains(id) {
        return false;
    }
    match &arena.nodes[id.0 as usize] {
        Expr::Copy { .. } => true,
        Expr::Snapshot { value, .. } | Expr::Encoded { value, .. }
        | Expr::KnownBytes { value, .. } => private_copy(arena, value, scope),
        _ => false,
    }
}

fn readonly(action: &Action) -> bool {
    matches!(action, Action::Read { .. } | Action::Snapshot { .. } | Action::ArrayAt { .. }
        | Action::LastArray { .. } | Action::Count { .. } | Action::HandlerValues { .. })
}

// Export exception fields before leaving the loop's runtime register scope.
struct Export<'a> {
    outer: &'a mut Machine,
    state: &'a crate::state::State,
    event: u32,
    values: Vec<Value>,
    outputs: std::collections::HashMap<Value, Value>,
}

impl Export<'_> {
    fn error(&mut self, value: &Value) -> Result<Value, Failure> {
        let Value::Error { class, message, identity, backtrace, cause, cause_explicit } = value else {
            return Err("loop exception has unknown class".into());
        };
        if **cause != Value::Nil && **cause != crate::control_context::active(&self.outer.stack) {
            return Err("loop exception cause is not represented".into());
        }
        Ok(Value::Error {
            class: class.clone(),
            message: Box::new(self.value(message)?),
            identity: Box::new(self.value(identity)?),
            backtrace: Box::new(self.value(backtrace)?),
            cause: cause.clone(),
            cause_explicit: *cause_explicit,
        })
    }

    fn value(&mut self, value: &Value) -> Result<Value, Failure> {
        self.field(value, 0)
    }

    fn field(&mut self, value: &Value, depth: usize) -> Result<Value, Failure> {
        if depth >= 32 || self.values.len() > 255 {
            return Err("loop exception has too many fields".into());
        }
        if let Some(output) = self.outputs.get(value) {
            return Ok(output.clone());
        }
        let output = match value {
            Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Bytes(_) | Value::Saved(_)
            | Value::Float(_) | Value::Symbol(_) | Value::Class(_) =>
                value.clone(),
            Value::Dynamic { types, .. } => {
                let mut arena = self.outer.expressions.borrow_mut();
                let encoding = arena.encoding(value);
                let element = arena.element(value);
                let result = arena.fresh(Expr::HandlerValue {
                    event: self.event, field: self.values.len() as u8, joined_string: false,
                    shared_heap_read: false, encoding, modes: None, element,
                }, *types);
                self.values.push(value.clone());
                result
            }
            Value::Record(kind, fields) => {
                let fields: Result<Vec<_>, _> = fields.iter().map(|field| self.field(field, depth + 1)).collect();
                Value::Record(kind.clone(), fields?.into())
            }
            Value::Pointer { id, domain } => Value::Pointer {
                id: Box::new(self.field(id, depth + 1)?),
                domain: domain.clone(),
            },
            Value::Sequence(fields) => {
                let fields: Result<Vec<_>, _> = fields.iter().map(|field| self.field(field, depth + 1)).collect();
                Value::Sequence(fields?.into())
            }
            Value::Local(_) => {
                let object = self.state.object(value)?;
                if !matches!(object.kind.as_str(), "Array" | "ExceptionIdentity")
                    || !object.pairs.is_empty() || object.default != Value::Nil || !object.site.is_empty()
                {
                    return Err(format!("loop exception cannot export a local {}", object.kind).into());
                }
                let data = object.data.iter().map(|item| self.field(item, depth + 1)).collect::<Result<Vec<_>, _>>()?;
                let ivars = object.ivars.iter().map(|(name, value)| {
                    Ok((name.clone(), self.field(value, depth + 1)?))
                }).collect::<Result<_, Failure>>()?;
                let (copy, state) = self.outer.state.allocate(&object.class, &object.kind, ivars, data);
                self.outer.state = state;
                if self.state.frozen.contains(&value.local()?) {
                    self.outer.state.frozen.insert(copy.local()?);
                }
                copy
            }
            _ => return Err(format!("loop exception field is not represented: {:?}", std::mem::discriminant(value)).into()),
        };
        if self.state.escaped_bytes.contains(value) {
            self.outer.state.escaped_bytes.insert(output.clone());
        }
        if self.state.frozen_bytes.contains(value) {
            self.outer.state.frozen_bytes.insert(output.clone());
        }
        self.outputs.insert(value.clone(), output.clone());
        Ok(output)
    }
}
