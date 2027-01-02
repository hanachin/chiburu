//! Immutable decoded source transfers shared by analysis branches.
//!
//! Cached operations contain source constants and register/cell addresses only.
//! Reads, fresh String identities, alias resolution and handler normalization
//! still happen in source order. Calls and unknown branches return to the queue.
use crate::{
    branch_reuse::Branch, builtins::Failure, flow::{Flow, Instruction, Record},
    machine::Machine, opcode::Opcode::*, value::Value,
};
use std::{cell::RefCell, collections::HashMap, rc::Rc};

pub(crate) mod effects;
pub(crate) mod exits;
pub(crate) mod pipeline;
pub(crate) mod conditional_array;

pub(crate) type SharedCache = Rc<RefCell<Cache>>;

#[derive(Clone, Debug)]
enum Input {
    Register(usize), Receiver, Constant(Value), String(Rc<Vec<u8>>),
    Cell { depth: usize, slot: usize },
    Ivar(Rc<str>),
    Namespace { name: Rc<str>, qualified: bool },
}

#[derive(Clone, Debug)]
enum Operation { Nop, Write(usize, Input), Branch(Branch) }

#[derive(Debug)]
struct Program {
    source: Rc<Record>,
    operations: Vec<Option<Operation>>,
    projections: Vec<Option<Projection>>,
}

#[derive(Debug)]
struct Projection {
    end: usize,
    writes: Vec<(usize, Projected)>,
    literals: Vec<Rc<Vec<u8>>>,
    reads_self: bool,
    fields: Vec<Rc<str>>,
    branch: Option<Branch>,
}

#[derive(Clone, Debug)]
enum Projected {
    Input(Input),
    Literal(usize),
}

impl Projection {
    fn decode(operations: &[Option<Operation>], flow: &Flow, start: usize) -> Option<Self> {
        let mut writes: Vec<(usize, Projected)> = Vec::new();
        let mut literals = Vec::new();
        let mut fields = Vec::new();
        let mut end = start;
        for (pc, op) in operations.iter().enumerate().skip(start).take(16) {
            if flow.protection[pc] != flow.protection[start] { break; }
            if matches!(op, Some(Operation::Nop)) {
                end = pc + 1;
                continue;
            }
            let Some(Operation::Write(dst, input @ (Input::Register(_) | Input::Receiver | Input::Constant(_) | Input::Ivar(_) | Input::String(_)))) = op else { break };
            if let Input::Ivar(field) = input {
                if !fields.contains(field) { fields.push(field.clone()); }
            }
            let input = match input {
                Input::Register(src) => writes.iter().find(|(dst, _)| dst == src)
                    .map_or_else(|| Projected::Input(input.clone()), |(_, original)| original.clone()),
                Input::String(bytes) => {
                    let index = literals.len();
                    literals.push(bytes.clone());
                    Projected::Literal(index)
                }
                _ => Projected::Input(input.clone()),
            };
            if let Some((_, prev)) = writes.iter_mut().find(|(slot, _)| slot == dst) {
                *prev = input;
            } else {
                writes.push((*dst, input));
            }
            end = pc + 1;
        }
        let reads_self = writes.iter().any(|(_, input)| matches!(input, Projected::Input(Input::Receiver)));
        let branch = match operations.get(end) {
            Some(Some(Operation::Branch(branch))) if flow.protection[end] == flow.protection[start] => Some(branch.clone()),
            _ => None,
        };
        (end < operations.len() && (end - start >= 2 || end > start && branch.is_some()))
            .then_some(Self { end, writes, literals, reads_self, fields, branch })
    }
}

#[derive(Debug, Default)]
pub(crate) struct Cache {
    programs: HashMap<u64, Rc<Program>>,
    intervals: HashMap<(u64, usize), (usize, usize)>,
}

impl Cache {
    pub(crate) fn relink(&mut self, unchanged: impl Fn(&u64, &Rc<Record>) -> bool) -> usize {
        self.programs.retain(|id, program| unchanged(id, &program.source));
        self.intervals.clear();
        self.programs.len()
    }

    pub(crate) fn interval_report(&self) -> serde_json::Value {
        let uses: usize = self.intervals.values().map(|counts| counts.0).sum();
        let instructions: usize = self.intervals.values().map(|counts| counts.1).sum();
        serde_json::json!({ "sites": self.intervals.len(), "uses": uses, "source_instructions": instructions })
    }
}

impl Cache {
    fn get(&mut self, source: &Rc<Record>, flow: &Flow) -> Rc<Program> {
        if let Some(program) = self.programs.get(&source.id) {
            if Rc::ptr_eq(source, &program.source) { return program.clone(); }
        }
        let operations: Vec<_> = source.instructions.iter().enumerate()
            .map(|(pc, row)| decode(source, flow, pc, row)).collect();
        let projections = (0..operations.len()).map(|pc| Projection::decode(&operations, flow, pc)).collect();
        let program = Rc::new(Program { source: source.clone(), operations, projections });
        self.programs.insert(source.id, program.clone());
        program
    }
}

fn decode(source: &Record, flow: &Flow, pc: usize, row: &Instruction) -> Option<Operation> {
    if row.aot_jump_target.is_some() || row.core_fixed.is_some() || row.core_operation.is_some() { return None; }
    if row.op == Nop { return Some(Operation::Nop); }
    if let Some(branch) = Branch::decode(row, pc, flow, source.nregs) {
        return Some(Operation::Branch(branch));
    }
    let dst = usize::try_from(*row.args.first()?).ok().filter(|&reg| reg < source.nregs)?;
    let arg = |i| row.args.get(i).copied();
    let index = |i| usize::try_from(arg(i)?).ok();
    let value = match row.op {
        Move => Input::Register(index(1).filter(|&reg| reg < source.nregs)?),
        LoadSelf => Input::Receiver,
        GetUpvar => Input::Cell { depth: index(2)?, slot: index(1)? },
        GetIvar => Input::Ivar(source.symbols.get(index(1)?).filter(|field| field.starts_with('@'))?.as_str().into()),
        GetConstant | GetQualifiedConstant => Input::Namespace {
            name: source.symbols.get(index(1)?)?.as_str().into(),
            qualified: row.op == GetQualifiedConstant,
        },
        StringLiteral => Input::String(Rc::new(crate::value::unhex(source.pool.get(index(1)?)?["bytes"].as_str()?).ok()?)),
        LoadSymbol => Input::Constant(Value::Symbol(source.symbols.get(index(1)?)?.as_str().into())),
        Symbol => Input::Constant(Value::Symbol(String::from_utf8(crate::value::unhex(
            source.pool.get(index(1)?)?["bytes"].as_str()?).ok()?).ok()?.into())),
        LoadLiteral => {
            let p = source.pool.get(index(1)?)?;
            Input::Constant(if p["type"] == 5 { Value::Float(p["float_bits"].as_u64()?) }
                else { Value::Integer(p["integer"].to_string().parse().ok()?) })
        }
        LoadNil => {
            // In a super call this can be a sentinel for the inherited block.
            if source.instructions.get(pc + 1).is_some_and(|next| next.op == Super) { return None; }
            Input::Constant(Value::Nil)
        }
        LoadTrue => Input::Constant(Value::Bool(true)),
        LoadFalse => Input::Constant(Value::Bool(false)),
        LoadIM1 => Input::Constant(Value::int(-1)),
        LoadI0 | LoadI1 | LoadI2 | LoadI3 | LoadI4 | LoadI5 | LoadI6 | LoadI7 => Input::Constant(Value::int(match row.op {
            LoadI0 => 0, LoadI1 => 1, LoadI2 => 2, LoadI3 => 3, LoadI4 => 4, LoadI5 => 5, LoadI6 => 6, _ => 7,
        })),
        LoadI8 => Input::Constant(Value::int(arg(1)?)),
        LoadINeg => Input::Constant(Value::int(arg(1)?.checked_neg()?)),
        LoadI16 => Input::Constant(Value::int(if arg(1)? >= 32768 { arg(1)?.checked_sub(65536)? } else { arg(1)? })),
        LoadI32 => Input::Constant(Value::int((if arg(1)? >= 32768 { arg(1)?.checked_sub(65536)? } else { arg(1)? })
            .checked_mul(65536)?.checked_add(arg(2)?)?)),
        _ => return None,
    };
    Some(Operation::Write(dst, value))
}

pub(crate) fn string_literal(m: &Machine, bytes: &Rc<Vec<u8>>) -> Value {
    let value = Value::Bytes(bytes.clone());
    if m.fresh_strings { m.expressions.borrow_mut().fresh_copy(value) } else { value }
}

fn read(m: &Machine, input: &Input) -> Result<Value, Failure> {
    let a = m.stack.last().ok_or("empty activation stack")?;
    Ok(match input {
        Input::Register(slot) => a.registers[*slot].clone(),
        Input::Receiver => a.receiver.clone(),
        Input::Ivar(_) => unreachable!("instance reads require a validated parallel transfer"),
        Input::Namespace { .. } => unreachable!("constant reads require a captured namespace"),
        Input::Constant(value) => value.clone(),
        Input::String(bytes) => string_literal(m, bytes),
        Input::Cell { depth, slot } => {
            let Value::Block { frame, .. } = a.closure else { return Err("saved capture not migrated".into()); };
            crate::capture::read(&m.state, frame, *depth, *slot)?
        }
    })
}

/// Replay a decoded parallel assignment at an effect-free source span.
pub(crate) fn project(m: &mut Machine, stop: Option<usize>) -> Result<bool, Failure> {
    let Some(a) = m.stack.last() else { return Ok(false) };
    let pc = a.pc;
    if !m.source_transfers_enabled || !a.flow.valid || a.fresh_split.is_some()
        || !a.handled.is_empty() || !a.exception_contexts.is_empty()
        || stop.is_some_and(|cut| cut <= pc)
        || !a.record.instructions.get(pc..pc + 2).is_some_and(|rows| {
            let assignment = |op| crate::register_spans::pure(op) || matches!(op, GetIvar);
            assignment(&rows[0].op)
                && (assignment(&rows[1].op) || matches!(rows[1].op, Jump | JumpIf | JumpNot | JumpNil))
        })
    { return Ok(false); }
    let program = m.source_transfers.borrow_mut().get(&a.record, &a.flow);
    project_from(m, &program, stop)
}

