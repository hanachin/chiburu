//! Outline a Ruby loop as a Wasm loop. Live registers written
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
    header: usize,
    latches: Rc<[usize]>,
    resume: bool,
    slots: Vec<usize>,
    pub boundary: usize,
}

impl Stop {
    pub(crate) fn retain(&self, required: &mut num_bigint::BigUint) {
        for &slot in &self.slots { required.set_bit(slot as u64, true); }
    }

    pub(crate) fn next(&self, frame: &crate::machine::Activation) -> Option<usize> {
        if frame.frame != self.frame { return None; }
        self.latches.get(self.latches.partition_point(|pc| *pc < frame.pc)).copied()
            .or_else(|| self.resume.then_some(*self.latches.last().unwrap() + 1).filter(|&pc| pc >= frame.pc))
    }

    pub fn result(&self, m: &Machine, initial: bool) -> Option<Value> {
        let frame = m.stack.last()?;
        if frame.frame != self.frame { return None; }
        if self.resume && frame.pc > *self.latches.last()? {
            // A normal exit rejoins this activation. A handler must first
            // consume its pending error or transfer in the original scope.
            if m.state.object(&self.frame).ok()?.ivars.get("pending").is_none_or(|v| *v == Value::Nil)
                && crate::control_context::active(&m.stack) == Value::Nil
            {
                let live = m.register_liveness(frame)?;
                let mut values = vec![Value::int(frame.pc as i64)];
                for (i, value) in frame.registers.iter().enumerate().skip(1) {
                    if live.at_join[frame.pc].bit(i as u64) {
                        values.push(Value::int(i as i64));
                        values.push(m.resolve(value));
                    }
                }
                return Some(Value::Record("while resume".into(), values.into()));
            }
            return None;
        }
        // A JMPUW crossing an ensure is not a backedge until the
        // pending transfer actually reaches this header.
        let backedge = frame.pc == self.header && !initial
            || self.next(frame) == Some(frame.pc) && direct_jump(frame, self.header);
        backedge.then(|| Value::Record(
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
            (Some((low, high)), Some((a, b))) => Some((low.min(a), high.max(b))),
            (bound, None) | (None, bound) => bound,
        };
    }

    // Join all backedges before widening. Moving an endpoint beyond the
    // first threshold must not keep growing it by one on every traversal.
    // At the outer thresholds integer lowering emits checked arithmetic.
    fn widen(&mut self, prior: Self) {
        let (Some((lo, hi)), Some((a, b))) = (&mut self.integer, prior.integer) else { return };
        if *lo < a {
            *lo = if *lo >= i32::MIN as i64 { i32::MIN as i64 } else { crate::integer_limits::MINIMUM as i64 };
        }
        if *hi > b {
            *hi = if *hi <= i32::MAX as i64 { i32::MAX as i64 } else { crate::integer_limits::MAXIMUM as i64 };
        }
    }
}

fn direct_jump(frame: &crate::machine::Activation, header: usize) -> bool {
    frame.record.instructions[frame.pc].op == Opcode::Jump
        || frame.flow.handler(&frame.record, frame.pc, &frame.handled, true, Some(header)).is_none()
}

fn eligible(record: &Record, header: usize, end: usize, flow: &crate::flow::Flow) -> bool {
    if !record.children.is_empty() || !flow.valid || !flow.context_known || record.nregs > 256 {
        return false;
    }
    record.instructions.iter().enumerate().take(end + 1).skip(header).all(|(pc, row)| {
        !matches!(row.op, Opcode::GetUpvar | Opcode::SetUpvar | Opcode::BlockPush
            | Opcode::BlockCall | Opcode::Break | Opcode::ArgumentArray)
            && flow.targets[pc].is_none_or(|to| to > pc
                || to >= header && to < pc && matches!(row.op, Opcode::Jump | Opcode::JumpUnwind))
    })
}

/// The entry shape and the live registers at a source backedge depend only
/// on the bytecode and are shared by all activations of this record.
#[derive(Clone, Debug)]
pub(crate) struct Shape {
    header: usize,
    latches: Rc<[usize]>,
    slots: Rc<std::cell::OnceCell<Rc<[usize]>>>,
}

fn outline_shape<'a>(m: &Machine, frame: &'a crate::machine::Activation) -> Option<&'a Shape> {
    if frame.closure != Value::Nil
        || m.world.request_dispatch_changed || m.world.request_constants_changed
        || !matches!(frame.return_to, crate::machine::ReturnTo::Caller)
    {
        return None;
    }
    let shape = frame.flow.loop_shapes.get_or_init(|| {
        // Every jump to the same header feeds one vector of loop
        // parameters. In particular, next may skip the final assignment.
        let mut jumps = std::collections::BTreeMap::<usize, Vec<usize>>::new();
        for (pc, &target) in frame.flow.targets.iter().enumerate() {
            if let Some(header) = target.filter(|&header| header < pc) {
                jumps.entry(header).or_default().push(pc);
            }
        }
        let mut shapes = std::collections::BTreeMap::new();
        for (header, jumps) in jumps {
            if !eligible(&frame.record, header, *jumps.last().unwrap(), &frame.flow) { continue; }
            let latches: Rc<[usize]> = jumps.into();
            let shape = Shape { header, latches, slots: Default::default() };
            // A protected next may be the only reachable backedge.
            // Here the loop parameters are known after running ensure.
            if frame.flow.unwind_headers.contains(&header) {
                shapes.insert(header, shape.clone());
            }
            for &pc in shape.latches.iter() {
                shapes.insert(pc, shape.clone());
            }
        }
        shapes
    }).get(&frame.pc)?;
    if frame.pc != shape.header && !direct_jump(frame, shape.header) { return None; }
    if let Some(parent) = &m.source_loop {
        if parent.frame != frame.frame || shape.header <= parent.header
            || shape.latches.last() >= parent.latches.last() { return None; }
    }
    Some(shape)
}

