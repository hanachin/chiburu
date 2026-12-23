//! End a proof either at a return or immediately before a residual operation.
//! The caller's ordinary control graph owns effects and exceptional edges.
use super::{Call, Completion, Machine, Outcome, ReturnTo, Step, Summary, Value, stable_dispatch};
use crate::{expr::{Expr, Expressions, PureOp, Types}, opcode::Opcode::*, state::State};
use std::{cell::RefCell, collections::HashSet, rc::Rc};

// Bound speculative nesting. A sequence of diamonds consumes the ordinary
// instruction budget, not one level of recursion per conditional.
const MAX_DEPTH: usize = 8;

#[derive(Clone, Copy, Debug, Default)]
pub(super) struct Control {
    work: super::admission::Work,
    pub(super) branches: usize,
    pub(super) joins: usize,
}

// Arithmetic can be a dedicated opcode or an ordinary send. Check
// actual operands in both cases. Explicit sends keep self live for
// dispatch, but do not pass it to the primitive.
fn static_operands(frame: &crate::machine::Activation, ins: &crate::flow::Instruction) -> bool {
    if !matches!(ins.op, Send | SendZero | Add | Subtract | Multiply | Divide | Less | Greater
        | LessEqual | GreaterEqual | Equal | AddImmediate | SubtractImmediate)
    { return false; }
    let (mut reads, _) = crate::frame_liveness::operands(ins, frame.registers.len());
    if matches!(ins.op, Send | SendZero) && ins.args.first().is_some_and(|i| *i > 0) {
        reads.set_bit(0, false);
    }
    frame.registers.iter().enumerate().all(|(i, v)| !reads.bit(i as u64)
        || matches!(v, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Symbol(_)))
}

struct Boundary {
    activation: Rc<()>,
    pc: usize,
}

impl Boundary {
    fn next(frame: &crate::machine::Activation, outer: Option<&Self>) -> Option<Self> {
        let limit = outer.filter(|b| Rc::ptr_eq(&frame.identity, &b.activation))
            .map_or(frame.record.instructions.len() - 1, |b| b.pc);
        // The interpreter below verifies the actual instructions on each
        // arm. Unlike local folding this can include calls and allocations.
        let pc = crate::block_flow::join(&frame.record, &frame.flow, frame.pc, limit, 64, |_| true)?;
        Some(Self { activation: frame.identity.clone(), pc })
    }
}

enum Reached {
    Join,
    Return(Value),
}

// Keep the last representable boundary in the outer method. In particular,
// reads in a rejected suffix must not become dependencies of the prefix.
struct Cut {
    control: Control,
    pc: usize,
    registers: Vec<Value>,
    state: State,
    materializations: crate::return_region::Materializations,
    dependencies: super::Dependencies,
    reads: HashSet<Value>,
}

impl Cut {
    fn capture(m: &Machine, reads: &HashSet<Value>, control: Control, in_place: bool) -> Option<Self> {
        let frame = m.stack.last()?;
        if !stable_dispatch(m) || !m.effects.is_empty() || !m.types.is_empty()
            || !in_place && !frame.record.children.is_empty()
            || !frame.handled.is_empty() || !frame.exception_contexts.is_empty() || frame.fresh_split.is_some()
            || m.state.object(&frame.frame).ok()?.ivars.get("backref") != Some(&Value::Nil)
        { return None; }
        let mut registers = frame.registers.clone();
        let live = m.register_liveness(frame)?;
        crate::frame_liveness::clear_dead(&mut registers[..frame.record.nregs], live.before.get(frame.pc)?);
        Some(Self {
            control, pc: frame.pc, registers, state: m.state.clone(),
            materializations: m.region_materializations.clone()?,
            dependencies: m.projection_capture.as_ref()?.borrow().saved.clone()?,
            reads: reads.clone(),
        })
    }