fn project_from(m: &mut Machine, program: &Program, stop: Option<usize>) -> Result<bool, Failure> {
    let a = m.stack.last().ok_or("empty activation stack")?;
    let Some(projection) = program.projections.get(a.pc).and_then(Option::as_ref) else { return Ok(false) };
    if stop.is_some_and(|cut| cut < projection.end) || a.fresh_split.is_some()
        || !a.handled.is_empty() || !a.exception_contexts.is_empty()
        || (projection.reads_self || !projection.fields.is_empty()) && m.resolve(&a.receiver) != a.receiver
    { return Ok(false); }
    if !m.fresh_strings && !m.state.aliases.is_empty() && projection.literals.iter()
        .any(|bytes| m.state.aliases.contains_key(&Value::Bytes(bytes.clone()))) {
        return Ok(false);
    }
    let mut fields = Vec::new();
    if !projection.fields.is_empty() {
        if m.native_frame.is_some() || m.projection_capture.is_some() { return Ok(false); }
        // Check every source read, including those overwritten by a later assignment.
        for field in &projection.fields {
            let Some(value) = plain_field(m, &a.receiver, field) else { return Ok(false); };
            fields.push((field, value));
        }
    }
    m.begin_instruction()?;
    // Each source literal gets one evaluation, in source order. Register
    // copies share that evaluation, even when its original slot is overwritten.
    let literals = projection.literals.iter().map(|bytes| string_literal(m, bytes)).collect::<Vec<_>>();
    let updates = projection.writes.iter().map(|(slot, input)| {
        let value = match input {
            Projected::Input(Input::Ivar(field)) => fields.iter().find(|(name, _)| *name == field).expect("validated field").1.clone(),
            Projected::Input(source) => read(m, source)?,
            Projected::Literal(index) => literals[*index].clone(),
        };
        Ok((*slot, value))
    })
        .collect::<Result<Vec<_>, Failure>>()?;
    let a = m.stack.last_mut().unwrap();
    for (slot, value) in updates { a.registers[slot] = value; }
    a.pc = projection.end;
    if let Some(branch) = projection.branch.as_ref().filter(|_| stop != Some(projection.end)) {
        let destination = branch.destination(
            |slot| m.stack.last().unwrap().registers.get(slot).map(|value| m.resolve(value)), projection.end,
        );
        if let Some(destination) = destination {
            branch.observe(m, projection.end, destination);
            m.resolve_registers()?;
            m.prepare_instruction()?;
            m.stack.last_mut().unwrap().pc = destination;
        }
    }
    Ok(true)
}

/// Read a local Array's current elements through a sequence of AREFs and moves.
/// Stop before a shared read or any instruction that needs the ordinary queue.
pub(crate) fn project_array_reads(m: &mut Machine, stop: Option<usize>) -> Result<usize, Failure> {
    let Some(frame) = m.stack.last() else { return Ok(0) };
    let start = frame.pc;
    if !frame.record.instructions.get(start).is_some_and(|row| row.op == ArrayRef)
        || !m.source_transfers_enabled || !frame.flow.valid
        || frame.fresh_split.is_some() || !frame.handled.is_empty() || !frame.exception_contexts.is_empty()
        || !m.effects.is_empty() || m.handler_arrival.is_some()
    {
        return Ok(0);
    }
    let mut count = 0;
    while count < 8 {
        let frame = m.stack.last().unwrap();
        let pc = frame.pc;
        if stop.is_some_and(|cut| cut <= pc)
            || frame.flow.protection.get(pc) != frame.flow.protection.get(start)
        {
            break;
        }
        let Some((destination, value)) = array_read_or_move(m, frame, pc) else { break };
        if count == 0 {
            m.begin_instruction()?;
        } else {
            m.resolve_registers()?;
            m.prepare_instruction()?;
        }
        let frame = m.stack.last_mut().unwrap();
        frame.registers[destination] = value;
        frame.pc += 1;
        count += 1;
    }
    Ok(count)
}

fn array_read_or_move(m: &Machine, frame: &crate::machine::Activation, pc: usize) -> Option<(usize, Value)> {
    let row = frame.record.instructions.get(pc)?;
    if row.aot_jump_target.is_some() || row.core_fixed.is_some() || row.core_operation.is_some() { return None; }
    let [destination, source, args @ ..] = row.args.as_ref() else { return None };
    let destination = usize::try_from(*destination).ok().filter(|&slot| slot < frame.registers.len())?;
    let source = frame.registers.get(usize::try_from(*source).ok()?)?;
    match (&row.op, args) {
        (Move, []) if !frame.record.instructions.get(pc + 1).is_some_and(|next| next.op == GetConstant) =>
            Some((destination, m.resolve(source))),
        (ArrayRef, [index]) => {
            let array = m.resolve(source);
            let id = array.local().ok()?;
            if m.state.runtime_arrays.contains_key(&id) || m.state.escaped_arrays.contains(&id)
                || m.iterator_append_target == Some(id)
            { return None; }
            let object = m.state.object(&array).ok().filter(|object| object.kind == "Array")?;
            let index = usize::try_from(*index).ok()?;
            Some((destination, object.data.get(index).cloned().unwrap_or(Value::Nil)))
        }
        _ => None,
    }
}

/// Stop exactly at an outlined continuation and charge every original opcode.
pub(crate) fn run(m: &mut Machine, limit: usize, stop: Option<usize>) -> Result<usize, Failure> {
    execute(m, limit, stop, false)
}

#[derive(Clone, Copy)]
pub(crate) struct AdjacentLiterals {
    pub(crate) arrays: bool,
    pub(crate) hashes: bool,
}

impl AdjacentLiterals {
    pub(crate) fn permits(self, op: &crate::opcode::Opcode) -> bool {
        self.arrays && matches!(op, Array | Array2) || self.hashes && *op == Hash
    }
}

/// Construct adjacent collection literals, stopping before a cut, refinement, or key callback.
pub(crate) fn finish_collection_literals(
    m: &mut Machine, origin: (u64, usize), depth: usize, stop: Option<usize>, enabled: AdjacentLiterals,
) -> Result<(usize, usize), Failure> {
    finish_literals(m, origin, depth, stop, enabled, false)
}

pub(crate) fn finish_handler_hash(
    m: &mut Machine, origin: (u64, usize), depth: usize,
) -> Result<bool, Failure> {
    let stop = m.stack.last().map(|frame| frame.pc + 1);
    let (_, hashes) = finish_literals(m, origin, depth, stop, AdjacentLiterals { arrays: false, hashes: true }, true)?;
    Ok(hashes == 1)
}

fn finish_literals(
    m: &mut Machine, origin: (u64, usize), depth: usize, stop: Option<usize>,
    enabled: AdjacentLiterals, in_handler: bool,
) -> Result<(usize, usize), Failure> {
    let Some(frame) = m.stack.last() else { return Ok((0, 0)) };
    let start = frame.pc;
    let adjacent = if in_handler { crate::branch_reuse::adjacent_in_protection }
        else { crate::branch_reuse::adjacent };
    if !frame.record.instructions.get(start).is_some_and(|row| enabled.permits(&row.op))
        || adjacent(m, origin, depth, stop).is_none() {
        return Ok((0, 0));
    }
    let mut arrays = 0;
    let mut hashes = 0;
    while arrays + hashes < 8 {
        let frame = m.stack.last().unwrap();
        let pc = frame.pc;
        if stop.is_some_and(|cut| cut <= pc) || frame.flow.protection.get(pc) != frame.flow.protection.get(start) {
            break;
        }
        let Some(row) = frame.record.instructions.get(pc) else { break };
        if !enabled.permits(&row.op) || row.aot_jump_target.is_some()
            || row.core_fixed.is_some() || row.core_operation.is_some() { break; }
        let hash = row.op == Hash;
        let (destination, first, length) = match (&row.op, row.args.as_ref()) {
            (Array, &[destination, length]) => (destination, destination, length),
            (Array2, &[destination, first, length]) => (destination, first, length),
            (Hash, &[destination, pairs]) if (0..=crate::hash_keys::INLINE_CAPACITY as i64).contains(&pairs) =>
                (destination, destination, 2 * pairs),
            _ => break,
        };
        let (Ok(destination), Ok(first), Ok(length)) =
            (usize::try_from(destination), usize::try_from(first), usize::try_from(length)) else { break };
        if destination >= frame.registers.len() { break; }
        let Some(operands) = first.checked_add(length).and_then(|end| frame.registers.get(first..end)) else { break; };
        let data: Vec<_> = operands.iter().map(|value| m.resolve(value)).collect();
        let ready = if hash {
            data.iter().step_by(2).all(|key| !crate::hash_keys::special_key(key))
        } else {
            let arena = m.expressions.borrow();
            data.iter().all(|value| crate::decimal_integer::already_exact(&arena, value))
        };
        if !ready { break; }
        m.resolve_registers()?;
        m.prepare_instruction()?;
        let value = if hash {
            let mut data = data.into_iter();
            let pairs = std::iter::from_fn(|| data.next().zip(data.next())).collect();
            hashes += 1;
            crate::hash_keys::build_scalar_literal(m, pairs)?
        } else {
            arrays += 1;
            m.allocate_literal_array(data)
        };
        let frame = m.stack.last_mut().unwrap();
        frame.registers[destination] = value;
        frame.pc += 1;
    }
    Ok((arrays, hashes))
}

/// Bind the block for an immediately following yield without dispatching it.
pub(crate) fn finish_yield_block(
    m: &mut Machine, origin: (u64, usize), depth: usize, stop: Option<usize>,
) -> Result<bool, Failure> {
    let Some(frame) = m.stack.last() else { return Ok(false) };
    let pc = frame.pc;
    let Some([load, call]) = frame.record.instructions.get(pc..pc + 2) else { return Ok(false) };
    if load.op != BlockPush || call.op != BlockCall
        || load.core_fixed.is_some() || load.core_operation.is_some() || load.aot_jump_target.is_some()
    {
        return Ok(false);
    }
    let [target, spec] = load.args.as_ref() else { return Ok(false) };
    if call.args.first() != Some(target) || crate::branch_reuse::adjacent(m, origin, depth, stop).is_none()
    {
        return Ok(false);
    }
    let Some(target) = usize::try_from(*target).ok().filter(|&slot| slot < frame.registers.len())
        else { return Ok(false) };
    let Ok(block) = Machine::yield_block(&m.state, frame, *spec) else { return Ok(false) };
    if block == Value::Nil { return Ok(false); }

    m.resolve_registers()?;
    m.prepare_instruction()?;
    let frame = m.stack.last_mut().unwrap();
    frame.registers[target] = block;
    frame.pc += 1;
    Ok(true)
}