pub(crate) fn can_outline(m: &Machine, frame: &crate::machine::Activation) -> bool {
    outline_shape(m, frame).is_some()
}

// Walk the operands of the condition, excluding loop-carried values
// that only contribute to the result. A short literal String can
// have a dynamic identity while all its characters are source-known.
enum Guard { Static, LiteralString, Dynamic }

fn loop_guard(m: &Machine, frame: &crate::machine::Activation, header: usize, latch: usize) -> Guard {
    let body = &frame.record.instructions[header..latch];
    let Some(end) = body.iter().position(|row| crate::flow::conditional(&row.op)) else { return Guard::Static };
    let mut inputs = crate::frame_liveness::operands(&body[end], frame.record.nregs).0;
    let mut reads_string = false;
    for row in body[..end].iter().rev() {
        if matches!(row.op, Opcode::Jump | Opcode::JumpUnwind) { return Guard::Static; }
        let (uses, defs) = crate::frame_liveness::operands(row, frame.record.nregs);
        let replaced = &inputs & defs;
        if replaced.bits() != 0 {
            if matches!(row.op, Opcode::SendZero | Opcode::Send) && row.args.get(1)
                .and_then(|&index| frame.record.symbols.get(index as usize))
                .is_some_and(|name| matches!(name.as_str(), "size" | "length" | "bytesize" | "getbyte"))
            {
                reads_string = true;
            }
            inputs ^= replaced;
            inputs |= uses;
        }
    }
    let mut guard = Guard::Static;
    let mut index = false;
    let mut other = false;
    for (i, value) in frame.registers.iter().enumerate() {
        if !inputs.bit(i as u64) { continue; }
        let value = m.resolve(value);
        if matches!(value, Value::Integer(_)) {
            index = true;
        } else if matches!(value, Value::Dynamic { .. }) {
            let arena = m.expressions.borrow();
            if arena.mutable_string_content(&value)
                || !arena.literal_content(&value).is_some_and(|(bytes, _)| bytes.len() <= 64)
            {
                return Guard::Dynamic;
            }
            guard = Guard::LiteralString;
        } else if i != 0 {
            // Sends also keep self (R0) live for the caller's frame.
            other = true;
        }
    }
    match guard {
        Guard::LiteralString if !reads_string || !index || other => Guard::Dynamic,
        _ => guard,
    }
}