    fn restore(self, m: &mut Machine) -> (Control, HashSet<Value>, Outcome) {
        m.state = self.state;
        m.region_materializations = Some(self.materializations);
        let mut capture = crate::projection_reads::Capture::summary();
        capture.saved = Some(self.dependencies);
        m.projection_capture = Some(Rc::new(RefCell::new(capture)));
        (self.control, self.reads, Outcome::Resume { pc: self.pc, registers: self.registers })
    }
}

struct Interval<'a> {
    start: usize,
    limit: usize,
    inputs: &'a [Value],
    guard: super::continuation::Guard<'a>,
    verified: Option<Box<Summary>>,
}

impl Interval<'_> {
    // Bound the number of retained heap snapshots, not the distance to
    // the last usable continuation. A long suffix with unbindable values
    // must not evict an earlier proof.
    fn verify(&mut self, m: &mut Machine, initial: &State, cuts: &mut Vec<Cut>) {
        for cut in cuts.drain(..).rev() {
            let (control, reads, exit) = cut.restore(m);
            if let Some(summary) = Summary::finish(m, initial, self.inputs, control, reads, exit) {
                self.verified = Some(Box::new(summary));
                break;
            }
        }
    }
}

pub(super) struct Probe<'a> {
    initial: &'a State,
    pub(super) reads: HashSet<Value>,
    resumable: bool,
    checkpoints: Vec<Cut>,
    interval: Option<Interval<'a>>,
    pub(super) field_only: bool,
    pub(super) blocks: Option<&'a mut super::static_calls::Cache>,
    pub(super) methods: Option<&'a mut super::static_calls::Cache>,
    pub(super) control: Control,
}

impl<'a> Probe<'a> {
    pub(super) fn new(initial: &'a State, resumable: bool) -> Self {
        Self {
            initial, reads: HashSet::new(), resumable, checkpoints: Vec::new(), interval: None,
            field_only: false, blocks: None, methods: None, control: Control::default(),
        }
    }

    pub(super) fn run(&mut self, m: &mut Machine, call: &Call) -> Option<Value> {
        m.enter_for(call.clone(), "partial evaluation").ok()?;
        match self.evaluate(m, None, 0)? {
            Reached::Return(value) => Some(value),
            Reached::Join => None,
        }
    }

    pub(super) fn block_result(mut self, m: &mut Machine, inputs: &[Value], dst: usize) -> Option<Summary> {
        let frame = m.stack.last()?;
        let end = Boundary { activation: frame.identity.clone(), pc: frame.pc + 2 };
        if !matches!(self.evaluate(m, Some(&end), 0)?, Reached::Join) { return None; }
        let frame = m.stack.last()?;
        if m.state.object(&frame.frame).ok()?.ivars.get("backref") != Some(&Value::Nil)
            || !frame.handled.is_empty() || !frame.exception_contexts.is_empty()
        { return None; }
        let value = frame.registers.get(dst)?.clone();
        Summary::finish(m, self.initial, inputs, self.control, self.reads, Outcome::Return(value))
    }

    // Keep the actual return and the next effect on the ordinary graph.
    // A later unsupported expression must not discard a verified prefix.
    pub(super) fn interval(mut self, m: &mut Machine, start: usize, limit: usize,
        inputs: &'a [Value], guard: super::continuation::Guard<'a>) -> Option<Summary> {
        self.interval = Some(Interval { start, limit, inputs, guard, verified: None });
        let _ = self.evaluate(m, None, 0);
        let mut interval = self.interval.take()?;
        interval.verify(m, self.initial, &mut self.checkpoints);
        interval.verified.map(|summary| *summary)
    }

    pub(super) fn resume(&mut self, m: &mut Machine) -> Option<Outcome> {
        let (control, reads, exit) = self.checkpoints.pop()?.restore(m);
        self.control = control;
        self.reads = reads;
        Some(exit)
    }