/// Match the exception just after its rescue class has been resolved.
pub(crate) fn finish_rescue_match(
    m: &mut Machine, origin: (u64, usize), depth: usize, stop: Option<usize>,
) -> Result<bool, Failure> {
    let Some(frame) = crate::branch_reuse::adjacent_in_protection(m, origin, depth, stop)
        else { return Ok(false) };
    let pc = frame.pc;
    let Some(row) = frame.record.instructions.get(pc) else { return Ok(false) };
    // A handler and its active exception are valid here. The queue has already
    // admitted this handler, and both instructions share its protection.
    if row.op != Rescue || row.core_fixed.is_some() || row.core_operation.is_some() || row.aot_jump_target.is_some()
    {
        return Ok(false);
    }
    let [error, target] = row.args.as_ref() else { return Ok(false) };
    let previous = &frame.record.instructions[origin.1];
    if !matches!(previous.op, GetConstant | GetQualifiedConstant)
        || previous.args.first() != Some(target)
    {
        return Ok(false);
    }
    let (Ok(error), Ok(target)) = (usize::try_from(*error), usize::try_from(*target))
        else { return Ok(false) };
    let (Some(error_value), Some(target_value)) = (frame.registers.get(error), frame.registers.get(target))
        else { return Ok(false) };
    let Ok(matches) = m.rescue_match(&m.resolve(error_value), &m.resolve(target_value))
        else { return Ok(false) };
    m.resolve_registers()?;
    m.prepare_instruction()?;
    m.resume_value(matches, target, pc + 1)?;
    Ok(true)
}

/// Capture the current activation for an adjacent block or lambda literal.
pub(crate) fn finish_closure_literal(
    m: &mut Machine, origin: (u64, usize), depth: usize, stop: Option<usize>,
) -> Result<bool, Failure> {
    let Some(frame) = m.stack.last() else { return Ok(false) };
    let Some(row) = frame.record.instructions.get(frame.pc) else { return Ok(false) };
    if !matches!(row.op, Block | Lambda) || row.aot_jump_target.is_some()
        || row.core_fixed.is_some() || row.core_operation.is_some()
        || crate::branch_reuse::adjacent(m, origin, depth, stop).is_none()
    {
        return Ok(false);
    }
    let [destination, child] = row.args.as_ref() else { return Ok(false) };
    let (Ok(destination), Ok(child)) = (usize::try_from(*destination), usize::try_from(*child))
        else { return Ok(false) };
    if destination >= frame.registers.len() { return Ok(false); }
    let Ok(closure) = frame.closure_literal(child, row.op == Lambda) else { return Ok(false) };

    m.resolve_registers()?;
    m.prepare_instruction()?;
    let frame = m.stack.last_mut().unwrap();
    frame.registers[destination] = closure;
    frame.pc += 1;
    Ok(true)
}

/// Run an integer opcode when the current operands and method lookup prove a native operation.
pub(crate) fn finish_integer_op(
    m: &mut Machine, origin: (u64, usize), depth: usize, stop: Option<usize>,
) -> Result<bool, Failure> {
    let Some(frame) = m.stack.last() else { return Ok(false) };
    let Some(row) = frame.record.instructions.get(frame.pc) else { return Ok(false) };
    let (selector, immediate) = match row.op {
        Less => ("<", None),
        LessEqual => ("<=", None),
        Greater => (">", None),
        GreaterEqual => (">=", None),
        AddImmediate => ("+", Some(1)),
        SubtractImmediate => ("-", Some(1)),
        AddImmediateLocal => ("+", Some(2)),
        SubtractImmediateLocal => ("-", Some(2)),
        _ => return Ok(false),
    };
    if row.aot_jump_target.is_some() || row.core_fixed.is_some() || row.core_operation.is_some()
        || m.native_frame.is_some() || m.projection_capture.is_some()
        || crate::branch_reuse::adjacent(m, origin, depth, stop).is_none()
    {
        return Ok(false);
    }
    let Some(destination) = row.args.first().and_then(|&slot| usize::try_from(slot).ok())
        else { return Ok(false) };
    let Some(left) = frame.registers.get(destination).map(|value| m.resolve(value)) else { return Ok(false) };
    let right = match immediate {
        Some(index) => row.args.get(index).map(|&value| Value::int(value)),
        None => frame.registers.get(destination + 1).map(|value| m.resolve(value)),
    };
    let (Value::Integer(_), Some(right @ Value::Integer(_))) = (&left, right) else { return Ok(false) };
    let next = frame.pc + 1;
    if !matches!(m.world.lookup("Integer", selector, false, true, false, None), Ok(None))
        || crate::dynamic::verify(m, "Integer", selector, false).is_err()
    {
        return Ok(false);
    }

    m.resolve_registers()?;
    m.prepare_instruction()?;
    // Match the ordinary operator send's register spill for surrounding closures.
    m.flush()?;
    let (result, state) = crate::builtins::send(&left, selector, &[right], &m.state)?;
    m.state = state;
    m.counts.calls += 1;
    m.resume_value(result, destination, next)?;
    Ok(true)
}

/// Apply a run of plain writes to the current object, including intervening register copies.
pub(crate) fn finish_instance_writes(
    m: &mut Machine, origin: (u64, usize), depth: usize, stop: Option<usize>,
) -> Result<usize, Failure> {
    finish_writes_to_instance(m, origin, depth, stop, false)
}

pub(crate) fn finish_protected_write(
    m: &mut Machine, origin: (u64, usize), depth: usize,
) -> Result<bool, Failure> {
    let stop = m.stack.last().map(|frame| frame.pc + 1);
    Ok(finish_writes_to_instance(m, origin, depth, stop, true)? == 1)
}

fn finish_writes_to_instance(
    m: &mut Machine, origin: (u64, usize), depth: usize, stop: Option<usize>, in_handler: bool,
) -> Result<usize, Failure> {
    let Some(frame) = m.stack.last() else { return Ok(0) };
    let start = frame.pc;
    let adjacent = if in_handler { crate::branch_reuse::adjacent_in_protection }
        else { crate::branch_reuse::adjacent };
    if !frame.record.instructions.get(start).is_some_and(|row| row.op == SetIvar)
        || m.native_frame.is_some() || m.projection_capture.is_some()
        || adjacent(m, origin, depth, stop).is_none()
    {
        return Ok(0);
    }
    let receiver = frame.receiver.clone();
    let Ok(id) = receiver.local() else { return Ok(0) };
    let Ok(object) = m.state.object_ref(&receiver).cloned() else { return Ok(0) };
    if m.state.frozen.contains(&id) || object.kind != "Instance" { return Ok(0); }
    let record = frame.record.clone();
    // Moves need only the registers. Keep the field order and update the heap once.
    let mut writes = Vec::new();
    let mut count = 0;
    while count < 8 {
        let frame = m.stack.last().unwrap();
        let pc = frame.pc;
        if stop.is_some_and(|cut| cut <= pc) || frame.flow.protection.get(pc) != frame.flow.protection.get(start)
            || frame.visits.count(pc) >= 512
        {
            break;
        }
        let Some(row) = record.instructions.get(pc) else { break };
        if row.aot_jump_target.is_some() || row.core_fixed.is_some() || row.core_operation.is_some() { break; }
        let [a, b] = row.args.as_ref() else { break };
        let (Ok(a), Ok(b)) = (usize::try_from(*a), usize::try_from(*b)) else { break };
        let Some(register) = frame.registers.get(a) else { break };
        let copy = match row.op {
            SetIvar => {
                let Some(field) = record.symbols.get(b).filter(|name| name.starts_with('@') && *name != "@__set_hash")
                    else { break };
                let value = m.resolve(register);
                // Grouped writes keep each slot in plain storage, even on an overwrite.
                if object.ivars.get(field).and_then(crate::request_environment::shared).is_some()
                    || crate::request_environment::shared(&value).is_some()
                {
                    break;
                }
                writes.push((field.as_str(), value));
                None
            }
            Move if record.instructions.get(pc + 1).is_some_and(|next| next.op == SetIvar) => {
                let Some(source) = frame.registers.get(b) else { break };
                Some(m.resolve(source))
            }
            _ => break,
        };
        m.resolve_registers()?;
        m.prepare_instruction()?;
        let frame = m.stack.last_mut().unwrap();
        if let Some(value) = copy { frame.registers[a] = value; }
        frame.pc += 1;
        count += 1;
    }
    if !writes.is_empty() {
        m.counts.heap_writes += writes.len() as u64;
        m.state = m.state.update_ivars(&receiver, writes)?;
    }
    Ok(count)
}

/// A compiled transfer can also start after a known branch or dynamic read.
pub(crate) fn analyze(m: &mut Machine, limit: usize, stop: Option<usize>) -> Result<usize, Failure> {
    execute(m, limit, stop, true)
}

pub(crate) fn literal_load(op: &crate::opcode::Opcode) -> bool {
    crate::register_spans::pure(op) && !matches!(op, Nop | Move | LoadSelf)
}

pub(crate) fn constant_load(op: &crate::opcode::Opcode) -> bool {
    matches!(op, GetConstant | GetQualifiedConstant)
}

#[derive(Clone, Copy, Default)]
pub(crate) struct AdjacentWrites {
    pub(crate) copies: bool,
    pub(crate) literals: bool,
    pub(crate) constants: bool,
    pub(crate) references: bool,
    pub(crate) copies_before_constants: bool,
}

impl AdjacentWrites {
    pub(crate) fn starts_at(self, op: &crate::opcode::Opcode) -> bool {
        self.copies && *op == Move || self.literals && literal_load(op)
            || self.constants && constant_load(op)
            || self.references && matches!(op, GetIvar | GetUpvar | LoadSelf)
    }
}

fn plain_field(m: &Machine, receiver: &Value, field: &str) -> Option<Value> {
    let binding = m.ivar_binding(receiver, field).ok()?;
    if crate::request_environment::shared(&binding).is_some() { return None; }
    let value = crate::instance_projection::slot_value(&binding);
    // Decimal fields can require refinement, as shared fields can require ordered loads.
    (!matches!(value, Value::Record(..)) && m.resolve(value) == *value).then(|| value.clone())
}

fn current_reference(m: &Machine, input: &Input) -> Option<Value> {
    if let Input::Ivar(field) = input {
        let receiver = &m.stack.last()?.receiver;
        if m.native_frame.is_some() || m.projection_capture.is_some() || m.resolve(receiver) != *receiver
            || crate::struct_values::class(m, receiver).ok()?.is_some()
        { return None; }
        crate::struct_values::check_capture_field(&m.world, receiver, field).ok()?;
        crate::ivar_reflection::check_set_storage(m, receiver, field).ok()?;
        return plain_field(m, receiver, field);
    }
    let value = read(m, input).ok()?;
    if crate::request_environment::shared(&value).is_some() { return None; }
    (m.resolve(&value) == value).then_some(value)
}

fn current_constant(m: &mut Machine, destination: usize, name: &str, qualified: bool) -> Option<Value> {
    let frame = m.stack.last()?;
    if !qualified && m.world.constant_call_setup(&frame.record, &frame.flow, frame.pc).is_some() {
        return None;
    }
    let owner = if qualified {
        let receiver = m.resolve(frame.registers.get(destination)?);
        Some(crate::namespaces::as_namespace(&receiver).ok()?.to_owned())
    } else {
        None
    };
    m.world.cached_initialized_constant(frame.record.id, name, owner.as_deref())
}