pub(crate) fn outline(m: &mut Machine) -> Result<Option<(EachStep, u64)>, Failure> {
    let Some(frame) = m.stack.last() else { return Ok(None) };
    let at_header = frame.flow.unwind_headers.contains(&frame.pc);
    if !at_header && !frame.flow.targets.get(frame.pc).is_some_and(|to| to.is_some_and(|header| header < frame.pc))
    {
        return Ok(None);
    }
    let Some(shape) = outline_shape(m, frame) else { return Ok(None) };
    let header = shape.header;
    let latches = shape.latches.clone();
    let Some(live) = m.register_liveness(frame) else { return Ok(None) };
    let slots = shape.slots.get_or_init(|| crate::frame_liveness::loop_slots(
        &frame.record, &live.at_join[header], header, *latches.last().unwrap(),
    ).into()).clone();
    // A send such as setbyte changes a String without assigning the
    // register. Carry an unaliased local duplicate as another loop value.
    let ordinary = slots.len();
    let mut slots = slots.to_vec();
    let prefix = &frame.record.instructions[..header];
    let scalar = Types::INT.union(Types::BOOL).union(Types::NIL);
    if frame.record.symbols.iter().any(|name| name == "setbyte")
        && slots.iter().all(|&i| expr::types(&m.resolve(&frame.registers[i]))
            .is_some_and(|ty| ty.subset(scalar)))
    {
        for (pc, pair) in prefix.windows(2).enumerate() {
            let [dup, store] = pair else { unreachable!() };
            if dup.op != Opcode::SendZero || store.op != Opcode::Move
                || dup.args[0] != store.args[1] || frame.record.symbols[dup.args[1] as usize] != "dup"
            { continue; }
            let slot = store.args[0] as usize;
            if slot == 0 || slot >= frame.record.nlocals || slots.contains(&slot)
                || !live.at_join[header].bit(slot as u64)
                || prefix.iter().any(|row| crate::flow::conditional(&row.op) || row.op == Opcode::Jump)
                || prefix[pc + 2..].iter().any(|row| {
                    let (uses, defs) = crate::frame_liveness::operands(row, frame.record.nregs);
                    uses.bit(slot as u64) || defs.bit(slot as u64)
                })
            { continue; }
            let value = m.resolve(&frame.registers[slot]);
            if expr::types(&value) == Some(Types::BYTES)
                && crate::string_replace::owned_copy(&m.expressions.borrow(), &value)
                && !crate::string_mutability::shared(m, &value)
                && !crate::string_mutability::frozen(m, &value)
            {
                slots.push(slot);
                break;
            }
        }
    }
    let initial = slots.iter().map(|&slot| m.resolve(&frame.registers[slot])).collect::<Vec<_>>();
    // The counter can start as a literal on every incoming edge.
    // A dynamic, invariant upper bound still requires a runtime loop.
    let dynamic = initial.iter().any(|value| matches!(value, Value::Dynamic { .. }));
    match loop_guard(m, frame, header, *latches.last().unwrap()) {
        Guard::LiteralString => return Ok(None),
        Guard::Static if !dynamic => return Ok(None),
        _ if initial.is_empty() => return Ok(None),
        _ => {}
    }
    let Some(mut types) = initial.iter().map(|value| Operand::from_value(m, value)).collect::<Option<Vec<_>>>() else { return Ok(None) };
    // Widen only from values carried by actual backedges.
    let home = frame.frame.clone();
    let scope = m.expressions.borrow().scope;
    let state = m.state.clone();
    let mut visits = 0;
    // All type masks grow monotonically and every integer endpoint
    // has a finite chain. A register may depend on many other slots.
    loop {
        let outcome = iteration(m, header, latches.clone(), &slots, &types, &initial, &home, ordinary);
        m.expressions.borrow_mut().scope = scope;
        let (result, mut incoming, effort) = outcome?;
        for (next, prior) in incoming.iter_mut().zip(&types) { next.widen(*prior); }
        visits += effort;
        if incoming == types {
            return Ok(Some((result, visits)));
        }
        m.state = state.clone();
        types = incoming;
    }
}

