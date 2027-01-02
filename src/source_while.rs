//! Outline a Ruby loop as a Wasm loop. The body plan determines which
//! locals, fields and private string versions must cross the backedge.
use crate::{
    builtins::Failure,
    expr::{self, Expr, PureOp, Types},
    flow::Record,
    heap_strings::Modes,
    host_each::{EachExit, EachStep, Location},
    ids::{ExprId, NodeId},
    machine::{Completion, Machine},
    opcode::Opcode,
    plan::{ArrayEach, EachNode, Node},
    runtime_hashes::Action,
    symbolic::join::private_copy,
    value::Value,
};
use std::rc::Rc;
mod demands;
pub(crate) use demands::Demands;
mod frontier;
pub(crate) use frontier::Frontier;
// A loop can inline a chain of parser callbacks. Limit its own work
// separately from the nested bodies charged to the enclosing analysis.
pub(crate) const BODY_LIMIT: u64 = 65_536;

// A recursive call needs a coherent view of its entire input graph.
// Report all known demands to the loop that owns the objects in one
// suspension. IDs are valid only in the enclosing activation.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Table {
    Local(u64),
    Published(ExprId),
}

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Input {
    Array(u64),
    Cursor(u64),
    NestedHash(u64),
    Dictionary(u64),
    SymbolCell { id: u64, record: u64, path: Vec<String> },
    FrozenInput(u64),
    DiscoverStores,
    CallbackHash(u64),
    PartitionedDictionary(ExprId),
    ObjectIndex { id: u64, rows: ExprId },
    RowTable { root: Table, columns: Rc<[u16]>, rows: Option<ExprId> },
}

impl Input {
    fn id(&self) -> Option<u64> {
        match self {
            Self::Array(id) | Self::CallbackHash(id) | Self::Cursor(id) | Self::NestedHash(id) | Self::Dictionary(id) => Some(*id),
            Self::ObjectIndex { id, .. } | Self::SymbolCell { id, .. } | Self::RowTable { root: Table::Local(id), .. } => Some(*id),
            Self::FrozenInput(_) | Self::PartitionedDictionary(_) | Self::RowTable { .. } | Self::DiscoverStores => None,
        }
    }
}

type Contracts = Rc<Vec<Rc<crate::arrays::objects::Layout>>>;

// Local to one loop proof. A speculative retry cannot publish a body.
pub(crate) type Selector = (u64, usize, Rc<str>);
type RetryArm = Rc<std::cell::RefCell<Option<Selector>>>;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Stop {
    pub frame: Value,
    header: usize,
    latches: Rc<[usize]>,
    wait: Rc<[usize]>,
    resume: bool,
    slots: Vec<usize>,
    fixed: Rc<[(usize, Value)]>,
    pub boundary: usize,
    pub(crate) first_local: u64,
    // If an unrepresented receiver blocks recursion, try producer
    // branches first once, without changing the input contract.
    pub(crate) store_discovery: Option<RetryArm>,
    // The owning loop checks all pending stores before accepting a plan.
    // Nested loops borrow the batch but cannot submit younger collectors.
    pub(crate) tree_learning: Option<(usize, crate::arrays::objects::tree::Discovery)>,
    pub(crate) contracts: Contracts,
}

impl Stop {
    pub(crate) fn retain(&self, required: &mut num_bigint::BigUint) {
        for &slot in &self.slots { required.set_bit(slot as u64, true); }
        for (slot, _) in self.fixed.iter() { required.set_bit(*slot as u64, true); }
    }

    #[cfg(test)]
    pub(crate) fn with_latch(frame: Value, latch: usize) -> Self {
        Self {
            frame, header: 0, wait: Rc::from([]), latches: Rc::from([latch]), resume: true, slots: vec![], fixed: Rc::from([]),
            boundary: 0, first_local: 0, store_discovery: None, tree_learning: None, contracts: Default::default(),
        }
    }

    pub(crate) fn latch(&self, frame: &Value, origin: usize) -> Option<usize> {
        if *frame != self.frame { return None; }
        self.latches.get(self.latches.partition_point(|pc| *pc < origin)).copied()
    }

    pub(crate) fn next(&self, frame: &crate::machine::Activation) -> Option<usize> {
        if frame.frame != self.frame { return None; }
        if let Some(&pc) = self.wait.get(self.wait.partition_point(|pc| *pc < frame.pc)) {
            return Some(self.latch(&frame.frame, frame.pc).map_or(pc, |latch| latch.min(pc)));
        }
        self.latch(&frame.frame, frame.pc)
            .or_else(|| self.resume.then_some(*self.latches.last().unwrap() + 1).filter(|&pc| pc >= frame.pc))
    }

    pub fn result(&self, m: &Machine, initial: bool) -> Option<Result<Value, Failure>> {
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
                return Some(Ok(Value::Record("while resume".into(), values.into())));
            }
            return None;
        }
        // A JMPUW crossing an ensure is not a backedge until the
        // pending transfer actually reaches this header.
        let backedge = frame.pc == self.header && !initial
            || self.latches.binary_search(&frame.pc).is_ok() && direct_jump(frame, self.header);
        if !backedge { return None; }
        // A captured local may be written by a block outside this loop.
        // Every latch must prove that it still names the original object.
        // The normal state projection checks all changes to its contents.
        if self.fixed.iter().any(|(slot, value)| m.resolve(&frame.registers[*slot]) != *value) {
            return Some(Err("loop rebinds a captured object without a runtime operand".into()));
        }
        Some(Ok(Value::Record(
            "while backedge".into(),
            self.slots.iter().map(|&slot| {
                let mut value = m.resolve(&frame.registers[slot]);
                // A fresh nested dictionary may already be stored in a row.
                // The Ruby local and that row must carry the same header.
                if let Value::Local(id) = value {
                    if let Some(hash @ Value::Dynamic { id: header, types: Types::HASH }) =
                        m.state.runtime_hashes.get(&id).filter(|_| id >= self.first_local)
                    {
                        let arena = m.expressions.borrow();
                        if arena.record_children.contains_key(header)
                            && arena.heap_regions(hash).is_some_and(|r| r.whole.values(Types::HASH)
                                .is_some_and(|v| !v.contains(crate::heap_regions::COLLECTIONS)))
                        {
                            value = hash.clone();
                        }
                    }
                }
                let bound = crate::integer_limits::loop_interval(m, &value);
                if let (Value::Dynamic { types: Types::INT, .. }, Some((low, high))) = (&value, bound) {
                    m.expressions.borrow_mut().apply(PureOp::BoundedInteger { low, high }, vec![value], Types::INT)
                } else {
                    value
                }
            }).collect::<Vec<_>>().into(),
        )))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Operand {
    types: Types,
    // Union the tags of the String arms of all reaching definitions.
    // Nil and other non-string alternatives add no encoding.
    modes: Modes,
    integer: Option<(i64, i64)>,
    array_items: Types,
    hash_items: Types,
    hash_keys: Types,
    // For a lifted field all aliases keep the original header. Retain
    // its write bounds independently of the union of readable values.
    collection: Option<crate::heap_regions::Domains>,
    shape: Option<crate::arrays::objects::live::Shape>,
}

impl Operand {
    fn from_value(m: &Machine, value: &Value) -> Option<Self> {
        let types = crate::runtime_hashes::type_with_symbol(value)?;
        // A phi can retain the prior match position (Integer or nil)
        // on one edge and a boolean sentinel on another. The bound is a
        // property of the Integer arm only. Keep the full tag set below.
        let integer = match value {
            Value::Dynamic { id, .. } if types.contains(Types::INT) && types != Types::INT
                && types.subset(Types::INT.union(Types::BOOL).union(Types::NIL)) =>
                crate::integer_limits::loop_interval(m, &Value::Dynamic { id: *id, types: Types::INT }),
            _ => crate::integer_limits::loop_interval(m, value),
        };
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
        let shape = crate::arrays::objects::live::shape(&m.expressions.borrow(), value);
        if types.contains(Types::INSTANCE) && shape.is_none() { return None; }
        let modes = crate::heap_strings::expression_modes(&m.expressions.borrow(), value, 32);
        let hash_keys = if hash_items == Types(0) { Types(0) } else {
            m.expressions.borrow().heap_regions(value).map_or(Types::OPTIONAL_BYTES,
                |r| r.whole.levels[0].hash_key_types())
        };
        Some(Self { types, modes, integer, array_items, hash_items, hash_keys, collection: None, shape })
    }