    fn evaluate(&mut self, m: &mut Machine, stop: Option<&Boundary>, depth: usize) -> Option<Reached> {
        loop {
            let frame = m.stack.last()?;
            if stop.is_some_and(|b| b.pc == frame.pc && Rc::ptr_eq(&frame.identity, &b.activation)) {
                return Some(Reached::Join);
            }
            if m.stack.len() > 96 { return None; }
            if stop.is_none() && (m.stack.len() > 1 || !self.resumable)
                && self.blocks.is_some() && frame.record.instructions.get(frame.pc)?.op == Block
                && self.blocks.as_deref_mut()?.block(m).is_some()
            {
                self.field_only = false;
                continue;
            }
            let frame = m.stack.last()?;
            let ins = frame.record.instructions.get(frame.pc)?;
            let op = &ins.op;
            let structural = crate::register_spans::pure(op) || matches!(op, Enter | Jump);
            if self.resumable && m.stack.len() == 1 {
                if let Some(interval) = &mut self.interval {
                    let (start, limit) = (interval.start, interval.limit);
                    if frame.pc > limit || frame.pc < start || frame.pc == start && m.counts.instructions != 0 {
                        return None;
                    }
                    // Reuse the existing caller frame and its handler entry.
                    // Never move the unwind itself or cross a protected region.
                    let end = frame.pc == limit
                        || interval.guard.scoped() && !super::continuation::scope_independent(&frame.record, ins)
                        || crate::flow::terminal(op)
                        || frame.flow.protection[frame.pc] != frame.flow.protection[start]
                        || matches!(op, JumpUnwind | Exception | Rescue | RaiseIf)
                        || frame.flow.normal[frame.pc].iter().any(|next| *next <= frame.pc);
                    if depth == 0 && frame.pc > start && (end || !structural)
                        && (!interval.guard.linear() || self.control.work.linear())
                    {
                        if let Some(cut) = Cut::capture(m, &self.reads, self.control, true) {
                            if self.checkpoints.len() == 8 {
                                interval.verify(&mut m.clone(), self.initial, &mut self.checkpoints);
                            }
                            self.checkpoints.push(cut);
                        }
                    }
                    if end || matches!(op, Enter | ArgumentArray | Super | BlockPush | KeywordArg | KeywordPresent)
                    { return None; }
                    if matches!(op, GetUpvar | SetUpvar) {
                        self.control.work.observe(op);
                        interval.guard.transfer_capture(m)?;
                        continue;
                    }
                } else if depth == 0 && frame.record.catch_handlers.is_empty()
                    && !structural && self.control.work.useful()
                    && frame.pc > 0 && !crate::flow::terminal(op)
                {
                    if let Some(cut) = Cut::capture(m, &self.reads, self.control, false) {
                        self.checkpoints.clear();
                        self.checkpoints.push(cut);
                    }
                }
            }
            if matches!(op, GetGlobal | SetGlobal | GetClassVariable | SetClassVariable
                | SetConstant | SetQualifiedConstant | TargetDef | SingletonDef | Alias | Undef | ClassExec
                | DeclareClass | DeclareModule | SingletonClass)
            { return None; }
            self.control.work.observe(op);
            let mut dispatch = None;
            if let Some(interval) = &mut self.interval {
                interval.guard.check(m, interval.inputs, &mut dispatch)?;
            }
            // Passing a reference through a register and testing truth/nil
            // do not observe any fields. All other instructions keep the
            // conservative reference guard in addition to projected reads.
            if !structural && !crate::flow::conditional(op) {
                for v in std::iter::once(&frame.receiver).chain(&frame.registers) {
                    if matches!(v, Value::Saved(_) | Value::Class(_)) { self.reads.insert(v.clone()); }
                }
            }
            if crate::flow::conditional(op) {
                let (value, known) = crate::symbolic::branch_value(m, frame, ins).ok()?;
                if known.is_none() {
                    let (test, yes, no) = crate::symbolic::branch_edges(m, frame, op, &value).ok()?;
                    if depth >= MAX_DEPTH { return None; }
                    let join = Boundary::next(frame, stop);
                    m.begin_instruction().ok()?;
                    let end = join.as_ref().or(stop);
                    let reached = self.split(m, test, yes, no, end, depth + 1)?;
                    if join.is_none() { return Some(reached); }
                    if !matches!(reached, Reached::Join) { return None; }
                    self.control.joins += 1;
                    continue;
                }
            }
            // A normal source call continues the same inspection in its
            // callee. Native operations on an instance can read its whole
            // layout without going through the individual ivar hooks.
            let source_receiver = if self.field_only && !structural && !crate::flow::conditional(op)
                && !matches!(op, GetIvar | SetIvar | Array | Array2 | Return | ReturnSelf | ReturnNil | ReturnTrue | ReturnFalse)
            {
                if static_operands(frame, ins) {
                    None
                } else if matches!(op, Send | SendZero | SendSelf | SendSelfZero) {
                    let index = if matches!(op, SendSelf | SendSelfZero) { 0 } else { *ins.args.first()? as usize };
                    Some(frame.registers.get(index)?.clone())
                } else {
                    self.field_only = false;
                    None
                }
            } else { None };
            let step = m.step().ok()?;
            if let Some(receiver) = source_receiver {
                self.field_only &= matches!(&step, Step::Call(call) if call.receiver == receiver);
            }
            // A linear interval must not swallow a call: the method can
            // have its own proof shared by unrelated caller locations.
            if self.interval.as_ref().is_some_and(|i| i.guard.stay_in_frame())
                && !matches!(step, Step::Continue) { return None; }
            if let Some((rid, receiver)) = dispatch {
                // Intrinsics may inspect a whole object. Only enter the
                // source body whose accesses will be checked individually.
                if !matches!(&step, Step::Call(c) if c.rid == rid && c.receiver == receiver
                    && c.closure == Value::Nil && c.block == Value::Nil) { return None; }
            }
            let (callee, continuation) = match step {
                Step::Continue => continue,
                Step::Call(c) => {
                    if let Some(result) = self.methods.as_deref_mut().filter(|_| stop.is_none())
                        .and_then(|methods| methods.method(m, &c, self.blocks.as_deref_mut()))
                    {
                        let frame = m.stack.last_mut()?;
                        frame.registers[c.destination] = result;
                        frame.pc += 1;
                        continue;
                    }
                    (c, ReturnTo::Caller)
                }
                Step::Construct(c) => {
                    let target = c.receiver.clone();
                    (c, ReturnTo::Constructor(target))
                }
                Step::RespondTo(c) => (c, ReturnTo::RespondTo),
                Step::DefinedMethod(c, name) => (c, ReturnTo::DefinedMethod(name)),
                Step::MethodResult(c, target) => (c, ReturnTo::Constructor(target)),
                Step::Negate(c) => (c, ReturnTo::Negate),
                Step::Interpolate(c, left) => (c, ReturnTo::Interpolate(left)),
                Step::Complete(Completion::Raise(_)) => return None,
                Step::Complete(c) => match m.unwind(c).ok()? {
                    None => continue,
                    Some(Completion::Return(v)) if stop.is_none() => return Some(Reached::Return(v)),
                    _ => return None,
                },
                _ => return None,
            };
            // The ordinary graph owns lowering of dynamic core calls. Once
            // step has exhausted the intrinsics, expanding the Ruby facade
            // here can repeat its argument checks and Host setup for every
            // saved receiver. Static core calls can still fold completely.
            if callee.entry.as_ref().is_some_and(|entry|
                m.world.snapshot["core_methods"][entry].as_u64() == Some(callee.rid))
                && std::iter::once(&callee.receiver).chain(&callee.args)
                    .any(|v| matches!(v, Value::Dynamic { .. }))
            { return None; }
            m.flush().ok()?;
            m.enter_with(callee, continuation).ok()?;
        }
    }