/// An additional guarded transfer uses the same decoded reads as adjacent writes.
pub(crate) fn followup_read(m: &mut Machine, constant: bool, before_rescue: bool) -> Option<(usize, Value)> {
    let frame = m.stack.last()?;
    let row = frame.record.instructions.get(frame.pc)?;
    let Operation::Write(destination, input) = decode(&frame.record, &frame.flow, frame.pc, row)? else {
        return None;
    };
    let value = if constant {
        // An immediately following RESCUE belongs to the rescue continuation.
        if frame.record.instructions.get(frame.pc + 1).is_some_and(|next| next.op == Rescue) != before_rescue {
            return None;
        }
        let Input::Namespace { name, qualified } = input else { return None };
        current_constant(m, destination, &name, qualified)?
    } else {
        current_reference(m, &input)?
    };
    Some((destination, value))
}

/// Carry decoded register writes forward after a successful adjacent instruction.
pub(crate) fn finish_writes(
    m: &mut Machine, origin: (u64, usize), depth: usize, stop: Option<usize>,
    enabled: AdjacentWrites,
) -> Result<(usize, usize, usize, usize), Failure> {
    let Some(frame) = crate::branch_reuse::adjacent(m, origin, depth, stop) else { return Ok((0, 0, 0, 0)) };
    let pc = frame.pc;
    if !frame.record.instructions.get(pc).is_some_and(|row| enabled.starts_at(&row.op)) {
        return Ok((0, 0, 0, 0));
    }
    let program = m.source_transfers.borrow_mut().get(&frame.record, &frame.flow);
    let stable_resolution = m.state.aliases.is_empty() && m.state.assumptions.is_empty()
        && m.shared_saved_collections.is_empty();
    let mut copied = 0;
    let mut loaded = 0;
    let mut resolved_constants = 0;
    let mut references = 0;
    while copied + loaded + resolved_constants + references < 8 {
        let frame = m.stack.last().unwrap();
        let cursor = frame.pc;
        if stop.is_some_and(|cut| cursor >= cut) || frame.flow.protection[cursor] != frame.flow.protection[pc] {
            break;
        }
        let Some(Some(Operation::Write(destination, input))) = program.operations.get(cursor) else { break; };
        // Leave operand setup for class tests and tuple projections to the queue.
        let Some(next) = frame.record.instructions.get(cursor + 1) else { break; };
        if matches!(input, Input::Register(_)) && (next.op == ArrayRef || next.op == GetConstant
            && (!enabled.copies_before_constants
                || m.world.constant_call_setup(&frame.record, &frame.flow, cursor).is_some()))
        { break; }
        let resolved = match input {
            Input::Register(_) if enabled.copies => None,
            Input::Constant(_) if enabled.literals => None,
            Input::String(_) if enabled.literals => None,
            Input::Receiver | Input::Cell { .. } | Input::Ivar(_) if enabled.references => {
                let Some(value) = current_reference(m, input) else { break; };
                Some(value)
            }
            Input::Namespace { name, qualified } if enabled.constants => {
                // The existing transfer may also evaluate the class test that follows.
                let Some(value) = current_constant(m, *destination, name, *qualified) else { break };
                Some(value)
            }
            _ => break,
        };
        if !stable_resolution || copied + loaded + resolved_constants + references == 0 { m.resolve_registers()?; }
        m.prepare_instruction()?;
        let value = match resolved {
            Some(value) => value,
            None => read(m, input)?,
        };
        let frame = m.stack.last_mut().unwrap();
        frame.registers[*destination] = value;
        frame.pc += 1;
        match input {
            Input::Register(_) => copied += 1,
            Input::Constant(_) | Input::String(_) => loaded += 1,
            Input::Namespace { .. } => resolved_constants += 1,
            Input::Receiver | Input::Cell { .. } | Input::Ivar(_) => references += 1,
        }
    }
    Ok((copied, loaded, resolved_constants, references))
}