    fn add(&mut self, value: Self) {
        if self.shape.is_none() { self.shape = value.shape; }
        self.modes = self.modes.union(value.modes);
        self.types = self.types.union(value.types);
        self.array_items = self.array_items.union(value.array_items);
        self.hash_items = self.hash_items.union(value.hash_items);
        self.hash_keys = self.hash_keys.union(value.hash_keys);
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
    if !flow.valid || !flow.context_known || record.nregs > 256 {
        return false;
    }
    record.instructions.iter().enumerate().take(end + 1).skip(header).all(|(pc, row)| {
        !matches!(row.op, Opcode::Break | Opcode::ArgumentArray)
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
    if m.world.request_dispatch_changed || m.world.request_constants_changed
        || !matches!(frame.return_to, crate::machine::ReturnTo::Caller | crate::machine::ReturnTo::Catch(_))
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
            if frame.flow.unwind_headers.contains(&header) || frame.flow.loop_headers.contains(&header) {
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
        if parent.frame == frame.frame {
            if shape.header <= parent.header || shape.latches.last() >= parent.latches.last() { return None; }
        } else if m.stack.len() <= parent.boundary + 1
            // A call that adds a block has a different body at yield.
            // Give that activation its own loop boundary. Never key this
            // on a closure's identity: each recursive call can make a
            // fresh closure. A second block-taking activation must stop.
            || m.stack[parent.boundary..m.stack.len()-1].iter().any(|outer|
                outer.record.id == frame.record.id
                    && (outer.block != Value::Nil || !matches!(frame.block, Value::Block { .. })))
        {
            return None;
        }
    }
    Some(shape)
}

pub(crate) fn can_outline(m: &Machine, frame: &crate::machine::Activation) -> bool {
    outline_shape(m, frame).is_some()
}

// The proof for merging a callee's returns cannot schedule a loop of
// its own. A cursor condition depends on the next runtime input even
// when every register still holds the same reference.
pub(crate) fn cursor_header(m: &Machine) -> bool {
    let Some(frame) = m.stack.last() else { return false };
    if !frame.flow.loop_headers.contains(&frame.pc) { return false; }
    outline_shape(m, frame).is_some_and(|shape| matches!(
        loop_guard(m, frame, shape.header, *shape.latches.last().unwrap()), Guard::Cursor))
}

// Walk the operands of the condition, excluding loop-carried values
// that only contribute to the result. A short literal String can
// have a dynamic identity while all its characters are source-known.
enum Guard { Static, LiteralString, Dynamic, Cursor }

fn loop_guard(m: &Machine, frame: &crate::machine::Activation, header: usize, latch: usize) -> Guard {
    let body = &frame.record.instructions[header..latch];
    let Some(end) = body.iter().position(|row| crate::flow::conditional(&row.op)) else { return Guard::Static };
    let mut inputs = crate::frame_liveness::operands(&body[end], frame.record.nregs).0;
    let mut reads_string = false;
    let mut fields = Vec::new();
    for row in body[..end].iter().rev() {
        if matches!(row.op, Opcode::Jump | Opcode::JumpUnwind) { return Guard::Static; }
        let (uses, defs) = crate::frame_liveness::operands(row, frame.record.nregs);
        let replaced = &inputs & defs;
        if replaced.bits() != 0 {
            if row.op == Opcode::GetIvar {
                let key = &frame.record.symbols[row.args[1] as usize];
                if let Some(value) = m.state.object(&frame.receiver).ok().and_then(|o| o.ivars.get(key)) {
                    fields.push(value);
                }
            }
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
    let registers = frame.registers.iter().enumerate()
        .filter(|(i, _)| inputs.bit(*i as u64))
        .map(|(i, value)| (value, i == 0));
    for (value, is_self) in registers.chain(fields.into_iter().map(|field| (field, false))) {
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
        } else if m.state.object(&value).is_ok_and(|o| o.kind == "StringScanner") {
            // The scanner keeps the loop's state even without assignments.
            return Guard::Cursor;
        } else if !is_self {
            // Sends also keep self (R0) live for the caller's frame.
            other = true;
        }
    }
    match guard {
        // A stable object can hide a changing input, such as an Array
        // read through a getter. A split on this guard in the current
        // activation warrants trying the ordinary backedge proof. It
        // establishes neither the result nor the effects of another trip.
        Guard::Static if frame.visits.runtime_test(header + end) => Guard::Dynamic,
        Guard::LiteralString if !reads_string || !index || other => Guard::Dynamic,
        _ => guard,
    }
}

// A loop-carried Regexp used only as the argument of a scanner call
// needs its source and flags. Never substitute a record for an object
// whose identity, mutation or methods are observable in Ruby.
pub(crate) const PATTERN: &str = "loop scanner pattern";

fn scanner_only(frame: &crate::machine::Activation, live: &crate::frame_liveness::Liveness,
    slot: usize, header: usize, latch: usize) -> bool {
    let code = &frame.record.instructions;
    if live.captured.bit(slot as u64) || !frame.record.catch_handlers.is_empty() { return false; }
    let mut read = false;
    for pc in header..=latch {
        let row = &code[pc];
        if frame.flow.unwind[pc].iter().any(|&dest| !(header..=latch).contains(&dest)
            && live.at_join[dest].bit(slot as u64)) { return false; }
        if !crate::frame_liveness::operands(row, frame.record.nregs).0.bit(slot as u64) { continue; }
        if row.op != Opcode::Move || row.args[0] < frame.record.nlocals as i64 || pc >= latch { return false; }
        let send = &code[pc + 1];
        if send.op != Opcode::Send || send.args[0] + 1 != row.args[0] || send.args[2] != 1
            || !matches!(frame.record.symbols[send.args[1] as usize].as_str(), "scan" | "check" | "skip" | "match?")
            || live.after[pc + 1].bit(row.args[0] as u64) { return false; }
        read = true;
    }
    read
}

fn pattern_parts(m: &mut Machine, value: &Value) -> Result<Option<(Value, Value)>, Failure> {
    if let Value::Record(tag, fields) = value {
        if tag.as_ref() == PATTERN { return Ok(Some((fields[0].clone(), fields[1].clone()))); }
    }
    if !matches!(value, Value::Saved(_) | Value::Local(_)) || m.world.owner(value, &m.state)? != "Regexp" {
        return Ok(None);
    }
    if let Some((source, flags)) = crate::regexp::substitution_regexp(m, value)? {
        return Ok(Some((Value::Bytes(source.into()), Value::int(flags))));
    }
    let source = m.read_ivar(value, "@source")?;
    let flags = m.read_ivar(value, "@options")?;
    Ok((expr::types(&source) == Some(Types::BYTES) && expr::types(&flags) == Some(Types::INT))
        .then_some((source, flags)))
}

fn promote_array(m: &mut Machine, id: u64, before: &mut Vec<Action>) -> Result<(), Failure> {
    if m.state.runtime_arrays.contains_key(&id) || m.state.frozen.contains(&id)
        || m.state.escaped_arrays.contains(&id) || !m.state.heap.get(&id).is_some_and(|o|
            o.class == "Array" && o.kind == "Array" && o.ivars.is_empty() && o.site.is_empty())
    { return Err(Failure::NeedArrayPromotion(id, Types(15))); }
    before.extend(crate::host_each::Changes::scalar_collector(id).prepare_collections(m)?);
    let array = &m.state.runtime_arrays[&id];
    let items = crate::runtime_hashes::array_domain(m, array);
    m.expressions.borrow_mut().set_heap_regions(array, crate::heap_regions::Regions::writable_array(items));
    Ok(())
}

pub(crate) fn outline(m: &mut Machine, remaining: u64, visits: &mut u64) -> Result<Option<EachStep>, Failure> {
    let Some(frame) = m.stack.last() else { return Ok(None) };
    let at_header = frame.flow.unwind_headers.contains(&frame.pc);
    if !at_header && !frame.flow.loop_headers.contains(&frame.pc)
        && !frame.flow.targets.get(frame.pc).is_some_and(|to| to.is_some_and(|header| header < frame.pc))
    {
        return Ok(None);
    }
    let Some(shape) = outline_shape(m, frame) else { return Ok(None) };
    let header = shape.header;
    let latches = shape.latches.clone();
    // A scanner's cursor is already live at the header. Waiting for a
    // latch would duplicate the first iteration for every parser branch.
    let guard = loop_guard(m, frame, header, *latches.last().unwrap());
    if frame.pc == header && !at_header && !matches!(guard, Guard::Cursor) { return Ok(None); }
    let Some(live) = m.register_liveness(frame) else { return Ok(None) };
    let slots = shape.slots.get_or_init(|| crate::frame_liveness::loop_slots(
        &frame.record, &frame.flow, &live, header, *latches.last().unwrap(),
    ).into()).clone();
    // A send such as setbyte changes a String without assigning the
    // register. Carry an unaliased local duplicate as another loop value.
    let mut slots = slots.to_vec();
    // An unread match retained solely for the internal backref update
    // has no physical operand. The setter invalidates the lexical match.
    if crate::regexp::substitution_loop(m) {
        let code = &frame.record.instructions;
        slots.retain(|&slot| {
            if live.captured.bit(slot as u64) { return true; }
            !code.iter().enumerate().skip(header).all(|(pc, ins)| {
                if !crate::frame_liveness::operands(ins, frame.record.nregs).0.bit(slot as u64) { return true; }
                let [out, input] = ins.args.as_ref() else { return false };
                ins.op == Opcode::Move && *input == slot as i64
                    && code.get(pc + 1).is_some_and(|send| send.op == Opcode::SendSelf
                        && matches!(send.args.as_ref(), [dest, name, 1] if *dest + 1 == *out
                            && frame.record.symbols[*name as usize] == "__chiburu_backref_substitution_set"))
            })
        });
    }
    // assigned_by_child conservatively covers the whole activation.
    // For a non-scalar capture try identity as a loop invariant, with
    // an explicit obligation on every backedge, including next.
    let mut fixed = Vec::new();
    if matches!(guard, Guard::Dynamic | Guard::Cursor) {
        slots.retain(|&slot| {
            if live.assigned_by_child.bit(slot as u64) {
                let value = m.resolve(&frame.registers[slot]);
                if matches!(value, Value::Local(_)) {
                    fixed.push((slot, value));
                    return false;
                }
            }
            true
        });
    }
    let fixed: Rc<[_]> = fixed.into();
    let ordinary = slots.len();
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
    let mut initial = slots.iter().map(|&slot| m.resolve(&frame.registers[slot])).collect::<Vec<_>>();
    let mut patterns = Vec::new();
    if ordinary == slots.len() && matches!(guard, Guard::Cursor) {
        for i in 0..ordinary {
            if !matches!(initial[i], Value::Saved(_) | Value::Local(_))
                || !scanner_only(frame, &live, slots[i], header, *latches.last().unwrap()) { continue; }
            if let Some((source, flags)) = pattern_parts(&mut m.clone(), &initial[i])? {
                patterns.push((i, slots.len()));
                initial[i] = source;
                slots.push(slots[i]);
                initial.push(flags);
            }
        }
    }
    let ordinary = ordinary + patterns.len();
    // Seed direct writes first. A receiver can change even when the loop
    // never reassigns a local. Give these fields ordinary loop parameters.
    // A physical field or a change of presence needs a different proof.
    let mut fields = Vec::new();
    if let Ok(object) = m.state.object(&frame.receiver) {
        for ins in &frame.record.instructions[header..=*latches.last().unwrap()] {
            if ins.op != Opcode::SetIvar { continue; }
            let key = &frame.record.symbols[ins.args[1] as usize];
            let field = Location::Ivar(frame.receiver.local()?, key.clone());
            if fields.contains(&field) { continue; }
            let Some(value) = object.ivars.get(key) else { continue };
            let value = m.resolve(value);
            if !expr::types(&value).is_some_and(|t| t.subset(scalar.union(Types::BYTES))) { continue; }
            fields.push(field);
            initial.push(value);
        }
    }
    if initial.len() > 256 { return Ok(None); }
    // The counter can start as a literal on every incoming edge.
    // A dynamic, invariant upper bound still requires a runtime loop.
    let dynamic = initial.iter().any(|value| matches!(value, Value::Dynamic { .. }));
    match guard {
        Guard::LiteralString => return Ok(None),
        Guard::Static if !dynamic => return Ok(None),
        // Calls may advance a cursor or write a field without a local
        // assignment. Discover those locations from the first body plan.
        Guard::Cursor | Guard::Dynamic => {}
        _ if initial.is_empty() => return Ok(None),
        _ => {}
    }
    let Some(mut types) = initial.iter().map(|value| Operand::from_value(m, value)).collect::<Option<Vec<_>>>() else {
        return Ok(None);
    };
    // Widen only from values carried by actual backedges.
    let home = frame.frame.clone();
    let scope = m.expressions.borrow().scope;
    let mut state = m.state.clone();
    let mut before = Vec::new();
    let mut collectors = std::collections::BTreeMap::<u64, Value>::new();
    let mut header_fields = crate::arrays::objects::field_versions::Versions::default();
    let mut new_trees = std::collections::BTreeSet::new();
    let mut dictionaries = std::collections::BTreeMap::new();
    let mut provisional = std::collections::BTreeSet::new();
    let mut contracts = m.source_loop.as_ref().map(|stop| stop.contracts.clone()).unwrap_or_default();
    let rid = frame.record.id;
    let mut cursors = if m.native_frame.is_some() {
        m.recursive_methods.borrow().loop_demands.cursors(m, rid, header)
    } else { None };
    let mut store_discovery: Option<RetryArm> = None;
    // Inlined callers revisit the same loop during parent discovery
    // just as outlined bodies do. Only rebind locations, never values.
    let mut rebind = true;
    let mut try_entry_tags = m.expressions.borrow().shared_string_retags;
    let mut try_entry_text = m.expressions.borrow().shared_string_writes
        && m.state.assumptions.iter().any(|(key, bytes)| crate::request_environment::is_text_fact(key)
            && matches!(bytes, Value::Bytes(s) if s.is_empty()));
    // All type masks grow monotonically and every integer endpoint
    // has a finite chain. A register may depend on many other slots.
    loop {
        // Do not commit assumptions from a suspended body if a new
        // representation or write location makes the proof provisional.
        let mut assumed = types.clone();
        let mut assumed_fields = header_fields.clone();
        let mut effort = 0;
        let first_expression = m.expressions.borrow().nodes.len();
        // Resolve other input paths after cursor counters have become
        // shared cells so no stale loop operands are carried with them.
        let seed = if cursors.is_none() && std::mem::take(&mut rebind) {
            m.recursive_methods.borrow().loop_demands.rebind(m, rid, header, &fields, initial.len())
        } else { None };
        let seeded = seed.is_some();
        let probing = store_discovery.as_ref().is_some_and(|hint| hint.borrow().is_some());
        let outcome = if let Some(inputs) = cursors.take() {
            Err(Failure::NeedLoopInputs(inputs))
        } else if let Some((extra, changes)) = seed {
            Ok(Attempt::Discover(extra, changes, vec![]))
        } else {
            iteration(m, contracts.clone(), store_discovery.clone(), header, latches.clone(), &slots, fixed.clone(), &mut assumed, &initial, &home, ordinary,
                &fields, &patterns, &mut assumed_fields, &before, try_entry_text, try_entry_tags, remaining.saturating_sub(*visits), &mut effort)
        };
        m.expressions.borrow_mut().scope = scope;
        *visits += effort;
        if let Some(trace) = &m.trace_log {
            trace.source_loop(rid, || serde_json::json!({
                "irep": rid, "header": header, "instruction_visits": effort, "total_visits": *visits,
                "selector_retry": probing,
                "discovery": match &outcome {
                    Ok(Attempt::Discover(extra, changes, escapes)) => Some(serde_json::json!({
                        "escaped_inputs": escapes.len(),
                        "from_prior_call": seeded, "locations": extra.len(), "trees": changes.tree_ids().count(),
                        "collections": changes.has_collections(), "frozen_strings": changes.frozen_strings.len(),
                    })),
                    Ok(Attempt::SavedStrings(ids)) => Some(serde_json::json!({"saved_strings": ids.len()})),
                    _ => None,
                },
                "reason": outcome.as_ref().err().map(|error| match error {
                    Failure::NeedTreePromotion(root, _) => format!("NeedTreePromotion({root:?})"),
                    _ => format!("{error:?}"),
                }),
                "phase": match &outcome {
                    Ok(Attempt::Discover(..) | Attempt::SavedStrings(_) | Attempt::FreezeInputs(_) | Attempt::ForgetEmptyTables | Attempt::ForgetEntryText | Attempt::ForgetEntryTags) => "discover",
                    Ok(Attempt::Complete(..)) => "verify",
                    Err(_) => "interrupted",
                },
            }));
        }
        // A dynamic key cannot be inserted in the compile-time Hash even
        // during the discovery pass. Allocate the empty target once, then
        // replay the entire body, including reads before the first store.
        let outcome = match outcome {
            Err(Failure::DiscoveryBranches(_)) if probing => {
                // The selector no longer needs a new input. Verify all
                // successors together before committing any assumptions.
                store_discovery.as_ref().unwrap().take();
                m.state = state.clone();
                continue;
            }
            Err(Failure::NeedHashCopyDomain(site))
                if crate::symbolic::join::owns_copy(m, first_expression, site) =>
            {
                m.state = state.clone();
                continue;
            }
            Err(Failure::NeedTreePromotion(Value::Dynamic { id, types: Types::HASH }, schema))
                if dictionaries.contains_key(&id) =>
            {
                m.state = state.clone();
                let hash = &dictionaries[&id];
                let previous = m.expressions.borrow().object_rows.get(&id).cloned();
                schema.install(m, hash)?;
                if previous.as_ref() == m.expressions.borrow().object_rows.get(&id) {
                    return Err("dictionary object constraints did not converge".into());
                }
                m.expressions.borrow_mut().set_heap_regions(hash, crate::heap_regions::Regions::object_dictionary());
                continue;
            }
            Err(Failure::NeedTreePromotion(array @ Value::Dynamic { .. }, schema))
                if new_trees.iter().any(|id| state.runtime_arrays.get(id) == Some(&array)) =>
            {
                m.state = state.clone();
                schema.install(m, &array)?;
                continue;
            }
            // Two sibling loops can populate the same array in sequence.
            // Neither owns the other. Recheck their nearest enclosing
            // iteration using the wider contract at the original producer.
            Err(Failure::NeedTreePromotion(Value::Dynamic { id, .. }, schema))
                if id.0 as usize >= first_expression =>
            {
                let proposal = schema.into_contract()?;
                if contracts.contains(&proposal) { return Err("instance field constraints did not converge".into()); }
                Rc::make_mut(&mut contracts).push(proposal);
                m.state = state.clone();
                continue;
            }
            Err(Failure::NeedTreePromotion(Value::Local(id), schema)) if state.heap.contains_key(&id)
                && !state.runtime_arrays.contains_key(&id) =>
            {
                m.state = state.clone();
                new_trees.insert(id);
                let changes = crate::host_each::Changes::tree(id, *schema);
                before.extend(changes.prepare_collections(m)?);
                state = m.state.clone();
                continue;
            }
            Err(Failure::NeedLoopInputs(inputs)) => {
                // If a cursor or other input predates this loop, its owner
                // must allocate it first. Rediscover younger inputs on replay
                // rather than leaking child-local IDs to the parent.
                let outer = inputs.iter().cloned().filter(|input| match input {
                    Input::FrozenInput(_) => m.source_loop.is_some() || m.suspended_loop.is_some(),
                    Input::PartitionedDictionary(root) | Input::RowTable { root: Table::Published(root), .. } => !dictionaries.contains_key(root),
                    _ => m.source_loop.as_ref().map(|p| p.first_local).or(m.suspended_loop)
                        .zip(input.id()).is_some_and(|(first, id)| id < first),
                }).collect::<Vec<_>>();
                if !outer.is_empty() { return Err(Failure::NeedLoopInputs(outer)); }
                m.state = state.clone();
                for input in inputs {
                    // The first store can discover both the header and
                    // its columns. Install them together before replay.
                    if let Input::Dictionary(id) | Input::RowTable { root: Table::Local(id), .. } = input {
                        if let Some(demand) = m.native_frame.as_ref()
                            .and_then(|f| f.projection.as_ref()?.0.dictionary(id)) {
                            return Err(demand);
                        }
                        before.push(crate::runtime_hashes::dictionary(m, id)?);
                        let hash = &m.state.runtime_hashes[&id];
                        let Value::Dynamic { id, .. } = hash else { unreachable!() };
                        dictionaries.insert(*id, hash.clone());
                    }
                    match input {
                        Input::DiscoverStores => store_discovery = Some(RetryArm::default()),
                        Input::Array(id) => promote_array(m, id, &mut before)?,
                        Input::Cursor(id) => {
                            if m.native_frame.is_some() {
                                m.recursive_methods.borrow_mut().loop_demands.cursor(m, rid, header, id);
                            }
                            let cells = crate::string_scanner::share_fields(m, &Value::Local(id))?;
                            if cells.is_empty() { return Err("scanner fields already shared at loop entry".into()); }
                            before.push(Action::Materialize { allocations: cells });
                            // A shared cell replaces any earlier loop-carried copy.
                            for i in (0..fields.len()).rev() {
                                if matches!(&fields[i], Location::Ivar(owner, _) if *owner == id) {
                                    fields.remove(i);
                                    initial.remove(slots.len() + i);
                                    types.remove(slots.len() + i);
                                }
                            }
                        }
                        Input::CallbackHash(id) => {
                            if !crate::runtime_hashes::callback_collector(&m.state, id) || m.state.frozen.contains(&id) {
                                return Err("default Hash requires a fresh collector".into());
                            }
                            // Only the header is fixed. Leave the entry type in
                            // the loop contract until the first store is known.
                            let (event, hash) = crate::runtime_hashes::collection_slot(m, Types::HASH, None);
                            m.expressions.borrow_mut().set_heap_regions(&hash, crate::heap_regions::Regions::writable_hash(
                                Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL)));
                            m.state.runtime_hashes.insert(id, hash);
                            provisional.insert(id);
                            before.push(Action::Materialize { allocations: vec![crate::runtime_hashes::Allocation::Hash {
                                event, pairs: vec![], types: Types::HASH, frozen: false,
                            }] });
                        }
                        Input::ObjectIndex { id, rows } => {
                            if rows.0 as usize >= first_expression || !m.expressions.borrow().object_rows.contains_key(&rows) {
                                return Err("Hash index needs an object layout at loop entry".into());
                            }
                            if provisional.remove(&id) {
                                use crate::arrays::objects::live;
                                let hash = &m.state.runtime_hashes[&id];
                                let mut arena = m.expressions.borrow_mut();
                                live::bind(&mut arena, hash, live::Shape { rows, member: 0 });
                                arena.set_heap_regions(hash, crate::heap_regions::Regions::writable_hash(
                                    Types::INSTANCE.union(Types::NIL)));
                            } else {
                                before.push(crate::runtime_hashes::object_index(m, id, rows)?);
                            }
                        }
                        Input::RowTable { root, columns, rows } => {
                            use crate::{arrays::objects::live, heap_regions::Regions};
                            let hash = match root {
                                Table::Local(id) => &m.state.runtime_hashes[&id],
                                Table::Published(root) => &dictionaries[&root],
                            };
                            let mut arena = m.expressions.borrow_mut();
                            if arena.heap_regions(hash) != Some(&Regions::dictionary()) {
                                return Err("incompatible Hash row contracts".into());
                            }
                            if let Some(rows) = rows {
                                if rows.0 as usize >= first_expression || !arena.object_rows.contains_key(&rows) {
                                    return Err("Hash row needs an object layout at loop entry".into());
                                }
                                live::bind(&mut arena, hash, live::Shape { rows, member: 0 });
                            }
                            arena.set_heap_regions(hash, Regions::row_table(columns));
                        }
                        Input::PartitionedDictionary(root) => {
                            use crate::heap_regions::Regions;
                            let owner = &dictionaries[&root];
                            let mut arena = m.expressions.borrow_mut();
                            if arena.heap_regions(owner) != Some(&Regions::dictionary()) {
                                return Err("incompatible nested Hash write contracts".into());
                            }
                            arena.set_heap_regions(owner, Regions::partitioned_dictionary());
                        }
                        Input::FrozenInput(saved) => {
                            let mut allocations = vec![];
                            crate::projection_reads::collectors::published_array(m, saved, &mut allocations)?;
                            if allocations.is_empty() { return Err("frozen Array already bound at loop entry".into()); }
                            before.push(Action::Materialize { allocations });
                        }
                        Input::SymbolCell { id, record, path } => {
                            let allocations = crate::projection_reads::symbol_cells::prepare(m, id, record, &path)?;
                            if !allocations.is_empty() { before.push(Action::Materialize { allocations }); }
                        }
                        Input::Dictionary(_) => {}
                        Input::NestedHash(id) => {
                            if !crate::runtime_hashes::nested::candidate(m, &m.state, id) {
                                return Err("nested Hash changed before the call".into());
                            }
                            before.push(crate::runtime_hashes::nested::allocate(m, id)?);
                        }
                    }
                }
                state = m.state.clone();
                continue;
            }
            Err(Failure::NeedArrayPromotion(id, _)) if state.heap.contains_key(&id) => {
                m.state = state.clone();
                promote_array(m, id, &mut before)?;
                state = m.state.clone();
                continue;
            }
            Err(request @ (Failure::NeedHashBatch(_) | Failure::NeedHashPromotion(_, Some(_)))) => {
                let pending = match request {
                    Failure::NeedHashBatch(owners) => owners,
                    Failure::NeedHashPromotion(id, Some(contract)) => [(id, contract)].into(),
                    _ => unreachable!(),
                };
                m.state = state.clone();
                for (id, contract) in pending {
                    if let Some(hash) = collectors.get(&id) {
                        let mut arena = m.expressions.borrow_mut();
                        let old = arena.heap_regions(hash).ok_or("missing loop Hash contract")?;
                        crate::symbolic::join::check_growth(old, &contract)?;
                        arena.set_heap_regions(hash, *contract);
                    } else {
                        if !crate::runtime_hashes::empty_collector(&state, id)
                            || m.source_loop.as_ref().is_some_and(|parent| id < parent.first_local)
                        {
                            return Err(Failure::NeedHashPromotion(id, Some(contract)));
                        }
                        if let Some(request) = crate::projection_reads::collectors::request(m, &Value::Local(id), &contract) {
                            return Err(request);
                        }
                        before.push(crate::runtime_hashes::collector(m, id, *contract)?);
                        collectors.insert(id, m.state.runtime_hashes[&id].clone());
                    }
                }
                state = m.state.clone();
                continue;
            }
            Err(Failure::NeedHashPromotion(id, None)) if crate::runtime_hashes::nested::candidate(m, &state, id)
                && m.source_loop.as_ref().is_none_or(|parent| id >= parent.first_local) =>
            {
                m.state = state.clone();
                before.push(crate::runtime_hashes::nested::allocate(m, id)?);
                state = m.state.clone();
                continue;
            }
            Err(Failure::NeedHashPromotion(id, None)) if (crate::runtime_hashes::empty_collector(&state, id)
                || crate::runtime_hashes::callback_collector(&state, id)) && !state.frozen.contains(&id)
                && m.source_loop.as_ref().map(|s| s.first_local).or(m.suspended_loop).is_none_or(|first| id >= first) =>
            {
                m.state = state.clone();
                let changes = crate::host_each::Changes::empty_hash(id);
                before.extend(changes.prepare_collections(m)?);
                state = m.state.clone();
                continue;
            }
            other => other?,
        };
        let (mut result, mut incoming) = match outcome {
            Attempt::Complete(result, incoming) => (result, incoming),
            Attempt::ForgetEmptyTables => {
                m.iterator_hash_reads.forget_keys();
                m.state = state.clone();
                continue;
            }
            Attempt::ForgetEntryTags => {
                try_entry_tags = false;
                m.state = state.clone();
                continue;
            }
            Attempt::ForgetEntryText => {
                try_entry_text = false;
                m.state = state.clone();
                continue;
            }
            Attempt::FreezeInputs(values) => {
                m.state = state.clone();
                before.extend(crate::symbolic::join::bind_freeze_inputs(m, values)?);
                state = m.state.clone();
                continue;
            }
            Attempt::SavedStrings(mut ids) => {
                // Establish each initialized String identity once, ahead
                // of every possible first use, then recheck all backedges.
                m.state = state.clone();
                ids.sort_unstable();
                for id in ids {
                    let key = Value::Saved(id);
                    if m.state.aliases.contains_key(&key)
                        || m.materialize(&key)? == key
                    { return Err("loop cannot project saved String identity".into()); }
                }
                state = m.state.clone();
                continue;
            }
            Attempt::Discover(extra, mut changes, escapes) => {
                if !seeded {
                    m.recursive_methods.borrow_mut().loop_demands.observe(m, rid, header, &extra, &changes);
                }
                // Re-run with all newly observed locations at once, including
                // writes performed by a nested send through another alias.
                if initial.len() + extra.len() > 256 {
                    return Err("loop carries too many values".into());
                }
                m.state = state.clone();
                // A call can publish an existing String in any iteration.
                // Include the zero-trip path in this conservative may-escape
                // fact, and recheck the body before using its plan.
                for value in escapes {
                    m.expressions.borrow_mut().note_string_escape(&value);
                    m.state.escaped_bytes.insert(value);
                }
                // Each frozen String has one stable identity, even when
                // the loop takes zero trips. Bind all first reads together.
                for &id in &changes.frozen_strings {
                    let key = Value::Saved(id);
                    m.materialize(&key)?;
                    if !m.state.aliases.contains_key(&key) {
                        return Err("loop cannot bind a saved String at entry".into());
                    }
                }
                let mut proposed = std::mem::take(&mut changes.slots);
                crate::saved::Headers::require(m, extra.iter().filter_map(|location| proposed.get(location)))?;
                if changes.has_collections() {
                    new_trees.extend(changes.tree_ids());
                    before.extend(changes.prepare_collections(m)?);
                }
                let mut allocations = vec![];
                for location in extra {
                    let mut value = m.resolve(&location.read(&m.state)?);
                    let mut collection = None;
                    if let Some(field) = proposed.get_mut(&location).filter(|f| f.domain.collection.is_some()) {
                        field.prepare_initial(m, &location, &mut allocations)?;
                        value = field.initial.clone();
                        collection = field.domain.collection;
                    }
                    let mut domain = Operand::from_value(m, &value).ok_or("loop location domain")?;
                    domain.collection = collection;
                    if seeded {
                        // Start from a superset of this call's actual entry
                        // domain. Every backedge is still checked below.
                        m.recursive_methods.borrow().loop_demands.extend_integer(m, rid, header, &location, &mut domain);
                    }
                    types.push(domain);
                    initial.push(value);
                    fields.push(location);
                }
                if !allocations.is_empty() { before.push(Action::Materialize { allocations }); }
                state = m.state.clone();
                continue;
            }
        };
        types = assumed;
        header_fields = assumed_fields;
        for (next, prior) in incoming.iter_mut().zip(&types) { next.widen(*prior); }
        // A newly created collector has no older rows on entry. Its
        // first latch supplies the fields that the next iteration can
        // read. Once assumed, they must hold on *every* later backedge,
        // even when the register types themselves are already stable.
        let registers_stable = incoming == types;
        if !registers_stable {
            m.recursive_methods.borrow_mut().loop_demands.widening(m, rid, header, &slots, &fields, &types, &incoming);
        }
        let mut fields_stable = true;
        if !new_trees.is_empty() && (!registers_stable || !header_fields.is_empty()) {
            let (latch, _) = crate::arrays::objects::field_versions::loop_summary(
                &m.expressions.borrow(), &before, &result.iteration, result.exits.len(),
            );
            if header_fields.is_empty() {
                header_fields = latch;
            } else {
                let previous = header_fields.clone();
                header_fields.intersect(&latch);
                fields_stable = previous == header_fields;
            }
        }
        if registers_stable && fields_stable {
            let mut writes = false;
            let mut retags = false;
            let mut cells_changed = false;
            let mut stored_fields = false;
            let mut removes_elements = false;
            result.iteration.walk_nodes(&mut |node| {
                if let EachNode::Hash { action, .. } = node {
                    writes |= crate::string_replace::effect_may_write(action);
                    retags |= matches!(action.as_ref(), Action::ReplaceString { copy_encoding: true, .. }
                        | Action::RetagString { .. } | Action::NativeCall { .. });
                    removes_elements |= matches!(action.as_ref(), Action::PopArray { .. } | Action::ShiftArray { .. });
                    stored_fields |= matches!(action.as_ref(), Action::StoreField { .. } | Action::NativeCall { .. });
                    cells_changed |= matches!(action.as_ref(), Action::WriteBinding { .. } | Action::NativeCall { .. }
                        | Action::Write { .. } | Action::Delete { .. });
                }
            });
            if writes { crate::string_replace::invalidate_write(m, retags); }
            crate::string_mutability::forget_runtime_frozen(m);
            crate::runtime_hashes::forget_frozen_checks(m);
            if cells_changed { m.iterator_hash_reads.clear(); }
            // A removal through an alias changes both length and the
            // mapping from indices to elements, including on early exits.
            if removes_elements { m.array_facts.forget_elements(); }
            if stored_fields { m.array_facts.fields = Default::default(); }
            result.before = before;
            return Ok(Some(result));
        }
        m.state = state.clone();
        types = incoming;
    }
}

enum Attempt {
    ForgetEntryText,
    ForgetEntryTags,
    ForgetEmptyTables,
    SavedStrings(Vec<u64>),
    FreezeInputs(Vec<Value>),
    Discover(Vec<Location>, crate::host_each::Changes, Vec<Value>),
    Complete(EachStep, Vec<Operand>),
}

fn formal(arena: &mut expr::Expressions, event: u32, field: usize, domain: Operand,
    buffer: bool) -> Value
{
    // A write through another alias can change a shared header even if
    // every assignment to this variable has the same tag.
    let modes = (domain.types.contains(Types::BYTES) && (buffer || !arena.shared_string_retags))
        .then_some(domain.modes);
    let encoding = modes.and_then(Modes::singleton);
    let read = arena.fresh(Expr::HandlerValue {
        event, field: field as u8, non_ascii: None, joined_string: false, shared_heap_read: !buffer,
        encoding, modes, element: domain.collection.and_then(|r| r.values(Types::ARRAY)).map(|items| (items, None)),
    }, domain.types);
    if let Some(bounds) = domain.collection {
        arena.set_heap_regions(&read, crate::heap_regions::Regions::wide(bounds));
    } else if domain.array_items != Types(0) || domain.hash_items != Types(0) {
        let mut region = crate::heap_regions::Regions::shared(domain.array_items, domain.hash_items);
        region.whole.levels[0].hash_keys = domain.hash_keys.0;
        arena.set_heap_regions(&read, region);
    }
    if let Some(shape) = domain.shape {
        crate::arrays::objects::live::bind(arena, &read, shape);
    }
    if buffer { return arena.fresh_copy(read); }
    match domain.integer {
        Some((low, high)) => arena.apply(PureOp::BoundedInteger { low, high }, vec![read], domain.types),
        None => read,
    }
}

// A nil field may acquire an empty Hash on just one edge of a loop.
// Keep nil on the other edges. Only materialize an unobserved, fresh
// header at the transfer. The exit projection still checks all aliases.
fn empty_header(entry: &crate::state::State, state: &crate::state::State, value: &Value) -> Option<u64> {
    let Value::Local(id) = value else { return None };
    (*id >= entry.next_id && !state.frozen.contains(id)
        && !state.aliases.contains_key(value)
        && crate::runtime_hashes::empty_collector(state, *id)
        && state.heap[id].data.is_empty()).then_some(*id)
}

fn iteration(
    m: &mut Machine, contracts: Contracts, store_discovery: Option<RetryArm>, header: usize, latches: Rc<[usize]>,
    slots: &[usize], fixed: Rc<[(usize, Value)]>, types: &mut [Operand],
    initial: &[Value], home: &Value, ordinary: usize, fields: &[Location], patterns: &[(usize, usize)],
    header_fields: &mut crate::arrays::objects::field_versions::Versions, before: &[Action],
    try_entry_text: bool, try_entry_tags: bool, remaining: u64, visits: &mut u64,
) -> Result<Attempt, Failure> {
    let mut child = m.clone();
    child.effects.clear();
    child.counts = Default::default();
    // The queue limits this body's own expansion. All nested attempts,
    // including representation retries, also consume the enclosing budget.
    child.node_budget = remaining;
    child.nested_analysis_visits = 0;
    child.array_callback_depth = child.array_callback_depth.max(2);
    let frame = m.stack.last().unwrap();
    // Keeping a subsequent loop in this body's tail would duplicate its
    // work at every exit, or recursively re-enter an enclosing loop.
    // A caller-visible assignment (including the restore of a saved
    // receiver field) belongs to the continuation, not the repeated
    // body. This also applies to inline methods without a block.
    let tail = *latches.last().unwrap() + 1;
    // Construct a result tuple once at the exit, where the caller may
    // immediately destructure it. EachNode::Stop has only a scalar result.
    let needs_continuation = frame.record.instructions[tail..].iter()
        .any(|ins| matches!(ins.op, Opcode::SetIvar | Opcode::Array | Opcode::Array2));
    let resume = needs_continuation || !frame.record.children.is_empty() || frame.closure != Value::Nil
        || initial.is_empty() || !fields.is_empty() || ordinary != slots.len()
        || frame.flow.targets.iter().enumerate().skip(tail)
            .any(|(pc, target)| target.is_some_and(|to| to < pc));
    let inherited = m.source_loop.as_ref().and_then(|s| s.tree_learning.clone());
    let learning = (inherited.is_none() && store_discovery.is_some() && m.native_frame.is_none())
        .then(crate::arrays::objects::tree::Discovery::default);
    let tree_learning = inherited.or_else(|| learning.clone().map(|batch| (m.expressions.borrow().nodes.len(), batch)));
    child.source_loop = Some(Stop {
        frame: home.clone(), header, latches, wait: Rc::from([]), resume, slots: slots.to_vec(), fixed, boundary: m.stack.len() - 1,
        first_local: m.state.next_id, store_discovery, tree_learning, contracts,
    });
    child.iterator_return = None;
    let lexical = m.state.object(home)?.ivars.get("backref_owner").ok_or("loop lexical scope")?.clone();
    child.state = child.state.write(&lexical, "backref", crate::loop_backref::unknown())?;
    // A carried field may still be reachable from a different local.
    // Writes through either reference must use the shared header.
    for (location, value) in fields.iter().zip(&initial[slots.len()..]) {
        if !matches!(location, Location::Buffer(_)) {
            crate::runtime_hashes::mark_escape(&mut child, value);
        }
    }
    let outer_scope = m.expressions.borrow().scope;
    let (parameter, operands) = {
        let mut arena = m.expressions.borrow_mut();
        let event = arena.nodes.len() as u32;
        arena.scope = Some(ExprId(event));
        if types.is_empty() {
            // Reserve this loop's scope independently of its first operation.
            // No Wasm storage or transfer is needed for a cursor-only loop.
            arena.fresh(Expr::Parameter {
                encoding: None, valid: false, pair: None, private_pair: false,
            }, Types::NIL);
        }
        let operands: Vec<_> = types.iter().enumerate().map(|(field, domain)| {
            let buffer = field >= ordinary && (field < slots.len()
                || matches!(fields[field - slots.len()], Location::Buffer(_)));
            let read = formal(&mut arena, event, field, *domain, buffer);
            // No hash was borrowed at entry. On each edge below this
            // slot must retain its header, get nil, or get a fresh one.
            if field >= slots.len() && matches!(fields[field - slots.len()], Location::Ivar(..))
                && initial[field] == Value::Nil && domain.types.contains(Types::HASH)
                && domain.types.subset(Types::NIL.union(Types::HASH))
            {
                arena.set_heap_regions(&read, crate::heap_regions::Regions::writable_hash(domain.hash_items));
            }
            read
        }).collect();
        (ExprId(event), operands)
    };
    let frame = child.stack.last_mut().expect("loop frame");
    frame.pc = header;
    frame.visits.clear();
    let mut owned = operands[ordinary..slots.len()].to_vec();
    owned.extend(fields.iter().zip(&operands[slots.len()..])
        .filter_map(|(location, value)| matches!(location, Location::Buffer(_)).then_some(value.clone())));
    for (location, value) in fields.iter().zip(&operands[slots.len()..]) {
        location.write(&mut child.state, value.clone())?;
    }
    for (&slot, formal) in slots.iter().zip(&operands) {
        frame.registers[slot] = formal.clone();
    }
    for &(i, flags) in patterns {
        frame.registers[slots[i]] = Value::Record(PATTERN.into(),
            vec![operands[i].clone(), operands[flags].clone()].into());
    }
    // A header policy that permits retags is not itself a write. Keep
    // entry observations provisionally when no content edits are possible.
    // Validate the assumption against the entire body before using it.
    let check_writes = try_entry_tags && !child.expressions.borrow().shared_string_writes;
    if !check_writes && child.expressions.borrow().mutates_strings() {
        crate::string_replace::invalidate(&mut child);
    }
    // Runtime frozen? answers are observations, not loop-carried values.
    // A call may freeze an alias on a previous trip, including a trip
    // that raises. Start the loop and its state comparison without them.
    crate::string_mutability::forget_runtime_frozen(&mut child);
    crate::runtime_hashes::forget_frozen_checks(&mut child);
    let entry = child.state.clone();
    let immutable_facts = entry.assumptions.clone();
    // An encoding observation on a saved header is an induction
    // hypothesis. Check it at every latch after processing aliases and
    // nested calls. It never becomes a fact about the loop result.
    let mut tags = Vec::new();
    if try_entry_tags {
        let arena = m.expressions.borrow();
        for (test, truth) in m.state.assumptions.iter() {
            if crate::string_replace::header_test(&arena, test) && !entry.assumptions.contains_key(test) {
                tags.push((test, truth));
                child.state.assumptions.insert(test.clone(), truth.clone());
            }
        }
    }
    // A preheader fact may prove that the body never runs. It cannot
    // justify any later trip unless it also holds on the backedges.
    // Only try the one-shot proof, keeping the projected state general.
    if try_entry_text {
        for (key, bytes) in m.state.assumptions.iter() {
            if crate::request_environment::is_text_fact(key) {
                child.state.assumptions.insert(key.clone(), bytes.clone());
            }
        }
    }
    crate::string_scanner::forget_matches(&mut child);
    // Read mutable objects afresh in each iteration.
    let empty_tables = child.iterator_hash_reads.enter_iteration();
    child.forget_array_reads();
    child.array_facts.fields = header_fields.clone();
    child.array_facts.fields.inherit_invariant_tags(&m.expressions.borrow(), &m.array_facts.fields);
    child.flush()?;
    let mut frontier = Frontier::new(m, &child, &operands, types, header_fields, parameter, before);
    if let Some(split) = &frontier { child.source_loop.as_mut().unwrap().wait = split.stops(); }
    let result = crate::symbolic::analyze_loop(child, frontier.as_mut(), visits);
    let result = if let Some(batch) = learning { batch.finish(result) } else { result };
    let plan = result?;
    drop(frontier);
    m.expressions.borrow_mut().scope = outer_scope;
    if check_writes && crate::string_replace::outlined_nodes_may_write(
        &plan.nodes, &m.recursive_methods.borrow().functions,
    ) && plan.nodes.iter().any(|node| matches!(node,
        Node::Exit(exit) if matches!(&exit.completion, Completion::Return(Value::Record(tag, _))
            if tag.as_ref() == "while backedge")))
    {
        return Ok(Attempt::ForgetEntryTags);
    }
    if !tags.is_empty() && plan.nodes.iter().any(|node| matches!(node,
        Node::Exit(exit) if matches!(&exit.completion, Completion::Return(Value::Record(tag, _))
            if tag.as_ref() == "while backedge")
            && tags.iter().any(|(test, truth)| exit.state.assumptions.get(*test) != Some(*truth))))
    {
        return Ok(Attempt::ForgetEntryTags);
    }
    if try_entry_text && plan.nodes.iter().any(|node| matches!(node,
        Node::Exit(exit) if matches!(&exit.completion, Completion::Return(Value::Record(tag, _))
            if tag.as_ref() == "while backedge")))
    {
        return Ok(Attempt::ForgetEntryText);
    }
    let mut changes = crate::host_each::Changes::default();
    if empty_tables && !crate::symbolic::join::preserves_empty_tables(m, &plan, parameter.0 as usize) {
        return Ok(Attempt::ForgetEmptyTables);
    }
    let freeze = crate::symbolic::join::freeze_inputs(&plan, parameter.0 as usize);
    if !freeze.is_empty() { return Ok(Attempt::FreezeInputs(freeze)); }
    changes.observe(m, &entry, &plan, Some(parameter));
    let extra = changes.loop_locations(home.local()?).filter(|field| !fields.contains(field)).collect::<Vec<_>>();
    // Collect newly shared caller inputs at the same boundary as
    // collection writes and snapshot reads. A new allocation or a private
    // buffer version still needs the ordinary exit proof below.
    let mut escapes = crate::symbolic::join::Changes::escaping(&entry, &plan, parameter.0 as usize);
    escapes.retain(|value| {
        let Value::Dynamic { id, .. } = value else { return false };
        !fields.contains(&Location::Buffer(*id)) && !extra.contains(&Location::Buffer(*id))
            && !initial[ordinary..slots.len()].iter().any(|v| matches!(v, Value::Dynamic { id: old, .. } if old == id))
    });
    if !extra.is_empty() || changes.has_collections() || !changes.frozen_strings.is_empty() || !escapes.is_empty() {
        return Ok(Attempt::Discover(extra, changes, escapes.into_iter().collect()));
    }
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
            Node::IteratorHash { action, next } if replayable(m, &entry, &action)
                || matches!(action.as_ref(), Action::FreezeString { value, .. }
                    if private_copy(&m.expressions.borrow(), value, parameter)) =>
                EachNode::Hash { action, next },
            Node::ArrayEach { iteration, next, failures } =>
                EachNode::Loop { iteration, next, failures },
            Node::RegionExit(usize::MAX) => EachNode::Invalid,
            Node::Exit(exit) if exit.effects.is_empty() => {
                let mut state = exit.state.clone();
                state.assumptions = immutable_facts.clone();
                crate::loop_backref::restore_for_projection(&entry, &mut state, &mut Default::default())?;
                // A lazily restored lexical environment is a cache. Check
                // its saved slots before dropping the cache from the roots.
                crate::capture::discard_restored(&m.world, &entry, &mut state)?;
                let arena = m.expressions.borrow();
                let returned = match &exit.completion {
                    Completion::Return(Value::Record(tag, values)) if matches!(tag.as_ref(), "while backedge" | "while resume") =>
                        values.as_slice(),
                    Completion::Return(value) => std::slice::from_ref(value),
                    _ => &[],
                };
                let mut sources = crate::symbolic::join::dependencies(&arena, returned);
                // A carried field preserves its own identity, not every
                // intermediate value used to calculate it.
                for field in fields {
                    let value = field.read(&state)?;
                    if let Value::Dynamic { id, types } = state.resolve_alias(&value) {
                        if types.contains(Types::BYTES) { sources.insert(*id); }
                    }
                }
                state.escaped_bytes.retain(|value| {
                    let Value::Dynamic { id, .. } = value else { return true };
                    if entry.escaped_bytes.contains(value) { return true; }
                    if !sources.contains(id) && private_copy(&arena, value, parameter) { return false; }
                    // Formatting nil and booleans returns an immutable
                    // constant. No future mutation needs an escape fact.
                    if matches!(&arena.nodes[id.0 as usize], Expr::Apply { op: PureOp::ToString, args }
                        if expr::types(&args[0]).is_some_and(|ty| ty.subset(Types::NIL.union(Types::BOOL))))
                    { return false; }
                    // An inner callback may have a separate parameter or
                    // none at all. A new owned result whose expression is
                    // absent from every edge is private to this iteration.
                    // Keep borrowed values and pre-existing aliases.
                    if arena.scopes.get(id) != Some(&parameter) {
                        return sources.contains(id)
                            || !crate::return_region::private_string(&arena, value, parameter.0 as usize, &[], 0);
                    }
                    // A saved read has a local name, like a Hash slot. Its
                    // String is already shared through the row.
                    match &arena.nodes[id.0 as usize] {
                        Expr::HashLookup { .. } | Expr::HashReadSlot { .. } => false,
                        Expr::Apply { op: PureOp::ArrayAt, .. } if !sources.contains(id)
                            && (arena.shared_string(value, 64) || crate::heap_strings::collection_value(&arena, value)) => false,
                        // A join marks the original incoming aliases as
                        // escaped. The slot itself is local to this visit.
                        Expr::HandlerValue { joined_string: true, shared_heap_read: true, .. }
                            if !sources.contains(id) => false,
                        Expr::Snapshot { value: Value::Dynamic { id: read, .. }, .. }
                            if matches!(arena.nodes[read.0 as usize], Expr::LoadField { .. }) => false,
                        _ => sources.contains(id)
                            || !crate::return_region::private_string(&arena, value, parameter.0 as usize, &[], 0),
                    }
                });
                drop(arena);
                // Remove the unobservable frame before tracing roots; its
                // dead temporary registers must not keep loop allocations live.
                let frame_id = home.local()?;
                let mut baseline = entry.clone();
                baseline.heap.remove(&frame_id);
                state.heap.remove(&frame_id);
                // Project the rest of the graph unchanged. Account for each
                // lifted location explicitly on every backedge and exit.
                let mut field_values = Vec::with_capacity(fields.len());
                let mut headers = std::collections::BTreeMap::new();
                let mut allocations = Vec::new();
                for (location, domain) in fields.iter().zip(&types[slots.len()..]) {
                    let mut value = state.resolve_alias(&location.read(&state)?).clone();
                    let prior = location.read(&entry)?;
                    let lazy = matches!(location, Location::Ivar(..))
                        && expr::types(&prior).is_some_and(|t| t.subset(Types::NIL.union(Types::HASH)));
                    if domain.collection.is_some() {
                        let (pointer, _) = crate::symbolic::join::collection_operand(m, &state, &value)
                            .filter(|(header, _)| expr::types(header) == Some(domain.types))
                            .ok_or("loop field lost its shared collection reference")?;
                        if domain.types == Types::ARRAY {
                            crate::array_contents::publish(&mut m.expressions.borrow_mut(), &pointer);
                        }
                        value = pointer;
                    } else if let Some(id) = empty_header(&entry, &state, &value).filter(|_| lazy) {
                        value = headers.entry(id).or_insert_with(|| {
                            let (event, hash) = crate::runtime_hashes::collection_slot(m, Types::HASH, Some(Types::OPTIONAL_BYTES));
                            m.expressions.borrow_mut().set_heap_regions(&hash,
                                crate::heap_regions::Regions::writable_hash(Types::OPTIONAL_BYTES));
                            allocations.push(crate::runtime_hashes::Allocation::Hash {
                                event, pairs: vec![], types: Types::HASH, frozen: false,
                            });
                            hash
                        }).clone();
                    } else if lazy && matches!((&prior, &value),
                        (Value::Dynamic { id: a, .. }, Value::Dynamic { id: b, types }) if a == b
                            && types.subset(Types::NIL.union(Types::HASH))) {
                        // The existing header reaches this edge unchanged.
                    } else if matches!(location, Location::Buffer(_)) {
                        if expr::types(&value) != Some(Types::BYTES) {
                            return Err("loop replaces a private String with a non-String".into());
                        }
                        if state.escaped_bytes.iter().chain(&state.frozen_bytes)
                            .any(|other| state.resolve_alias(other) == &value)
                        {
                            return Err("loop exposes a private String version".into());
                        }
                    } else if !crate::runtime_hashes::type_with_symbol(&value).is_some_and(|t|
                        t.subset(Types::INT.union(Types::OPTIONAL_BYTES).union(Types::BOOL))
                        || t.union(domain.types).subset(Types::SYMBOL.union(Types::NIL))) {
                        // A callback may have borrowed the counter after
                        // this loop had already lifted it as an integer.
                        // Allocate the cell once on the owning preheader.
                        if let Location::Ivar(id, _) = location {
                            if entry.heap.get(id).is_some_and(|o| o.kind == "StringScanner")
                                && crate::request_environment::shared(&value).is_some()
                            {
                                return Err(Failure::NeedLoopInputs(vec![Input::Cursor(*id)]));
                            }
                        }
                        return Err(format!("loop location {location:?} needs a represented value ({value:?})").into());
                    } else if expr::types(&value).is_some_and(|ty| ty.contains(Types::BYTES)) {
                        // The slot carries the actual String reference. It must
                        // never alias a private buffer version across a latch.
                        if owned.iter().any(|private| state.resolve_alias(private) == &value) {
                            return Err("loop field exposes a private String version".into());
                        }
                    }
                    field_values.push(value);
                    location.write(&mut state, prior)?;
                }
                // Promoted row identities are private to this iteration. Forget
                // only their local names before finding roots. An independent
                // reference from a carried location will still keep them live.
                state.aliases.retain(|key, value| !matches!(key, Value::Local(id)
                    if *id >= entry.next_id && crate::runtime_hashes::snapshot::promoted_row(value)));
                crate::host_each::discard_terminal_scratch(m, &exit.completion, &baseline, &mut state)?;
                let mut projected = state.project(&[], &baseline, false);
                projected.next_id = baseline.next_id;
                projected.aliases.retain(|key, value| {
                    baseline.aliases.contains_key(key)
                        || if owned.contains(key) || matches!(key, Value::Dynamic { id, .. } if
                            !sources.contains(id) && {
                                let arena = m.expressions.borrow();
                                private_copy(&arena, key, parameter)
                                    || local_scalar_choice(&arena, parameter, key, value)
                                    || crate::array_edits::local_mapping(&arena, parameter, key, value)
                                    || crate::return_region::private_string(&arena, key, parameter.0 as usize, &[], 0)
                                    || arena.scopes.get(id) == Some(&parameter)
                                        && crate::string_mutability::freeze_snapshot(&arena, key, value)
                            })
                        {
                            false
                        } else { match (key, value) {
                            (Value::Dynamic { id: before, .. }, Value::Dynamic { id: after, .. }) => before != after,
                            (_, Value::Nil | Value::Bool(_)) => false,
                            _ => true,
                        } }
                });
                crate::symbolic::join::project_freezes(&baseline, &mut projected, &m.expressions.borrow(),
                    Some(parameter), Some(&sources));
                let transfer = crate::symbolic::join::Transition::new(&baseline, &projected);
                if !transfer.unchanged() {
                    let mut extra = Vec::new();
                    for (&id, object) in &projected.heap {
                        let Some(old) = baseline.heap.get(&id) else { continue };
                        if object.kind != "Instance" || Rc::ptr_eq(old, object) { continue; }
                        for (name, value) in &object.ivars {
                            if old.ivars.get(name) == Some(&Value::Nil)
                                && empty_header(&entry, &state, value).is_some() {
                                let field = Location::Ivar(id, name.clone());
                                if !fields.contains(&field) { extra.push(field); }
                            }
                        }
                    }
                    if !extra.is_empty() {
                        return Ok(Attempt::Discover(extra, Default::default(), vec![]));
                    }
                    let strings: Vec<_> = projected.aliases.keys().filter_map(|key| {
                        let Value::Saved(id) = key else { return None };
                        (!baseline.aliases.contains_key(key) && m.world.objects[id]["kind"] == "String")
                            .then_some(*id)
                    }).collect();
                    if !strings.is_empty() { return Ok(Attempt::SavedStrings(strings)); }
                    if projected.runtime_arrays != baseline.runtime_arrays {
                        if let Some(retry) = crate::arrays::objects::tree::Schema::promoted_input(
                            m, &baseline, &projected, parameter,
                        ) { return Err(retry); }
                    }
                    let changes = transfer.differences();
                    let heap = projected.heap.iter().filter(|(id, value)| baseline.heap.get(id) != Some(*value))
                        .take(4).map(|(id, value)| (*id, value.kind.as_str(), value.ivars.iter()
                            .filter(|(k,v)| baseline.heap.get(id).and_then(|o| o.ivars.get(*k)) != Some(*v))
                            .map(|(k, _)| k).collect::<Vec<_>>()))
                        .collect::<Vec<_>>();
                    let describe = |value: &Value| match value {
                        Value::Dynamic { id, .. } => format!("{:?}", m.expressions.borrow().nodes[id.0 as usize]),
                        _ => format!("{value:?}"),
                    };
                    let added_frozen = projected.frozen_bytes.iter().filter(|value| !baseline.frozen_bytes.contains(*value))
                        .take(4).map(describe).collect::<Vec<_>>();
                    let escaped = projected.escaped_bytes.iter().filter(|value| !baseline.escaped_bytes.contains(*value))
                        .take(4).map(describe).collect::<Vec<_>>();
                    let aliases = if projected.aliases != baseline.aliases {
                        let differences = |left: &crate::state::State, right: &crate::state::State|
                            left.aliases.iter().filter(|(k, v)| right.aliases.get(*k) != Some(*v))
                                .take(3).map(|(k, v)| format!("{} -> {}", describe(k), describe(v))).collect::<Vec<_>>();
                        format!("; changed aliases {:?}; previous {:?}", differences(&projected, &baseline), differences(&baseline, &projected))
                    } else { String::new() };
                    return Err(format!("Ruby loop changes caller state: {} (record {}, raise {}); heap {heap:?}; frozen {added_frozen:?}; escaped {escaped:?}{aliases}",
                        changes.join(", "), m.stack.last().unwrap().record.id, matches!(exit.completion, Completion::Raise(_))).into());
                }
                let transfer = match &exit.completion {
                    Completion::Return(Value::Record(tag, values)) if tag.as_ref() == "while backedge" => {
                        // Never split the identity of a mutable copy across
                        // loop parameters, including on later iterations.
                        if !owned.is_empty() && values[..ordinary].iter().any(|v|
                            expr::types(v).is_none_or(|ty| !ty.subset(Types::INT.union(Types::BOOL).union(Types::NIL))))
                        {
                            return Err("loop may retain an alias of a mutable string".into());
                        }
                        let mut values = values.iter().cloned().chain(field_values).collect::<Vec<_>>();
                        for &(i, flags) in patterns {
                            let mut edge = m.clone();
                            edge.state = exit.state.clone();
                            let pair = pattern_parts(&mut edge, &values[i])?
                                .ok_or("loop scanner argument is no longer a Regexp")?;
                            values[i] = pair.0;
                            values[flags] = pair.1;
                        }
                        for (i, (domain, value)) in widened.iter_mut().zip(&values).enumerate() {
                            let operand = Operand::from_value(m, value).ok_or_else(|| {
                                let location = slots.get(i).map_or_else(|| format!("location {}", i - slots.len()),
                                    |reg| format!("register {reg}"));
                                let reason = match value {
                                    Value::Dynamic { types, .. } if types.contains(Types::INT) => "unbounded integer",
                                    Value::Dynamic { types, .. } if types.contains(Types::INSTANCE) => "unknown instance layout",
                                    Value::Dynamic { .. } => "unknown collection origin",
                                    Value::Local(_) => exit.state.object(value).map_or("unknown local", |o| o.class.as_str()),
                                    Value::Record(tag, _) => tag.as_ref(),
                                    _ => "unsupported value",
                                };
                                format!("loop operand is not represented (record {}, {location}, {reason})",
                                    m.stack.last().unwrap().record.id)
                            })?;
                            if domain.shape.zip(operand.shape).is_some_and(|(a, b)| a != b) {
                                return Err("loop changes the shape of an instance reference".into());
                            }
                            if let Some(bounds) = &mut domain.collection {
                                let arena = m.expressions.borrow();
                                let next = arena.heap_regions(value).ok_or("missing loop field storage bounds")?;
                                *bounds = bounds.carried(next.whole);
                            }
                            domain.add(operand);
                        }
                        let advance = EachNode::Advance { append: None, cursor: None };
                        if values.is_empty() {
                            advance
                        } else {
                            let next = NodeId(tail_start + transfers.len() as u32);
                            transfers.push(advance);
                            EachNode::Hash { action: Rc::new(Action::HandlerValues {
                                event: parameter.0, values,
                            }), next }
                        }
                    }
                    // Plain scalars share the compact normal exit. Other
                    // returns need the same edge transfer as an exception
                    // or a write, even when no outer fields changed.
                    Completion::Return(value) if fields.is_empty() && expr::types(value)
                        .is_some_and(|types| types.subset(Types::NIL.union(Types::BOOL).union(Types::INT))) => {
                        normal = normal.union(expr::types(value).unwrap());
                        EachNode::Stop { index: 0, value: Some(value.clone()), append: None, cursor: None }
                    }
                    Completion::Raise(_) | Completion::Return(_) => {
                        let event = m.expressions.borrow().nodes.len() as u32;
                        let mut export = Export {
                            outer: m, state: &exit.state, prior: &baseline, event,
                            values: Vec::new(), outputs: std::collections::HashMap::new(),
                        };
                        let mut index = exits.len() + 1;
                        let writes = fields.iter().zip(field_values)
                            .map(|(location, value)| {
                                let returned = export.value(&value)?;
                                let returned = if matches!(location, Location::Buffer(_)) {
                                    let copy = export.outer.expressions.borrow_mut().fresh_copy(returned);
                                    export.outputs.insert(value, copy.clone());
                                    copy
                                } else { returned };
                                Ok((location.clone(), returned))
                            })
                            .collect::<Result<Vec<_>, Failure>>()?;
                        let next_exit = match &exit.completion {
                            Completion::Raise(error @ Value::Error { .. }) => EachExit::Raise(export.value(error)?, writes),
                            Completion::Raise(_) => return Err("loop exception has unknown class".into()),
                            Completion::Return(Value::Record(tag, fields)) if tag.as_ref() == "while resume" => {
                                let pc = fields[0].small()? as usize;
                                let mut registers = Vec::new();
                                for pair in fields[1..].chunks_exact(2) {
                                    let i = pair[0].small()? as usize;
                                    if pair[1] != export.outer.stack.last().unwrap().registers[i] {
                                        registers.push((i, export.value(&pair[1])?));
                                    }
                                }
                                EachExit::Resume { pc, registers, writes }
                            }
                            Completion::Return(value) => EachExit::Return {
                                home: home.clone(), value: export.value(value)?, writes,
                            },
                            _ => unreachable!(),
                        };
                        // Distinct break edges can resume at the very same
                        // bytecode state. Share the continuation, keeping the
                        // effects leading to each stop in the body.
                        if let Some(prior) = exits.iter().position(|other| matches!((&next_exit, other),
                            (EachExit::Resume { pc, registers, writes }, EachExit::Resume { pc: pc2, registers: r2, writes: w2 })
                                if pc == pc2 && registers == r2 && writes == w2))
                        {
                            index = prior + 1;
                        } else {
                            exits.push(next_exit);
                        }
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
                };
                if allocations.is_empty() { transfer } else {
                    let next = NodeId(tail_start + transfers.len() as u32);
                    transfers.push(transfer);
                    EachNode::Hash { action: Rc::new(Action::Materialize { allocations }), next }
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
        exits.insert(0, EachExit::Return { home: home.clone(), value: returned, writes: vec![] });
    }

    let array = Value::Record("while initial registers".into(), initial.to_vec().into());
    Ok(Attempt::Complete(EachStep { versions: None, before: vec![], iteration: ArrayEach {
        array, hash_input: false, shared_array_input: false, reverse: false, in_place: None,
        indexed: false, input_start: None, hash: None, collect: false, shared_output: false,
        parameter, root: plan.root.ok_or("loop body is empty")?, nodes,
    }, exits, receiver: Value::Nil, destination: 0, after: None }, widened))
}

// On a branch the narrowing of an optional Integer can be recorded
// as an alias to one arm. Neither operand has writable identity. Forget
// that local proof at the projection, never a preheader definition or a
// binding of a mutable object.
fn local_scalar_choice(arena: &expr::Expressions, first: ExprId, key: &Value, value: &Value) -> bool {
    let Value::Dynamic { id, types } = key else { return false };
    let scalar = Types::INT.union(Types::NIL).union(Types::BOOL);
    if id.0 < first.0 || *types == Types(0) || !types.subset(scalar) { return false; }
    matches!(&arena.nodes[id.0 as usize], Expr::Select { yes, no, .. }
        if (yes == value || no == value) && [yes, no].iter().all(|v|
            expr::types(v).is_some_and(|t| t != Types(0) && t.subset(scalar))))
}

// Scanner operations act on the live Wasm cursor. The projection check
// still verifies the Ruby fields and the source and cursor identities.
fn replayable(m: &Machine, entry: &crate::state::State, action: &Action) -> bool {
    let writable_hash = |hash: &Value| {
        entry.runtime_hashes.values().any(|v| v == hash)
            || crate::arrays::objects::tree::iterator_string_map(&m.expressions.borrow(), hash)
            || m.expressions.borrow().heap_regions(hash).is_some_and(|region|
                region.whole.writes(Types::HASH) != Types(0))
    };
    match action {
        Action::PushArray { array, .. } if crate::runtime_hashes::array_domain(m, array) == Types::INSTANCE => return true,
        // Ordered materialization produces a fresh object for each visit.
        // Exit projection below still checks every reference carried across
        // the backedge and any writes to pre-existing objects.
        Action::Materialize { allocations } if allocations.iter().all(|alloc|
            matches!(alloc, crate::runtime_hashes::Allocation::Array { .. }
                | crate::runtime_hashes::Allocation::Hash { types: Types::HASH, .. }
                | crate::runtime_hashes::Allocation::Instance { .. })) => return true,
        Action::Write { hash: Value::Dynamic { id, .. }, .. }
            if matches!(m.expressions.borrow().nodes[id.0 as usize], Expr::SavedHash(_)) => return true,
        Action::FreezeString { event: None, value } => return entry.escaped_bytes.contains(value),
        Action::StoreField { .. } | Action::ReplaceString { .. } | Action::ReadBinding { .. } => return true,
        // Retagging writes the same shared header as String#replace.
        // The loop invalidates string facts on exit for both operations.
        Action::RetagString { .. } => return m.expressions.borrow().shared_string_retags,
        // The binding owns a stable header. write_cell has already
        // checked the domain and marked the stored reference as escaped.
        // This edge must not introduce an untracked allocation.
        Action::WriteBinding { value, tag: None, allocations, .. } if allocations.is_empty()
            || matches!(allocations.as_slice(), [crate::runtime_hashes::Allocation::SplitArray { .. }]) =>
            return crate::runtime_hashes::type_with_symbol(value).is_some_and(|ty|
                ty.subset(Types::INT.union(Types::BOOL).union(Types::OPTIONAL_BYTES).union(Types::SYMBOL))
                || ty.subset(crate::heap_regions::COLLECTIONS) && crate::runtime_hashes::collection_origin(m, value)),
        // This call takes a row reference and has no hidden receiver
        // writeback. Its own projection has checked all receiver fields.
        Action::NativeCall { function, receiver: None, writes_receiver: false, args, allocations, .. } =>
            return (allocations.is_empty() && args.iter().any(|arg| expr::types(arg) == Some(Types::INSTANCE)))
                || m.recursive_methods.borrow().functions.get(*function)
                    .is_some_and(|f| f.projected_tree_inputs(args, allocations)),
        // The checked removal captures its result in an event before
        // changing the live header. Never replay the read on its own.
        Action::PopArray { .. } | Action::ShiftArray { .. }
        | Action::ClearArray { .. } | Action::ConcatArray { .. } => return true,
        Action::PushArray { array, allocations, .. } if allocations.is_empty() =>
            return entry.runtime_arrays.values().any(|v| v == array)
                || m.expressions.borrow().heap_regions(array).is_some_and(|region|
                    region.whole.writes(Types::ARRAY) != Types(0)),
        Action::Write { hash, allocations, .. } if crate::runtime_hashes::nested::table(m, hash) =>
            return matches!(allocations.as_slice(), [] | [crate::runtime_hashes::Allocation::Instance { .. }]),
        Action::Write { hash, allocations, .. } if crate::runtime_hashes::value_domain(&m.expressions.borrow(), hash)
            == Types::INSTANCE.union(Types::NIL) && writable_hash(hash) =>
            return allocations.iter().all(|v| matches!(v,
                crate::runtime_hashes::Allocation::Array { .. }
                | crate::runtime_hashes::Allocation::Hash { types: Types::HASH, .. }
                | crate::runtime_hashes::Allocation::Instance { .. })),
        Action::Write { hash, allocations, .. } if allocations.is_empty() || matches!(
            allocations.as_slice(), [crate::runtime_hashes::Allocation::Hash { types: Types::HASH, frozen: false, .. }]
                | [crate::runtime_hashes::Allocation::SplitArray { .. }]
        ) || matches!(allocations.as_slice(), [crate::runtime_hashes::Allocation::Array { frozen: false, .. }])
            && m.expressions.borrow().heap_regions(hash).is_some_and(|r| r.keyed_domain(Types::SYMBOL).is_some() || r.columns().is_some()) =>
            return writable_hash(hash),
        // Deletion reads the prior value and updates the same header in
        // program order, even if the previous iteration used another alias.
        Action::Delete { hash, .. } => return writable_hash(hash),
        _ => {}
    }
    matches!(action, Action::Scanner { .. } | Action::Read { .. } | Action::Snapshot { .. } | Action::ArrayAt { .. }
        | Action::LastArray { .. } | Action::Count { .. } | Action::HandlerValues { .. })
}

/// Reuse the loop exit protocol for an exception raised while handling
/// another exception in a callback. Preserve shared values within the cause.
pub(crate) fn export_cause(outer: &mut Machine, prior: &crate::state::State,
    state: &crate::state::State, cause: &Value, actions: &mut Vec<crate::runtime_hashes::Action>,
) -> Result<Value, Failure> {
    if *cause == Value::Nil || *cause == crate::control_context::active(&outer.stack) {
        return Ok(cause.clone());
    }
    let event = outer.expressions.borrow().nodes.len() as u32;
    let mut export = Export { outer, state, prior, event, values: vec![], outputs: Default::default() };
    let result = export.value(cause)?;
    if !export.values.is_empty() {
        actions.push(crate::runtime_hashes::Action::HandlerValues { event, values: export.values });
    }
    Ok(result)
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
                let modes = types.contains(Types::BYTES).then(||
                    crate::heap_strings::expression_modes(&arena, value, 32));
                let encoding = modes.and_then(Modes::singleton);
                let element = arena.element(value);
                let shape = crate::arrays::objects::live::shape(&arena, value);
                let regions = arena.heap_regions(value).cloned();
                let result = arena.fresh(Expr::HandlerValue {
                    event: self.event, field: self.values.len() as u8, non_ascii: None, joined_string: false,
                    shared_heap_read: regions.is_some(), encoding, modes, element,
                }, *types);
                if let Some(shape) = shape { crate::arrays::objects::live::bind(&mut arena, &result, shape); }
                if let Some(regions) = regions { arena.set_heap_regions(&result, regions); }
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
                // An exception raised by a nested iterator can carry a
                // name and arguments. Preserve its marker so that later
                // joins cannot discard the identity or its payload.
                let iterator_error = object.kind == "ExceptionIdentity" && object.site.len() == 1
                    && object.site.get(crate::exceptions::ITERATOR_FIELDS) == Some(&Value::Bool(true));
                // A plain Range has no separate cursor. Transfer its
                // endpoints and exclusion flag with the other exit values.
                let range = object.class == "Range" && object.kind == "Range"
                    && matches!(object.data.as_slice(), [_, _, Value::Bool(_)]);
                if !range && !matches!(object.kind.as_str(), "Array" | "ExceptionIdentity" | "Instance")
                    || !object.pairs.is_empty() || object.default != Value::Nil
                    || !object.site.is_empty() && !iterator_error
                {
                    return Err(format!("loop exit cannot export a local {} ({})", object.kind, object.class).into());
                }
                let data = object.data.iter().map(|item| self.field(item, depth + 1)).collect::<Result<Vec<_>, _>>()?;
                let ivars = object.ivars.iter().map(|(name, value)| {
                    Ok((name.clone(), self.field(value, depth + 1)?))
                }).collect::<Result<_, Failure>>()?;
                let (copy, state) = self.outer.state.allocate(&object.class, &object.kind, ivars, data);
                self.outer.state = if iterator_error {
                    state.update(&copy, |entry| entry.site = object.site.clone())?
                } else { state };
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
    fn a_private_buffer_can_lose_tag_precision_without_changing_type() {
        let mut input = Operand {
            types: Types::BYTES, modes: Modes::one(expr::Encoding::Utf8), integer: None,
            array_items: Types(0), hash_items: Types(0), hash_keys: Types(0), collection: None, shape: None,
        };
        let initial = input;
        input.add(initial);
        assert_eq!(input, initial);
        input.add(Operand { modes: Modes::one(expr::Encoding::Binary), ..initial });
        assert_eq!(input.modes.singleton(), None);
        input.add(initial);
        assert_eq!(input.modes.singleton(), None);
        assert_eq!(input.types, Types::BYTES);
    }

    #[test]
    fn optional_loop_values_carry_string_modes_into_captures() {
        use expr::Encoding;
        let mut arena = expr::Expressions::default();
        let mut domain = Operand {
            types: Types::NIL, modes: Modes::EMPTY, integer: None,
            array_items: Types(0), hash_items: Types(0), hash_keys: Types(0), collection: None, shape: None,
        };
        let text = move |mode| Operand { types: Types::BYTES, modes: Modes::one(mode), ..domain };
        domain.add(text(Encoding::Utf8));
        let capture = |arena: &mut expr::Expressions, domain| {
            let subject = formal(arena, 0, 0, domain, false);
            arena.fresh(Expr::MatchCapture {
                subject, spans: Value::Nil, indices: vec![1],
                allow_whole_negative: false, alphabet: None,
            }, Types::OPTIONAL_BYTES)
        };
        let first = capture(&mut arena, domain);
        assert_eq!(arena.encoding(&first), Some(Encoding::Utf8));
        domain.add(text(Encoding::Ascii));
        let next = capture(&mut arena, domain);
        assert_eq!(arena.encoding(&next), None);
        assert!(crate::heap_strings::expression_modes(&arena, &next, 8).only_text());
        domain.add(text(Encoding::Binary));
        let mixed = capture(&mut arena, domain);
        assert_eq!(crate::heap_strings::expression_modes(&arena, &mixed, 8), Modes::ALL);
        arena.shared_string_retags = true;
        let shared = capture(&mut arena, text(Encoding::Utf8));
        assert_eq!(arena.encoding(&shared), None);
    }

    #[test]
    fn join_every_latch_before_widening_both_integer_endpoints() {
        let range = |a, b| Operand {
            types: Types::INT, modes: Modes::default(), integer: Some((a, b)), array_items: Types(0), hash_items: Types(0), hash_keys: Types(0), collection: None, shape: None,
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