    // Evaluate both successors with the same expression arena and dependency
    // recorder. Only total expressions may survive graph construction. Do not
    // use branch assumptions to justify moving an operation above its guard.
    fn split(&mut self, m: &mut Machine, test: Value, yes: usize, no: usize,
        stop: Option<&Boundary>, depth: usize) -> Option<Reached> {
        self.control.branches += 1;
        let entry = stop.map(|_| m.state.clone());
        let mut other = m.clone();
        m.stack.last_mut()?.pc = yes;
        other.stack.last_mut()?.pc = no;
        let left = self.evaluate(m, stop, depth)?;
        other.counts = m.counts.clone();
        let right = self.evaluate(&mut other, stop, depth);
        m.counts = other.counts.clone();
        let right = right?;
        if !stable_dispatch(&other) || !other.effects.is_empty() || !other.types.is_empty()
            || m.region_materializations != other.region_materializations { return None; }
        let expressions = m.expressions.clone();
        let select = |a: &Value, b: &Value| {
            if a == b { return Some(a.clone()); }
            // Carry operands are opaque. They may cross a join unchanged
            // but cannot be converted into an expression or a predicate.
            if matches!(a, Value::Dynamic { types: Types(0), .. })
                || matches!(b, Value::Dynamic { types: Types(0), .. }) { return None; }
            let yes = expressions.borrow().integer_on_equality(&test, a).unwrap_or_else(|| a.clone());
            select_residual(&mut expressions.borrow_mut(), &test, yes, b.clone())
        };
        let (reached, root, retain) = match (left, right) {
            (Reached::Return(a), Reached::Return(b)) => {
                let value = select(&a, &b)?;
                (Reached::Return(value.clone()), value, self.initial)
            }
            (Reached::Join, Reached::Join) => {
                let live = m.register_liveness(m.stack.last()?)?;
                let a = m.stack.last_mut()?;
                let b = other.stack.last_mut()?;
                crate::control_context::normalize(a);
                crate::control_context::normalize(b);
                let mut mask = live.before.get(a.pc)?.clone();
                for index in a.record.nregs..a.registers.len() {
                    mask.set_bit(index as u64, true);
                }
                crate::local_join::join_registers(a, b, &mask, |_, x, y| {
                    if let Some(interval) = &mut self.interval {
                        interval.guard.observe_join(interval.inputs, x, y);
                    }
                    select(x, y)
                })?;
                // A nested call may have spilled either set of registers.
                // Root the joined frame and retain the entire caller heap.
                b.registers.clone_from(&a.registers);
                let frame = a.frame.clone();
                m.flush().ok()?;
                other.flush().ok()?;
                (Reached::Join, frame, entry.as_ref()?)
            }
            _ => return None,
        };
        m.state = m.state.project(std::slice::from_ref(&root), retain, false);
        let mut alternate = other.state.project(std::slice::from_ref(&root), retain, false);
        let writes = std::mem::take(&mut m.state.world_ivars);
        let alternatives = std::mem::take(&mut alternate.world_ivars);
        // Entry summaries borrow their inputs read-only. In a continuation
        // the formal heap consists only of explicit input slots. A changed
        // instance must also pass the ordered write check in the builder.
        let read_only = self.interval.is_none().then_some(self.initial);
        join_allocations(read_only, &mut m.state, &mut alternate, &select)?;
        if m.state != alternate || writes.len() != alternatives.len() { return None; }
        for (owner, mut fields) in writes {
            let rhs = alternatives.get(&owner)?;
            // Field presence and insertion order are observable by Ruby.
            if !fields.keys().eq(rhs.keys()) { return None; }
            for (name, slot) in &mut fields {
                *slot = select(slot, rhs.get(name)?)?;
            }
            m.state.world_ivars.insert(owner, fields);
        }
        Some(reached)
    }
}