fn iteration(
    m: &mut Machine, header: usize, latches: Rc<[usize]>, slots: &[usize], types: &[Operand],
    initial: &[Value], home: &Value, ordinary: usize,
) -> Result<(EachStep, Vec<Operand>, u64), Failure> {
    let mut child = m.clone();
    child.effects.clear();
    child.counts = Default::default();
    child.node_budget = 16_384;
    child.nested_analysis_visits = 0;
    child.array_callback_depth = child.array_callback_depth.max(2);
    let frame = m.stack.last().unwrap();
    // Keeping a subsequent loop in this body's tail would duplicate its
    // work at every exit, or recursively re-enter an enclosing loop.
    let resume = ordinary != slots.len() || frame.flow.targets.iter().enumerate().skip(*latches.last().unwrap() + 1)
        .any(|(pc, target)| target.is_some_and(|to| to < pc));
    child.source_loop = Some(Stop {
        frame: home.clone(), header, latches, resume, slots: slots.to_vec(), boundary: m.stack.len() - 1,
    });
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
            if field >= ordinary {
                return arena.fresh_copy(read);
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
    let owned = operands[ordinary..].to_vec();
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
    let mut exits = Vec::new();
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
            Node::ArrayEach { iteration, next, failures } if iteration.source_loop_initial().is_some() =>
                EachNode::Loop { iteration, next, failures },
            Node::RegionExit(usize::MAX) => EachNode::Invalid,
            Node::Exit(exit) if exit.effects.is_empty() => {
                let mut state = exit.state.clone();
                state.assumptions = immutable_facts.clone();
                crate::loop_backref::restore_for_projection(&entry, &mut state, &mut Default::default())?;
                let arena = m.expressions.borrow();
                let returned = match &exit.completion {
                    Completion::Return(Value::Record(tag, values)) if matches!(tag.as_ref(), "while backedge" | "while resume") =>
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
                        || if owned.contains(key) || private_copy(&m.expressions.borrow(), key, parameter)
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
                        // Never split the identity of a mutable copy across
                        // loop parameters, including on later iterations.
                        if !owned.is_empty() && values[..ordinary].iter().any(|v|
                            expr::types(v).is_none_or(|ty| !ty.subset(Types::INT.union(Types::BOOL).union(Types::NIL))))
                        {
                            return Err("loop may retain an alias of a mutable string".into());
                        }
                        for (domain, value) in widened.iter_mut().zip(values.iter()) {
                            domain.add(Operand::from_value(m, value).ok_or("loop operand is not represented")?);
                        }
                        let next = NodeId(tail_start + transfers.len() as u32);
                        transfers.push(EachNode::Advance { append: None, cursor: None });
                        EachNode::Hash { action: Rc::new(Action::HandlerValues {
                            event: parameter.0, values: values.to_vec(),
                        }), next }
                    }
                    Completion::Return(value) if !matches!(value, Value::Record(tag, _) if tag.as_ref() == "while resume") => {
                        let types = expr::types(value).filter(|types| types.subset(Types::NIL.union(Types::BOOL).union(Types::INT)))
                            .ok_or("loop return needs a represented scalar")?;
                        normal = normal.union(types);
                        EachNode::Stop { index: 0, value: Some(value.clone()), append: None, cursor: None }
                    }
                    Completion::Raise(_) | Completion::Return(Value::Record(..)) => {
                        let event = m.expressions.borrow().nodes.len() as u32;
                        let mut export = Export {
                            outer: m, state: &exit.state, prior: &baseline, event,
                            values: Vec::new(), outputs: std::collections::HashMap::new(),
                        };
                        let index = exits.len() + 1;
                        exits.push(match &exit.completion {
                            Completion::Raise(error @ Value::Error { .. }) => EachExit::Raise(export.value(error)?),
                            Completion::Raise(_) => return Err("loop exception has unknown class".into()),
                            Completion::Return(Value::Record(_, fields)) => {
                                let pc = fields[0].small()? as usize;
                                let mut registers = Vec::new();
                                for pair in fields[1..].chunks_exact(2) {
                                    let i = pair[0].small()? as usize;
                                    if pair[1] != export.outer.stack.last().unwrap().registers[i] {
                                        registers.push((i, export.value(&pair[1])?));
                                    }
                                }
                                EachExit::Resume { pc, registers }
                            }
                            _ => unreachable!(),
                        });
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
        if exits.is_empty() { return Err("Ruby loop needs an exit".into()); }
        for node in &mut nodes {
            if let EachNode::Stop { index, .. } = node { *index -= 1; }
        }
    } else {
        let returned = m.expressions.borrow_mut().fresh(Expr::EachValue {
            event: parameter, encoding: None, pair: None, shared: false,
        }, normal);
        // EachValue carries the selected exit at runtime. Retain the union
        // of its normal integer bounds so a caller can perform arithmetic
        // without depending on one particular branch or on an exception exit.
        let returned = if normal == Types::INT {
            let mut arena = m.expressions.borrow_mut();
            let bounds = nodes.iter().filter_map(|node| match node {
                EachNode::Stop { index: 0, value: Some(value), .. } => Some(value),
                _ => None,
            }).try_fold((i128::MAX, i128::MIN), |(low, high), value| {
                let (a, b) = arena.integer_interval(value, 64)?;
                Some((low.min(a), high.max(b)))
            });
            match bounds {
                Some((low, high)) if low <= high && low >= crate::integer_limits::MINIMUM
                    && high <= crate::integer_limits::MAXIMUM =>
                    arena.apply(PureOp::BoundedInteger { low: low as i64, high: high as i64 }, vec![returned], normal),
                _ => returned,
            }
        } else { returned };
        exits.insert(0, EachExit::Return { home: home.clone(), value: returned });
    }

    let array = Value::Record("while initial registers".into(), initial.to_vec().into());
    Ok((EachStep { before: vec![], iteration: ArrayEach {
        array, hash_input: false, shared_array_input: false, reverse: false, map_in_place: false,
        indexed: false, input_start: None, hash: None, collect: false, shared_output: false,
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

// Export live registers and exception fields before leaving the loop's runtime register scope.
struct Export<'a> {
    outer: &'a mut Machine,
    state: &'a crate::state::State,
    prior: &'a crate::state::State,
    event: u32,
    values: Vec<Value>,
    outputs: std::collections::HashMap<Value, Value>,
}

impl Export<'_> {
    fn value(&mut self, value: &Value) -> Result<Value, Failure> {
        self.field(value, 0)
    }

    fn field(&mut self, value: &Value, depth: usize) -> Result<Value, Failure> {
        if depth >= 32 || self.values.len() > 255 {
            return Err("loop exit has too many fields".into());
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
                if let Some((low, high)) = arena.integer_interval(value, 64).filter(|&(low, high)|
                    *types == Types::INT && low >= crate::integer_limits::MINIMUM && high <= crate::integer_limits::MAXIMUM) {
                    arena.apply(PureOp::BoundedInteger { low: low as i64, high: high as i64 }, vec![result], *types)
                } else { result }
            }
            Value::Error { class, message, identity, backtrace, cause, cause_explicit } => Value::Error {
                class: class.clone(),
                message: Box::new(self.field(message, depth + 1)?),
                identity: Box::new(self.field(identity, depth + 1)?),
                backtrace: Box::new(self.field(backtrace, depth + 1)?),
                cause: if **cause == crate::control_context::active(&self.outer.stack) {
                    cause.clone()
                } else {
                    Box::new(self.field(cause, depth + 1)?)
                },
                cause_explicit: *cause_explicit,
            },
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
            // The projection above checked every identity live on
            // entry. A surviving alias must keep that identity, even
            // when it leaves the loop in a different register.
            Value::Local(id) if self.prior.heap.contains_key(id) => value.clone(),
            Value::Local(_) => {
                let object = self.state.object(value)?;
                if !matches!(object.kind.as_str(), "Array" | "ExceptionIdentity")
                    || !object.pairs.is_empty() || object.default != Value::Nil || !object.site.is_empty()
                {
                    return Err(format!("loop exit cannot export a local {}", object.kind).into());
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
            _ => return Err(format!("loop exit field is not represented: {:?}", std::mem::discriminant(value)).into()),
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn join_every_latch_before_widening_both_integer_endpoints() {
        let range = |a, b| Operand {
            types: Types::INT, integer: Some((a, b)), array_items: Types(0), hash_items: Types(0),
        };
        let start = range(0, 0);
        let mut joined = start;
        joined.add(range(-1, 0));
        joined.add(range(0, 3));
        joined.widen(start);
        let small = range(i32::MIN as i64, i32::MAX as i64);
        assert_eq!(joined, small);
        joined.add(range(i32::MIN as i64 - 1, i32::MAX as i64 + 1));
        joined.widen(small);
        assert_eq!(joined, range(crate::integer_limits::MINIMUM as i64, crate::integer_limits::MAXIMUM as i64));
        let full = joined;
        joined.add(small);
        joined.widen(full);
        assert_eq!(joined, full);
    }
}
