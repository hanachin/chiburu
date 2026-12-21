//! End a proof either at a return or immediately before a residual operation.
//! The caller's ordinary control graph owns effects and exceptional edges.
use super::{Call, Completion, Machine, Outcome, ReturnTo, Step, Value, stable_dispatch};
use crate::{opcode::Opcode::*, state::State};
use std::{cell::RefCell, collections::HashSet, rc::Rc};

// Bound speculative nesting. A sequence of diamonds consumes the ordinary
// instruction budget, not one level of recursion per conditional.
const MAX_DEPTH: usize = 8;

#[derive(Clone, Copy, Debug, Default)]
pub(super) struct Control {
    pub(super) branches: usize,
    pub(super) joins: usize,
}

struct Boundary {
    activation: Rc<()>,
    pc: usize,
}

impl Boundary {
    fn next(frame: &crate::machine::Activation, outer: Option<&Self>) -> Option<Self> {
        if !frame.flow.protection.get(frame.pc)?.is_empty() { return None; }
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
    fn capture(m: &Machine, reads: &HashSet<Value>, control: Control) -> Option<Self> {
        let frame = m.stack.last()?;
        if !stable_dispatch(m) || !m.effects.is_empty() || !m.types.is_empty()
            || !frame.record.children.is_empty() || !frame.record.catch_handlers.is_empty()
            || !frame.handled.is_empty() || !frame.exception_contexts.is_empty() || frame.fresh_split.is_some()
            || m.state.object(&frame.frame).ok()?.ivars.get("backref") != Some(&Value::Nil)
        { return None; }
        let mut registers = frame.registers.clone();
        let live = m.register_liveness(frame)?;
        crate::frame_liveness::clear_dead(&mut registers, live.before.get(frame.pc)?);
        Some(Self {
            control, pc: frame.pc, registers, state: m.state.clone(),
            materializations: m.region_materializations.clone()?,
            dependencies: m.projection_capture.as_ref()?.borrow().saved.clone()?,
            reads: reads.clone(),
        })
    }
}

pub(super) struct Probe<'a> {
    initial: &'a State,
    pub(super) reads: HashSet<Value>,
    resumable: bool,
    checkpoint: Option<Cut>,
    pub(super) control: Control,
}

impl<'a> Probe<'a> {
    pub(super) fn new(initial: &'a State, resumable: bool) -> Self {
        Self { initial, reads: HashSet::new(), resumable, checkpoint: None, control: Control::default() }
    }

    pub(super) fn run(&mut self, m: &mut Machine, call: &Call) -> Option<Value> {
        m.enter_for(call.clone(), "partial evaluation").ok()?;
        match self.evaluate(m, None, 0)? {
            Reached::Return(value) => Some(value),
            Reached::Join => None,
        }
    }

    pub(super) fn resume(&mut self, m: &mut Machine) -> Option<Outcome> {
        let cut = self.checkpoint.take()?;
        self.control = cut.control;
        self.reads = cut.reads;
        m.state = cut.state;
        m.region_materializations = Some(cut.materializations);
        let mut capture = crate::projection_reads::Capture::summary();
        capture.saved = Some(cut.dependencies);
        m.projection_capture = Some(Rc::new(RefCell::new(capture)));
        Some(Outcome::Resume { pc: cut.pc, registers: cut.registers })
    }

    fn evaluate(&mut self, m: &mut Machine, stop: Option<&Boundary>, depth: usize) -> Option<Reached> {
        loop {
            let frame = m.stack.last()?;
            if stop.is_some_and(|b| b.pc == frame.pc && Rc::ptr_eq(&frame.identity, &b.activation)) {
                return Some(Reached::Join);
            }
            let ins = frame.record.instructions.get(frame.pc)?;
            let op = &ins.op;
            if m.stack.len() > 96 { return None; }
            let structural = crate::register_spans::pure(op) || matches!(op, Enter | Jump);
            if self.resumable && depth == 0 && m.stack.len() == 1 && !structural
                && m.counts.instructions >= 3 && frame.pc > 0 && !crate::flow::terminal(op)
            {
                if let Some(cut) = Cut::capture(m, &self.reads, self.control) { self.checkpoint = Some(cut); }
            }
            if matches!(op, GetGlobal | SetGlobal | GetClassVariable | SetClassVariable
                | SetConstant | SetQualifiedConstant | TargetDef | SingletonDef | Alias | Undef | ClassExec
                | DeclareClass | DeclareModule | SingletonClass)
            { return None; }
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
            let (callee, continuation) = match m.step().ok()? {
                Step::Continue => continue,
                Step::Call(c) => (c, ReturnTo::Caller),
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
            let yes = expressions.borrow().integer_on_equality(&test, a).unwrap_or_else(|| a.clone());
            expressions.borrow_mut().select(test.clone(), yes, b.clone()).ok()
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
                crate::local_join::join_registers(a, b, live.before.get(a.pc)?, |_, x, y| select(x, y))?;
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
        join_allocations(self.initial, &mut m.state, &mut alternate, &select)?;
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

// The successors share an allocation frontier. Retain a single identity
// graph when they agree on every edge, shape and key. Only scalar payloads
// of fresh objects may differ. Borrowed inputs must pass the full state check.
fn join_allocations(
    initial: &State, left: &mut State, right: &mut State,
    select: &impl Fn(&Value, &Value) -> Option<Value>,
) -> Option<()> {
    if left.heap.ptr_eq(&right.heap) { return Some(()); }
    if left.heap.len() != right.heap.len() { return None; }
    for (id, other) in &right.heap {
        let object = left.heap.get(id)?;
        if !object.ivars.keys().eq(other.ivars.keys()) { return None; }
        if object == other { continue; }
        if initial.heap.contains_key(id) || object.data.len() != other.data.len()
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