// Put the choice on the differing operand. The common integer expression
// can then be reused by later consumers instead of repeating the branch
// and its arithmetic. Both arms already proved the operation total.
fn select_residual(arena: &mut Expressions, test: &Value, yes: Value, no: Value) -> Option<Value> {
    let arithmetic = |value: &Value| {
        let Value::Dynamic { id, types: Types::INT } = value else { return None };
        let Expr::Apply { op: op @ (PureOp::Add | PureOp::Subtract | PureOp::Multiply), args } =
            arena.nodes.get(id.0 as usize)? else { return None };
        let [lhs @ Value::Dynamic { types: Types::INT, .. }, rhs @ Value::Integer(_)] =
            args.as_slice() else { return None };
        Some((*op, lhs, rhs))
    };
    if let (Some((op, lhs, a)), Some((other, base, b))) = (arithmetic(&yes), arithmetic(&no)) {
        if op == other && lhs == base {
            let lhs = lhs.clone();
            let rhs = arena.select(test.clone(), a.clone(), b.clone()).ok()?;
            return Some(arena.apply(op, vec![lhs, rhs], Types::INT));
        }
    }
    arena.select(test.clone(), yes, no).ok()
}

// The successors share an allocation frontier. Retain a single identity
// graph when they agree on every edge, shape and key. Only scalar payloads
// may differ. Read-only inputs must pass the full state check.
fn join_allocations(
    read_only: Option<&State>, left: &mut State, right: &mut State,
    select: &impl Fn(&Value, &Value) -> Option<Value>,
) -> Option<()> {
    if left.heap.ptr_eq(&right.heap) { return Some(()); }
    if left.heap.len() != right.heap.len() { return None; }
    for (id, other) in &right.heap {
        let object = left.heap.get(id)?;
        if !object.ivars.keys().eq(other.ivars.keys()) { return None; }
        if object == other { continue; }
        if read_only.is_some_and(|entry| entry.heap.contains_key(id)) || object.data.len() != other.data.len()
            || object.pairs.len() != other.pairs.len() { return None; }
        let mut joined = object.as_ref().clone();
        // Validate all metadata (including Hash indexes) after removing
        // exactly the payloads selected below from the comparison.
        let mut shape = other.as_ref().clone();
        shape.ivars.clone_from(&joined.ivars);
        shape.data.clone_from(&joined.data);
        shape.pairs.clone_from(&joined.pairs);
        if shape != joined { return None; }
        for (key, value) in &mut joined.ivars { *value = select(value, other.ivars.get(key)?)?; }
        for (value, rhs) in joined.data.iter_mut().zip(&other.data) { *value = select(value, rhs)?; }
        for ((key, value), (other_key, rhs)) in joined.pairs.iter_mut().zip(&other.pairs) {
            if key != other_key { return None; }
            *value = select(value, rhs)?;
        }
        left.heap.insert(*id, Rc::new(joined));
    }
    right.heap = left.heap.clone();
    Some(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn factor_only_identical_integer_operations_on_the_same_input() {
        let mut arena = Expressions::default();
        let param = Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false };
        let test = arena.fresh(param.clone(), Types::BOOL);
        let n = arena.fresh(param.clone(), Types::INT);
        let m = arena.fresh(param, Types::INT);
        for op in [PureOp::Add, PureOp::Subtract, PureOp::Multiply] {
            let a = arena.apply(op, vec![n.clone(), Value::int(7)], Types::INT);
            let b = arena.apply(op, vec![n.clone(), Value::int(3)], Types::INT);
            let rhs = arena.select(test.clone(), Value::int(7), Value::int(3)).unwrap();
            let expected = arena.apply(op, vec![n.clone(), rhs], Types::INT);
            assert_eq!(select_residual(&mut arena, &test, a.clone(), b), Some(expected));
            let other = arena.apply(op, vec![m.clone(), Value::int(3)], Types::INT);
            let different = if op == PureOp::Add { PureOp::Subtract } else { PureOp::Add };
            let changed = arena.apply(different, vec![n.clone(), Value::int(3)], Types::INT);
            for alternate in [other, changed] {
                let original = arena.select(test.clone(), a.clone(), alternate.clone()).unwrap();
                assert_eq!(select_residual(&mut arena, &test, a.clone(), alternate), Some(original));
            }
        }
    }
}