fn execute(m: &mut Machine, limit: usize, stop: Option<usize>, project_inside: bool) -> Result<usize, Failure> {
    if !m.source_transfers_enabled || limit == 0 { return Ok(0); }
    let a = m.stack.last().ok_or("empty activation stack")?;
    if !a.flow.valid || Some(a.pc) == stop { return Ok(0); }
    let Some(row) = a.record.instructions.get(a.pc) else { return Ok(0); };
    if !crate::register_spans::pure(&row.op) && !matches!(row.op, GetUpvar | Jump | JumpIf | JumpNot | JumpNil) {
        return Ok(0);
    }
    let program = m.source_transfers.borrow_mut().get(&a.record, &a.flow);
    let protection = a.flow.protection.get(a.pc).cloned();
    let mut executed = 0;
    let stable_resolution = m.state.aliases.is_empty() && m.state.assumptions.is_empty();
    let mut dirty = None;
    while executed < limit {
        let a = m.stack.last().unwrap();
        let pc = a.pc;
        if Some(pc) == stop || a.flow.protection.get(pc) != protection.as_ref() { break; }
        if project_inside && executed > 0 && project_from(m, &program, stop)? {
            // Recheck the analysis boundaries at the end of the transfer.
            return Ok(executed + 1);
        }
        let a = m.stack.last().unwrap();
        let Some(operation) = program.operations.get(pc).and_then(Option::as_ref) else { break; };
        if matches!(operation, Operation::Write(_, Input::Ivar(_) | Input::Namespace { .. })) { break; }
        // Native lexical cells require an ordered read. They cannot be
        // copied into a Ruby register as plain capture values.
        if let Operation::Write(_, input @ Input::Cell { .. }) = operation {
            // Invalid coordinates still fail at the ordinary instruction,
            // after the visit and budget have been accounted for.
            if read(m, input).is_ok_and(|value| crate::request_environment::shared(&value).is_some()) { break; }
        }
        // An unknown branch leaves the machine untouched for the work queue.
        let destination = if let Operation::Branch(branch) = operation {
            let Some(destination) = branch.destination(|slot| a.registers.get(slot).map(|value| m.resolve(value)), pc) else { break; };
            if destination <= pc { break; }
            branch.observe(m, pc, destination);
            Some(destination)
        } else { None };
        if executed > 0 && stable_resolution {
            m.begin_transfer_instruction(dirty)?;
        } else {
            m.begin_instruction()?;
        }
        dirty = None;
        if let Operation::Write(dst, input) = operation {
            let value = read(m, input)?;
            m.stack.last_mut().unwrap().registers[*dst] = value;
            dirty = Some(*dst);
        }
        m.stack.last_mut().unwrap().pc = destination.unwrap_or(pc + 1);
        executed += 1;
        // A jump over the nearest cut can land at another pending cut.
        // Let the work queue recompute the boundary before the next opcode.
        if destination.is_some_and(|target| stop.is_some_and(|cut| pc < cut && cut < target)) {
            break;
        }
    }
    Ok(executed)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{flow::{Handler, Record}, machine::{Call, Step}, world::World, expr::Types, ids::ExprId};
    use serde_json::json;

    pub(super) fn machine(rows: &[(&str, Vec<i64>)]) -> Machine {
        let world = World::new(json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let mut m = Machine::new(world).unwrap();
        let mut rows = rows.to_vec();
        rows.push(("RETURN", vec![1]));
        let record = Record {
            id: 1, nregs: 8, nlocals: 8, ilen: rows.len() as u32,
            instructions: rows.into_iter().enumerate().map(|(pc,(op,args))| Instruction {
                pc: pc as u32, op: op.into(), args: args.into(), aot_jump_target: None,
                core_fixed: None, core_operation: None,
            }).collect(), catch_handlers: vec![], symbols: vec!["s".into()], children: vec![],
            pool: vec![json!({"type":0,"bytes":"c3a900"}), json!({"type":1,"integer":9223372036854775808u64}),
                       json!({"type":5,"float_bits":(-0.0f64).to_bits()})],
        };
        m.insert(record);
        enter(&mut m, Value::int(3));
        m
    }
    fn enter(m: &mut Machine, receiver: Value) {
        m.stack.clear();
        m.enter(Call { rid: 1, receiver, args: vec![], closure: Value::Nil, block: Value::Nil,
            entry: None, keywords: vec![], destination: 0 }).unwrap();
    }
    fn same(a: &Machine, b: &Machine) {
        assert_eq!(a.state, b.state);
        assert_eq!(a.effects, b.effects);
        assert_eq!(a.counts.instructions, b.counts.instructions);
        assert_eq!(a.counts.calls, b.counts.calls);
        assert_eq!(a.counts.heap_writes, b.counts.heap_writes);
        assert_eq!(a.stack.len(), b.stack.len());
        for (a,b) in a.stack.iter().zip(&b.stack) {
            assert_eq!(a.pc,b.pc); assert_eq!(a.registers,b.registers);
            assert_eq!(a.visits,b.visits); assert_eq!(a.handled,b.handled);
            assert_eq!(a.exception_contexts,b.exception_contexts);
            assert_eq!(a.fresh_split,b.fresh_split);
        }
        assert_eq!(serde_json::to_value(&*a.expressions.borrow()).unwrap(),
                   serde_json::to_value(&*b.expressions.borrow()).unwrap());
    }
    fn compare(m: &mut Machine, limit: usize, stop: Option<usize>) -> usize {
        let mut ordinary = m.clone();
        ordinary.expressions = Rc::new(RefCell::new(m.expressions.borrow().clone()));
        let before = m.counts.instructions;
        let result = run(m, limit, stop);
        let count = m.counts.instructions - before;
        let mut ordinary_error = None;
        for _ in 0..count {
            match ordinary.step() {
                Ok(Step::Continue) => (),
                Err(error) => { ordinary_error = Some(format!("{error:?}")); break; }
                result => panic!("unexpected transfer result {result:?}"),
            }
        }
        assert_eq!(result.as_ref().err().map(|error| format!("{error:?}")),ordinary_error);
        same(m,&ordinary);
        result.unwrap_or(0)
    }

    #[test]
    fn parallel_register_projection_reuses_old_sources_and_keeps_cuts() {
        let mut m = machine(&[("MOVE", vec![4, 1]), ("MOVE", vec![1, 2]),
            ("MOVE", vec![2, 4]), ("LOADI_3", vec![4]), ("MOVE", vec![5, 4])]);
        m.stack[0].registers[1] = Value::int(10);
        m.stack[0].registers[2] = Value::int(20);
        assert!(!project(&mut m, Some(2)).unwrap());
        let mut ordinary = m.clone();
        for _ in 0..5 { assert!(matches!(ordinary.step(), Ok(Step::Continue))); }
        assert!(project(&mut m, Some(5)).unwrap());
        assert_eq!(m.stack[0].pc, 5);
        assert_eq!(m.stack[0].registers, ordinary.stack[0].registers);
        assert_eq!(m.counts.instructions, 1);
    }

    #[test]
    fn known_branch_after_a_source_step_respects_a_pending_cut() {
        let rows = [("MOVE", vec![2, 1]), ("JMPIF", vec![2, 1]), ("SEND0", vec![1, 0]), ("SEND0", vec![1, 0])];
        for (input, target) in [(Value::Bool(true), 3), (Value::Bool(false), 2)] {
            let mut m = machine(&rows);
            m.stack[0].registers[1] = input;
            assert!(matches!(m.step().unwrap(), Step::Continue));
            assert!(crate::branch_reuse::finish(&mut m, (1, 0), 1, Some(1), true, false).unwrap().is_none());
            assert_eq!(m.stack[0].pc, 1);
            let mut ordinary = m.clone();
            assert!(matches!(ordinary.step().unwrap(), Step::Continue));
            assert_eq!(crate::branch_reuse::finish(&mut m, (1, 0), 1, None, true, false).unwrap(),
                Some(crate::branch_reuse::Continuation::Direct));
            assert_eq!(m.stack[0].pc, target);
            assert_eq!(m.stack[0].pc, ordinary.stack[0].pc);
            assert_eq!(m.stack[0].visits, ordinary.stack[0].visits);
        }

        let mut m = machine(&rows);
        m.stack[0].registers[1] = Value::Dynamic { id: ExprId(3), types: Types::BOOL };
        assert!(matches!(m.step().unwrap(), Step::Continue));
        assert!(crate::branch_reuse::finish(&mut m, (1, 0), 1, None, true, false).unwrap().is_none());
        assert_eq!(m.stack[0].pc, 1);
    }

    #[test]
    fn known_branch_can_resume_at_another_source_instruction() {
        use crate::branch_reuse::{finish, Continuation};
        let rows = [("MOVE", vec![2, 1]), ("JMPNIL", vec![2, 1]),
            ("LOADI_2", vec![3]), ("LOADI_3", vec![3])];
        for (input, target) in [(Value::Nil, 3), (Value::Bool(false), 2)] {
            let mut m = machine(&rows);
            m.stack[0].registers[1] = input;
            assert!(matches!(m.step().unwrap(), Step::Continue));

            let mut ordinary = m.clone();
            assert!(matches!(ordinary.step().unwrap(), Step::Continue));
            assert_eq!(finish(&mut m, (1, 0), 1, Some(target), true, false).unwrap(), None);
            assert_eq!(finish(&mut m, (1, 0), 1, None, false, false).unwrap(), None);
            assert_eq!(m.stack[0].pc, 1);
            assert_eq!(finish(&mut m, (1, 0), 1, None, true, false).unwrap(), Some(Continuation::General));
            assert_eq!(m.stack[0].pc, target);
            assert_eq!(m.stack[0].visits, ordinary.stack[0].visits);
            assert_eq!(m.stack[0].registers, ordinary.stack[0].registers);
            assert_eq!(m.state, ordinary.state);
        }
    }

    #[test]
    fn adjacent_forward_jump_resumes_at_the_same_destination_before_any_cut() {
        use crate::branch_reuse::{finish, Continuation};
        let mut jump = machine(&[("NOP", vec![]), ("JMP", vec![1]),
            ("LOADI_2", vec![3]), ("LOADI_3", vec![3])]);
        assert!(matches!(jump.step().unwrap(), Step::Continue));
        // Destination protection can change because its instruction is left to the queue.
        Rc::make_mut(&mut jump.stack[0].flow).protection[3].push(0);
        let mut ordinary = jump.clone();
        assert!(matches!(ordinary.step().unwrap(), Step::Continue));
        assert_eq!(ordinary.stack[0].pc, 3);
        assert_eq!(finish(&mut jump, (1, 0), 1, Some(2), true, true).unwrap(), None);
        assert_eq!(finish(&mut jump, (1, 0), 1, Some(3), true, true).unwrap(), None);
        assert_eq!(finish(&mut jump, (1, 0), 1, None, true, false).unwrap(), None);
        assert_eq!(finish(&mut jump, (1, 0), 1, None, true, true).unwrap(),
            Some(Continuation::ForwardJump));
        assert_eq!(jump.stack[0].pc, ordinary.stack[0].pc);
        assert_eq!(jump.stack[0].visits, ordinary.stack[0].visits);
    }

    #[test]
    fn destructuring_a_shared_result_retains_the_live_source_and_previous_elements() {
        let mut m = machine(&[("AREF", vec![4, 1, 0]), ("MOVE", vec![2, 4]),
            ("AREF", vec![4, 1, 1]), ("MOVE", vec![3, 4])]);
        let array = m.expressions.borrow_mut().fresh(
            crate::expr::Expr::HeapParameter { values: Types::BYTES }, Types::ARRAY,
        );
        // A native return writes the destination after restoring the caller.
        m.stack[0].registers[1] = array.clone();
        for index in 0..2 {
            let Step::IteratorHash(crate::runtime_hashes::Action::ArrayAt { array: source, .. }) =
                m.step().unwrap() else { panic!("expected an ordered Array read") };
            assert_eq!(source, array);
            assert_eq!(m.stack[0].registers[1], array);
            assert!(matches!(m.step().unwrap(), Step::Continue));
            assert_eq!(m.stack[0].registers[index + 2], m.stack[0].registers[4]);
        }
        assert!(matches!(m.stack[0].registers[2], Value::Dynamic { .. }));
        assert_ne!(m.stack[0].registers[2], m.stack[0].registers[3]);
    }

    #[test]
    fn local_array_reads_preserve_references_and_leave_shared_reads_to_the_queue() {
        let rows = [("AREF", vec![4, 1, 0]), ("MOVE", vec![2, 4]),
            ("AREF", vec![4, 1, 5]), ("MOVE", vec![3, 4]), ("RETNIL", vec![])];
        let mut m = machine(&rows);
        let (array, state) = m.state.allocate("Array", "Array", Default::default(), vec![Value::Nil]);
        let (item, state) = state.allocate("Array", "Array", Default::default(), Vec::new());
        m.state = state.replace_data(&array, vec![Value::Saved(7)]).unwrap();
        m.state.aliases.insert(Value::Saved(7), item.clone());
        m.stack[0].registers[1] = array.clone();

        let mut ordinary = m.clone();
        assert_eq!(project_array_reads(&mut m, Some(0)).unwrap(), 0);
        assert_eq!(project_array_reads(&mut m, Some(2)).unwrap(), 2);
        assert_eq!(m.stack[0].pc, 2);
        assert_eq!(m.stack[0].registers[2], item);
        assert_eq!(project_array_reads(&mut m, None).unwrap(), 2);
        for _ in 0..4 { assert!(matches!(ordinary.step().unwrap(), Step::Continue)); }
        assert_eq!(m.stack[0].pc, ordinary.stack[0].pc);
        assert_eq!(m.stack[0].visits, ordinary.stack[0].visits);
        assert_eq!(m.stack[0].registers, ordinary.stack[0].registers);
        assert_eq!(m.stack[0].registers[3], Value::Nil);
        assert_eq!(m.state, ordinary.state);

        let id = array.local().unwrap();
        m.stack[0].pc = 0;
        m.state.runtime_arrays.insert(id, Value::Dynamic { id: ExprId(0), types: Types::ARRAY });
        assert_eq!(project_array_reads(&mut m, None).unwrap(), 0);
        assert_eq!(m.stack[0].pc, 0);
    }

    #[test]
    fn adjacent_yield_uses_the_current_lexical_block_and_keeps_missing_block_errors() {
        let block = |rid, frame| Value::Block {
            rid, frame, receiver: Box::new(Value::Nil), incoming: Box::new(Value::Nil), strict: false, copy: None,
        };
        for spec in [0, 2049] {
            let mut m = machine(&[("NOP", vec![]), ("BLKPUSH", vec![3, spec]), ("BLKCALL", vec![3, 0])]);
            assert!(matches!(m.step().unwrap(), Step::Continue));
            let (outer, state) = m.state.allocate("Frame", "Frame", Default::default(), vec![Value::Nil; 3]);
            m.state = state;
            let id = outer.local().unwrap();
            m.stack[0].closure = block(2, id);
            assert!(!finish_yield_block(&mut m, (1, 0), 1, None).unwrap());
            assert!(matches!(m.clone().step(), Err(Failure::Ruby(Value::Error { class, .. })) if class.as_ref() == "LocalJumpError"));

            let value = block(3, id);
            if spec == 0 {
                m.stack[0].block = value.clone();
            } else {
                m.state = m.state.replace_data(&outer, vec![Value::Nil, Value::Nil, value.clone()]).unwrap();
            }
            let mut ordinary = m.clone();
            assert!(matches!(ordinary.step().unwrap(), Step::Continue));
            assert!(!finish_yield_block(&mut m, (1, 0), 1, Some(1)).unwrap());
            assert!(finish_yield_block(&mut m, (1, 0), 1, Some(2)).unwrap());
            assert_eq!(m.stack[0].pc, ordinary.stack[0].pc);
            assert_eq!(m.stack[0].visits, ordinary.stack[0].visits);
            assert_eq!(m.stack[0].registers, ordinary.stack[0].registers);
            assert_eq!(m.stack[0].registers[3], value);
        }
    }

    #[test]
    fn adjacent_rescue_uses_the_current_class_and_preserves_the_exception() {
        let argument = Value::error("ArgumentError");
        let type_error = Value::error("TypeError");
        let alternatives = crate::exception_union::Alternatives::errors(
            Value::int(1), vec![argument.clone(), type_error.clone()],
        );
        for (opcode, error, expected) in [
            ("GETCONST", argument.clone(), Some(true)),
            ("GETMCNST", type_error, Some(false)),
            ("GETCONST", alternatives, None),
        ] {
            let mut m = machine(&[(opcode, vec![3, 0]), ("RESCUE", vec![2, 3])]);
            for (id, name) in [(1, "ArgumentError"), (2, "TypeError")] {
                Rc::make_mut(&mut m.world.classes).insert(name.into(), json!({"id": id}));
            }
            // Resume immediately after evaluating the rescue class.
            m.stack[0].pc = 1;
            m.stack[0].registers[2] = error.clone();
            m.stack[0].registers[3] = Value::Class("ArgumentError".into());
            let mut ordinary = m.clone();
            assert!(matches!(ordinary.step().unwrap(), Step::Continue));
            assert!(!finish_rescue_match(&mut m, (1, 0), 1, Some(1)).unwrap());
            assert_eq!(m.stack[0].pc, 1);
            assert!(finish_rescue_match(&mut m, (1, 0), 1, Some(2)).unwrap());
            assert_eq!(m.stack[0].registers[2], error);
            assert_eq!(m.stack[0].registers[3].truth_known(), expected);
            ordinary.counts.instructions = m.counts.instructions;
            same(&m, &ordinary);
        }
    }

    #[test]
    fn adjacent_closure_literals_bind_each_activation_and_keep_lambda_arity() {
        for (opcode, strict) in [("BLOCK", false), ("LAMBDA", true)] {
            let mut m = machine(&[("NOP", vec![]), (opcode, vec![2, 0])]);
            let mut record = m.records[&1].as_ref().clone();
            record.children = vec![42];
            m.insert(record);
            let mut closures = Vec::new();
            for receiver in [Value::int(11), Value::int(22)] {
                enter(&mut m, receiver.clone());
                let incoming = Value::Symbol(format!("incoming-{}", receiver.small().unwrap()).into());
                m.stack[0].block = incoming.clone();
                let home = m.stack[0].frame.local().unwrap();
                assert!(matches!(m.step().unwrap(), Step::Continue));
                let mut ordinary = m.clone();
                assert!(matches!(ordinary.step().unwrap(), Step::Continue));
                assert!(!finish_closure_literal(&mut m, (1, 0), 1, Some(1)).unwrap());
                assert!(finish_closure_literal(&mut m, (1, 0), 1, Some(2)).unwrap());
                let closure = m.stack[0].registers[2].clone();
                assert_eq!(closure, Value::Block { rid: 42, receiver: Box::new(receiver), frame: home,
                    incoming: Box::new(incoming), strict, copy: None });
                ordinary.counts.instructions = m.counts.instructions;
                same(&m, &ordinary);
                closures.push(closure);
            }
            assert_ne!(closures[0], closures[1]);
        }
    }

    #[test]
    fn adjacent_integer_ops_keep_spilled_registers_and_respect_overrides_and_cuts() {
        let cases = [("LT", vec![2], "<", Value::Bool(true)),
            ("ADDILV", vec![2, 2, 5], "+", Value::int(12)),
            ("SUBI", vec![2, 1], "-", Value::int(6))];
        for (op, args, selector, expected) in cases {
            let mut m = machine(&[("NOP", vec![]), (op, args)]);
            Rc::make_mut(&mut m.world.classes).insert("Integer".into(), json!({"id": 1}));
            m.stack[0].registers[2] = Value::int(7);
            m.stack[0].registers[3] = Value::int(9);
            assert!(matches!(m.step().unwrap(), Step::Continue));

            let mut overridden = m.clone();
            let mut body = overridden.records[&1].as_ref().clone();
            body.id = 2;
            overridden.insert(body);
            Rc::make_mut(&mut overridden.world.snapshot)["methods"][format!("Integer#{selector}")] = json!(2);
            assert!(!finish_integer_op(&mut overridden, (1, 0), 1, None).unwrap());
            assert_eq!(overridden.stack[0].pc, 1);
            assert!(matches!(overridden.step().unwrap(), Step::Call(call) if call.rid == 2));

            let mut ordinary = m.clone();
            assert!(matches!(ordinary.step().unwrap(), Step::Continue));
            assert!(!finish_integer_op(&mut m, (1, 0), 1, Some(1)).unwrap());
            assert!(finish_integer_op(&mut m, (1, 0), 1, Some(2)).unwrap());
            assert_eq!(m.stack[0].registers[2], expected);
            assert_eq!(m.state.object(&m.stack[0].frame).unwrap().data[2], Value::int(7));
            ordinary.counts.instructions = m.counts.instructions;
            same(&m, &ordinary);
        }
    }

    #[test]
    fn adjacent_copies_keep_current_aliases_and_stop_at_a_cut() {
        let mut m = machine(&[("LOADNIL", vec![4]), ("MOVE", vec![2, 1]),
            ("MOVE", vec![3, 2]), ("MOVE", vec![1, 4])]);
        m.stack[0].registers[1] = Value::Saved(7);
        assert!(matches!(m.step().unwrap(), Step::Continue));
        m.state.aliases.insert(Value::Saved(7), Value::int(42));
        let mut ordinary = m.clone();
        for _ in 0..2 {
            assert!(matches!(ordinary.step().unwrap(), Step::Continue));
        }
        let settings = AdjacentWrites { copies: true, ..Default::default() };
        assert_eq!(finish_writes(&mut m, (1, 0), 1, Some(3), settings).unwrap(), (2, 0, 0, 0));
        assert_eq!(m.stack[0].pc, ordinary.stack[0].pc);
        assert_eq!(m.stack[0].registers, ordinary.stack[0].registers);
        assert_eq!(m.stack[0].visits, ordinary.stack[0].visits);
        assert_eq!(m.state, ordinary.state);
        assert_eq!(m.counts.instructions, 1);
        assert_eq!(m.stack[0].registers[3], Value::int(42));
    }

    #[test]
    fn adjacent_literals_keep_fresh_string_identity_and_respect_cuts() {
        let mut m = machine(&[("LOADNIL", vec![4]), ("STRING", vec![1, 0]),
            ("MOVE", vec![2, 1]), ("STRING", vec![1, 0]), ("LOADI_3", vec![3])]);
        m.fresh_strings = true;
        assert!(matches!(m.step().unwrap(), Step::Continue));
        let mut ordinary = m.clone();
        ordinary.expressions = Rc::new(RefCell::new(m.expressions.borrow().clone()));
        for _ in 0..3 {
            assert!(matches!(ordinary.step().unwrap(), Step::Continue));
        }
        let copies = AdjacentWrites { copies: true, ..Default::default() };
        let literals = AdjacentWrites { literals: true, ..copies };
        assert_eq!(finish_writes(&mut m, (1, 0), 1, Some(4), copies).unwrap(), (0, 0, 0, 0));
        assert_eq!(finish_writes(&mut m, (1, 0), 1, Some(4), literals).unwrap(), (1, 2, 0, 0));
        assert_eq!(m.stack[0].pc, 4);
        assert_ne!(m.stack[0].registers[1], m.stack[0].registers[2]);
        ordinary.counts.instructions = m.counts.instructions;
        same(&m, &ordinary);
    }

    #[test]
    fn adjacent_constants_keep_lexical_and_qualified_namespaces() {
        let mut m = machine(&[("LOADNIL", vec![4]), ("GETCONST", vec![2, 0]),
            ("GETMCNST", vec![1, 0]), ("GETMCNST", vec![3, 1])]);
        let mut record = m.records[&1].as_ref().clone();
        record.symbols = vec!["Choice".into(), "Secret".into()];
        m.insert(record);
        m.world = World::new(json!({
            "objects":[], "ireps":[], "methods":{},
            "classes":{
                "Object":{"id":1,"constants":{"Choice":3}},
                "LocalScope":{"id":2,"super":1,"constants":{"Choice":7,"Secret":11},
                              "private_constants":["Secret"]}
            },
            "irep_nesting":{"1":["Object"]}, "irep_owners":{"1":"Object"}
        })).unwrap();
        m.world.cache_analysis();
        enter(&mut m, Value::Nil);
        m.stack[0].registers[1] = Value::Class("LocalScope".into());
        m.stack[0].registers[3] = Value::Class("LocalScope".into());
        assert!(matches!(m.step().unwrap(), Step::Continue));

        let mut changed = m.clone();
        changed.world.request_constants_changed = true;
        let settings = AdjacentWrites { constants: true, ..Default::default() };
        assert_eq!(finish_writes(&mut changed, (1, 0), 1, None, settings).unwrap(), (0, 0, 0, 0));
        assert_eq!(changed.stack[0].pc, 1);

        let mut ordinary = m.clone();
        for _ in 0..2 {
            assert!(matches!(ordinary.step().unwrap(), Step::Continue));
        }
        assert_eq!(finish_writes(&mut m, (1, 0), 1, None, settings).unwrap(), (0, 0, 2, 0));
        assert_eq!(m.stack[0].pc, 3);
        assert_eq!(m.stack[0].registers[1], Value::int(7));
        assert_eq!(m.stack[0].registers[2], Value::int(3));
        ordinary.counts.instructions = m.counts.instructions;
        same(&m, &ordinary);
        assert!(format!("{:?}", m.step().unwrap_err()).contains("private qualified constant"));
    }

    #[test]
    fn adjacent_references_read_current_fields_and_lexical_cells() {
        let mut m = machine(&[("SETIV", vec![1, 0]), ("GETIV", vec![2, 0]),
            ("GETUPVAR", vec![3, 0, 0]), ("LOADSELF", vec![4])]);
        let mut record = m.records[&1].as_ref().clone();
        record.symbols[0] = "@value".into();
        m.insert(record);
        let (receiver, state) = m.state.allocate("C", "Instance", Default::default(), vec![]);
        let (frame, state) = state.allocate("Frame", "Frame", Default::default(), vec![Value::int(17)]);
        m.state = state;
        enter(&mut m, receiver.clone());
        m.stack[0].closure = Value::Block {
            rid: 1, receiver: Box::new(receiver.clone()), frame: frame.local().unwrap(),
            incoming: Box::new(Value::Nil), strict: false, copy: None,
        };
        m.stack[0].registers[1] = frame.clone();
        assert!(matches!(m.step().unwrap(), Step::Continue));
        m.state.capture_slots.insert((frame.local().unwrap(), 0), 99);
        m.state.capture_cells.insert(99, Value::int(42));
        let enabled = AdjacentWrites { references: true, ..Default::default() };

        let mut shared = m.clone();
        shared.state = shared.state.update(&receiver, |object| {
            object.ivars.insert("@value".into(), crate::request_environment::cell(
                Value::int(8), crate::expr::Encoding::Utf8.into(),
            ));
        }).unwrap();
        assert_eq!(finish_writes(&mut shared, (1, 0), 1, None, enabled).unwrap(), (0, 0, 0, 0));

        let mut ordinary = m.clone();
        for _ in 0..2 {
            assert!(matches!(ordinary.step().unwrap(), Step::Continue));
        }
        assert_eq!(finish_writes(&mut m, (1, 0), 1, Some(3), enabled).unwrap(), (0, 0, 0, 2));
        assert_eq!(m.stack[0].registers[2], frame);
        assert_eq!(m.stack[0].registers[3], Value::int(42));
        ordinary.counts.instructions = m.counts.instructions;
        same(&m, &ordinary);
    }

    #[test]
    fn adjacent_instance_writes_keep_order_and_respect_frozen_and_shared_storage() {
        let rows = [("NOP", vec![]), ("SETIV", vec![2, 0]), ("MOVE", vec![2, 3]),
            ("SETIV", vec![2, 0]), ("SETIV", vec![2, 1])];
        let mut m = machine(&rows);
        let mut record = m.records[&1].as_ref().clone();
        record.symbols = vec!["@first".into(), "@second".into()];
        m.insert(record);
        let (receiver, state) = m.state.allocate("C", "Instance", Default::default(), vec![]);
        let (item, state) = state.allocate("Array", "Array", Default::default(), vec![]);
        m.state = state;
        enter(&mut m, receiver.clone());
        m.stack[0].registers[2] = Value::int(11);
        m.stack[0].registers[3] = Value::Saved(77);
        m.state.aliases.insert(Value::Saved(77), item.clone());
        assert!(matches!(m.step().unwrap(), Step::Continue));

        let mut frozen = m.clone();
        frozen.state.frozen.insert(receiver.local().unwrap());
        assert_eq!(finish_instance_writes(&mut frozen, (1, 0), 1, None).unwrap(), 0);
        assert!(matches!(frozen.step(), Err(Failure::Ruby(Value::Error { class, .. })) if class.as_ref() == "FrozenError"));

        let mut shared = m.clone();
        let cell = crate::request_environment::cell(Value::int(8), crate::expr::Encoding::Utf8.into());
        shared.state = shared.state.write(&receiver, "@second", cell.clone()).unwrap();
        assert_eq!(finish_instance_writes(&mut shared, (1, 0), 1, None).unwrap(), 3);
        assert_eq!(shared.stack[0].pc, 4);
        assert_eq!(shared.state.object(&receiver).unwrap().ivars["@second"], cell);

        let mut ordinary = m.clone();
        for _ in 0..4 { assert!(matches!(ordinary.step().unwrap(), Step::Continue)); }
        assert_eq!(finish_instance_writes(&mut m, (1, 0), 1, Some(3)).unwrap(), 2);
        assert_eq!(m.state.object(&receiver).unwrap().ivars["@first"], Value::int(11));
        assert_eq!(finish_instance_writes(&mut m, (1, 2), 1, None).unwrap(), 2);
        assert_eq!(m.state.object(&receiver).unwrap().ivars["@first"], item);
        assert_eq!(m.state.object(&receiver).unwrap().ivars["@second"], item);
        ordinary.counts.instructions = m.counts.instructions;
        same(&m, &ordinary);
    }

    #[test]
    fn adjacent_array_literals_keep_identity_and_stop_before_refinement_or_a_cut() {
        let enabled = AdjacentLiterals { arrays: true, hashes: false };
        let rows = [("NOP", vec![]), ("ARRAY", vec![2, 0]),
            ("ARRAY2", vec![3, 2, 0]), ("ARRAY", vec![2, 2])];
        let mut m = machine(&rows);
        assert!(matches!(m.step().unwrap(), Step::Continue));
        let mut ordinary = m.clone();
        for _ in 0..3 { assert!(matches!(ordinary.step().unwrap(), Step::Continue)); }
        assert_eq!(finish_collection_literals(&mut m, (1, 0), 1, Some(1), enabled).unwrap(), (0, 0));
        assert_eq!(finish_collection_literals(&mut m, (1, 0), 1, Some(2), enabled).unwrap(), (1, 0));
        let first = m.stack[0].registers[2].clone();
        assert_eq!(finish_collection_literals(&mut m, (1, 1), 1, None, enabled).unwrap(), (2, 0));
        let second = m.stack[0].registers[3].clone();
        assert_ne!(first, second);
        assert_eq!(m.state.object(&m.stack[0].registers[2]).unwrap().data, [first, second]);
        ordinary.counts.instructions = m.counts.instructions;
        same(&m, &ordinary);

        let mut checked = machine(&[("NOP", vec![]), ("ARRAY", vec![2, 1])]);
        assert!(matches!(checked.step().unwrap(), Step::Continue));
        let parsed = checked.expressions.borrow_mut().intern(crate::expr::Expr::Apply {
            op: crate::expr::PureOp::IntegerParse, args: vec![Value::text("9223372036854775807")],
        }, Types::INT);
        checked.stack[0].registers[2] = parsed;
        let original = checked.clone();
        assert_eq!(finish_collection_literals(&mut checked, (1, 0), 1, None, enabled).unwrap(), (0, 0));
        same(&checked, &original);
    }

    #[test]
    fn adjacent_hash_literals_keep_string_key_storage_and_leave_special_keys_to_dispatch() {
        let enabled = AdjacentLiterals { arrays: true, hashes: true };
        let rows = [("NOP", vec![]), ("HASH", vec![1, 2]), ("ARRAY2", vec![5, 1, 1]), ("HASH", vec![6, 0])];
        let mut m = machine(&rows);
        let key = Value::text("duplicate");
        m.stack[0].registers[1..5].clone_from_slice(&[key.clone(), Value::int(11), key.clone(), Value::int(22)]);
        assert!(matches!(m.step().unwrap(), Step::Continue));

        let mut special = m.clone();
        let (object, state) = special.state.allocate("Object", "Instance", Default::default(), vec![]);
        special.state = state;
        special.stack[0].registers[1] = object;
        let before = special.clone();
        assert_eq!(finish_collection_literals(&mut special, (1, 0), 1, None, enabled).unwrap(), (0, 0));
        same(&special, &before);

        let mut ordinary = m.clone();
        ordinary.expressions = Rc::new(RefCell::new(m.expressions.borrow().clone()));
        for _ in 0..3 { assert!(matches!(ordinary.step().unwrap(), Step::Continue)); }
        assert_eq!(finish_collection_literals(&mut m, (1, 0), 1, Some(2), enabled).unwrap(), (0, 1));
        let hash = m.stack[0].registers[1].clone();
        let pairs = &m.state.object(&hash).unwrap().pairs;
        assert_eq!(pairs.len(), 1);
        let (stored, value) = &pairs[0];
        assert_ne!(*stored, key);
        assert!(m.state.frozen_bytes.contains(stored));
        assert_eq!(*value, Value::int(22));
        assert_eq!(finish_collection_literals(&mut m, (1, 1), 1, None, enabled).unwrap(), (1, 1));
        assert_eq!(m.state.object(&m.stack[0].registers[5]).unwrap().data, [hash]);
        ordinary.counts.instructions = m.counts.instructions;
        same(&m, &ordinary);
    }

    #[test]
    fn projected_literals_keep_allocation_order_and_identity_across_reentry() {
        let rows = [("STRING", vec![1,0]), ("MOVE", vec![2,1]), ("STRING", vec![1,0]),
            ("MOVE", vec![3,1]), ("STRING", vec![4,0]), ("LOADNIL", vec![4])];
        for fresh in [false, true] {
            let (mut m, mut ordinary) = (machine(&rows), machine(&rows));
            m.fresh_strings = fresh;
            ordinary.fresh_strings = fresh;
            let mut previous = None;
            for _ in 0..2 {
                enter(&mut m, Value::Nil);
                enter(&mut ordinary, Value::Nil);
                assert!(!project(&mut m, Some(3)).unwrap());
                assert!(project(&mut m, None).unwrap());
                for _ in &rows { assert!(matches!(ordinary.step(), Ok(Step::Continue))); }
                assert_eq!(m.stack[0].registers, ordinary.stack[0].registers);
                assert_eq!(m.stack[0].pc, ordinary.stack[0].pc);
                assert_eq!(serde_json::to_value(&*m.expressions.borrow()).unwrap(),
                           serde_json::to_value(&*ordinary.expressions.borrow()).unwrap());
                let registers = &m.stack[0].registers;
                assert_eq!(registers[1], registers[3]);
                assert_eq!(registers[1] != registers[2], fresh);
                if let Some(value) = previous { assert_eq!(registers[1] != value, fresh); }
                previous = Some(registers[1].clone());
            }
        }
        let mut m = machine(&rows);
        m.state.aliases.insert(Value::Bytes(Rc::new(vec![0xc3,0xa9,0])), Value::text("changed"));
        assert!(!project(&mut m, None).unwrap());
    }

    #[test]
    fn parallel_projection_reads_an_ordinary_instance_field_and_keeps_cuts() {
        let mut m = machine(&[("GETIV", vec![2, 0]), ("MOVE", vec![1, 2]),
            ("LOADI_3", vec![2])]);
        let mut record = m.records[&1].as_ref().clone();
        record.symbols[0] = "@value".into();
        m.insert(record);
        let (receiver, state) = m.state.allocate("C", "Instance", Default::default(), vec![]);
        m.state = state.update(&receiver, |object| {
            object.ivars.insert("@value".into(), Value::int(42));
        }).unwrap();
        enter(&mut m, receiver.clone());

        assert!(!project(&mut m, Some(1)).unwrap());
        let mut ordinary = m.clone();
        for _ in 0..3 { assert!(matches!(ordinary.step(), Ok(Step::Continue))); }
        assert!(project(&mut m, None).unwrap());
        assert_eq!(m.stack[0].pc, 3);
        assert_eq!(m.stack[0].registers, ordinary.stack[0].registers);
        assert_eq!(m.state, ordinary.state);
        assert_eq!(m.counts.instructions, 1);

        m.state = m.state.update(&receiver, |object| {
            object.ivars.insert("@value".into(),
                crate::ivar_decimal::cell(Value::Nil, Value::text("9223372036854775808")));
        }).unwrap();
        enter(&mut m, receiver);
        assert!(!project(&mut m, None).unwrap());
        assert_eq!(m.stack[0].pc, 0);
    }

    #[test]
    fn analysis_reuses_a_projection_at_a_known_branch_target() {
        let mut m = machine(&[("JMP", vec![1]), ("LOADNIL", vec![1]), ("LOADSELF", vec![1]),
            ("MOVE", vec![2, 1]), ("NOP", vec![])]);
        let mut cut = m.clone();
        assert_eq!(analyze(&mut cut, 32, Some(3)).unwrap(), 2);
        assert_eq!(cut.stack[0].pc, 3);
        assert_eq!(cut.stack[0].registers[2], Value::Nil);

        let mut ordinary = m.clone();
        assert_eq!(run(&mut ordinary, 32, None).unwrap(), 4);
        assert_eq!(analyze(&mut m, 32, None).unwrap(), 2);
        assert_eq!(m.stack[0].pc, ordinary.stack[0].pc);
        assert_eq!(m.stack[0].registers, ordinary.stack[0].registers);

        enter(&mut m, Value::Saved(1));
        m.state.aliases.insert(Value::Saved(1), Value::int(19));
        // LOADSELF can leave the raw receiver in its target until the next instruction.
        assert_eq!(analyze(&mut m, 32, None).unwrap(), 3);
        assert_eq!(m.stack[0].registers[2], Value::int(19));
    }

    #[test]
    fn parallel_projection_finishes_only_proved_forward_guards() {
        let rows = [("MOVE", vec![2,1]), ("JMPIF", vec![2,1]), ("LOADNIL", vec![1])];
        for (input, after) in [
            (Value::Bool(true), 3),
            (Value::Bool(false), 2),
            (Value::Dynamic { id: ExprId(3), types: Types::BOOL }, 1),
        ] {
            let mut m = machine(&rows);
            m.stack[0].registers[1] = input;
            let mut cut = m.clone();
            assert!(project(&mut cut, Some(1)).unwrap());
            assert_eq!(cut.stack[0].pc, 1);
            assert!(project(&mut m, None).unwrap());
            assert_eq!(m.stack[0].pc, after);
            assert_eq!(m.counts.instructions, 1);
        }
    }

    #[test]
    fn generated_register_regions_match_ordinary_steps() {
        let ops = ["MOVE","LOADSELF","LOADNIL","LOADTRUE","LOADFALSE","LOADI_0","LOADI_1","LOADI_2","LOADI_3",
            "LOADI_4","LOADI_5","LOADI_6","LOADI_7","LOADI__1","LOADI8","LOADINEG","LOADI16","LOADI32",
            "LOADSYM","STRING","SYMBOL","LOADL","NOP"];
        let mut seed = 37u64;
        for case in 0..512 {
            let mut rows = vec![];
            for _ in 0..24 {
                seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
                let op = ops[(seed >> 32) as usize % ops.len()];
                let dst = (seed & 7) as i64;
                let args = match op {
                    "MOVE" => vec![dst, ((seed >> 4) & 7) as i64],
                    "LOADSYM"|"STRING"|"SYMBOL" => vec![dst,0],
                    "LOADL" => vec![dst,1 + (seed & 1) as i64],
                    "LOADI8"|"LOADINEG"|"LOADI16" => vec![dst, (seed & 65535) as i64],
                    "LOADI32" => vec![dst, (seed & 65535) as i64, ((seed >> 16) & 65535) as i64],
                    "NOP" => vec![],
                    _ => vec![dst],
                };
                rows.push((op,args));
            }
            let mut m = machine(&rows);
            m.fresh_strings = case % 2 == 0;
            for _ in 0..3 {
                assert_eq!(compare(&mut m,32,None),24);
                enter(&mut m,Value::int(case));
            }
        }
    }

    #[test]
    fn jumps_preserve_the_work_queues_next_boundary() {
        let mut m = machine(&[("JMP",vec![2]),("NOP",vec![]),("NOP",vec![]),
            ("LOADTRUE",vec![1]),("JMPIF",vec![1,-4])]);
        assert_eq!(compare(&mut m,32,Some(1)),1);
        assert_eq!(m.stack[0].pc,3);
        assert_eq!(compare(&mut m,32,None),1);
        assert_eq!(m.stack[0].pc,4);
    }

    #[test]
    fn guards_follow_current_values_and_stop_before_unknown_branches() {
        let values = [Value::Nil,Value::Bool(false),Value::Bool(true),Value::int(0),Value::Symbol("x".into()),
            Value::Local(123),Value::Pointer{id:Box::new(Value::int(0)),domain:None}];
        for op in ["JMPIF","JMPNOT","JMPNIL"] {
            let mut m = machine(&[(op,vec![1,2]),("LOADTRUE",vec![2]),("JMP",vec![1]),("LOADFALSE",vec![2]),("MOVE",vec![3,2])]);
            for value in &values {
                enter(&mut m,value.clone());
                m.stack.last_mut().unwrap().registers[1]=value.clone();
                compare(&mut m,32,None);
            }
        }
    }

    #[test]
    fn literals_stay_fresh_and_aliases_resolve_before_each_instruction() {
        let mut m = machine(&[("STRING",vec![1,0]),("MOVE",vec![2,1]),("STRING",vec![3,0])]);
        m.fresh_strings = true;
        assert_eq!(compare(&mut m,32,None),3);
        let frame=m.stack.last().unwrap();
        assert_eq!(frame.registers[1],frame.registers[2]);
        assert_ne!(frame.registers[1],frame.registers[3]);
        let old=frame.registers[1].clone();
        enter(&mut m,Value::Nil);
        compare(&mut m,32,None);
        assert_ne!(old,m.stack.last().unwrap().registers[1]);
        let dynamic=Value::Dynamic{id:ExprId(42),types:Types::BOOL};
        let mut m=machine(&[("LOADSELF",vec![1]),("MOVE",vec![2,1]),("LOADNIL",vec![1])]);
        m.stack.last_mut().unwrap().receiver=dynamic.clone();
        m.state.assume(dynamic, false);
        compare(&mut m,32,None);
        assert_eq!(m.stack.last().unwrap().registers[2],Value::Bool(false));
        let mut m=machine(&[("LOADSELF",vec![1]),("MOVE",vec![2,1]),("NOP",vec![])]);
        m.stack.last_mut().unwrap().receiver=Value::Saved(1);
        m.state.aliases.insert(Value::Saved(1),Value::Saved(2));
        m.state.aliases.insert(Value::Saved(2),Value::int(9));
        compare(&mut m,32,None);
        assert_eq!(m.stack.last().unwrap().registers[2],Value::int(9));
        let mut m=machine(&[("LOADSELF",vec![1]),("MOVE",vec![2,1]),("NOP",vec![])]);
        m.stack.last_mut().unwrap().receiver=Value::Dynamic{id:ExprId(3),types:Types::NIL};
        compare(&mut m,32,None);
        assert_eq!(m.stack.last().unwrap().registers[2],Value::Nil);
        let mut m=machine(&[("LOADSELF",vec![1]),("JMPNIL",vec![1,1]),("LOADTRUE",vec![2]),("NOP",vec![])]);
        m.stack.last_mut().unwrap().receiver=Value::Dynamic{id:ExprId(3),types:Types::NIL};
        assert_eq!(compare(&mut m,32,None),3);
    }

    #[test]
    fn lexical_cells_are_reread_and_stale_records_are_not_reused() {
        let mut m=machine(&[("GETUPVAR",vec![1,0,0]),("MOVE",vec![2,1]),("GETUPVAR",vec![3,1,1])]);
        let (parent,state)=m.state.allocate("Frame","Frame",Default::default(),vec![Value::int(1),Value::int(2)]);m.state=state;
        let mut ivars=indexmap::IndexMap::new();ivars.insert("parent".into(),parent.clone());
        let (home,state)=m.state.allocate("Frame","Frame",ivars,vec![Value::int(3)]);m.state=state;
        for value in 0..32 {
            enter(&mut m,Value::Nil);
            m.stack.last_mut().unwrap().closure=Value::Block {rid:1,receiver:Box::new(Value::Nil),frame:home.local().unwrap(),incoming:Box::new(Value::Nil),strict:false,copy:None};
            m.state.capture_slots.insert((home.local().unwrap(),0),99);
            m.state.capture_cells.insert(99,Value::int(value));
            compare(&mut m,32,None);
            assert_eq!(m.stack.last().unwrap().registers[2],Value::int(value));
            assert_eq!(m.stack.last().unwrap().registers[3],Value::int(2));
        }
        let mut old=m.clone();
        let mut changed=(*m.records[&1]).clone();
        changed.instructions[0].op=LoadTrue; changed.instructions[0].args=vec![1].into();
        m.insert(changed);enter(&mut m,Value::Nil);
        assert_eq!(compare(&mut m,1,None),1);
        assert_eq!(m.stack.last().unwrap().registers[1],Value::Bool(true));
        old.stack.last_mut().unwrap().pc=0;
        assert_eq!(compare(&mut old,1,None),1);
        assert_eq!(old.stack.last().unwrap().registers[1],Value::int(31));
    }

    #[test]
    fn missing_cells_budget_and_iteration_limits_keep_the_original_failure() {
        let mut m=machine(&[("GETUPVAR",vec![1,0,0]),("NOP",vec![])]);
        compare(&mut m,32,None);
        for budget in 0..4 {
            let mut m=machine(&[("LOADTRUE",vec![1]),("MOVE",vec![2,1]),("NOP",vec![])]);
            m.node_budget=budget;
            compare(&mut m,32,None);
        }
        let mut m=machine(&[("LOADTRUE",vec![1]),("MOVE",vec![2,1]),("NOP",vec![])]);
        for _ in 0..512 { m.stack.last_mut().unwrap().visits.increment(1); }
        compare(&mut m,32,None);
    }

    #[test]
    fn adjacent_return_reuses_register_resolution_and_keeps_ensure_boundaries() {
        use crate::machine::Completion;
        let mut m = machine(&[("LOADSELF", vec![1])]);
        enter(&mut m, Value::Saved(7));
        assert!(matches!(m.step().unwrap(), Step::Continue));
        m.state.aliases.insert(Value::Saved(7), Value::int(42));
        assert!(m.finish_tail_return(1, 0, 1, Some(1)).unwrap().is_none());
        assert!(m.finish_tail_return(1, 0, 2, None).unwrap().is_none());
        let mut ordinary = m.clone();
        let Step::Complete(Completion::Control(expected)) = ordinary.step().unwrap()
            else { panic!("expected local return"); };
        let Some(Completion::Control(actual)) = m.finish_tail_return(1, 0, 1, None).unwrap()
            else { panic!("expected fused local return"); };
        assert_eq!(actual, expected);
        assert_eq!(m.stack[0].visits, ordinary.stack[0].visits);
        assert_eq!(m.stack[0].registers, ordinary.stack[0].registers);

        let mut protected = machine(&[("LOADTRUE", vec![1]), ("RETURN", vec![1])]);
        let mut record = (*protected.records[&1]).clone();
        record.catch_handlers.push(Handler { kind: 1, begin: 1, end: 2, target: 2 });
        protected.insert(record);
        enter(&mut protected, Value::Nil);
        assert!(matches!(protected.step().unwrap(), Step::Continue));
        assert!(protected.finish_tail_return(1, 0, 1, None).unwrap().is_none());
        assert_eq!(protected.stack[0].pc, 1);
    }

    #[test]
    fn continuation_handler_and_effect_boundaries_are_retained() {
        let mut m=machine(&[("LOADTRUE",vec![1]),("MOVE",vec![2,1]),("NOP",vec![])]);
        assert_eq!(compare(&mut m,32,Some(1)),1);
        assert_eq!(compare(&mut m,32,Some(1)),0);
        let mut m=machine(&[("LOADTRUE",vec![1]),("MOVE",vec![2,1]),("NOP",vec![])]);
        let mut record=(*m.records[&1]).clone();
        record.catch_handlers.push(Handler{kind:0,begin:1,end:2,target:3});
        m.insert(record);enter(&mut m,Value::Nil);
        assert_eq!(compare(&mut m,32,None),1);
        assert_eq!(compare(&mut m,32,None),1);
        assert_eq!(compare(&mut m,32,None),1);
        let mut m=machine(&[("LOADTRUE",vec![1]),("SETIV",vec![1,0]),("MOVE",vec![2,1])]);
        assert_eq!(compare(&mut m,32,None),1);
        assert_eq!(compare(&mut m,32,None),0);
        let mut m=machine(&[("LOADTRUE",vec![1]),("JMP",vec![65534])]);
        assert_eq!(compare(&mut m,32,None),1);
        assert_eq!(compare(&mut m,32,None),0);
    }
}
