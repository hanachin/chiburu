//! Join small forward regions before duplicating their continuation.
use crate::{
    builtins::Failure,
    expr::{self, Types},
    machine::{Activation, Completion, Machine, Step},
    opcode::Opcode::*,
    symbolic::refine,
    value::Value,
};

const REGION_LIMIT: usize = 64;

fn ordinary_return(ins: &crate::flow::Instruction) -> bool {
    matches!(
        ins.op,
        Return | ReturnNil | ReturnTrue | ReturnFalse | ReturnSelf
    )
}

fn scalar_step(frame: &Activation, pc: usize, extended: bool) -> bool {
    let ins = &frame.record.instructions[pc];
    let scalar_send = extended
        && matches!(ins.op, Send | SendZero)
        && ins
            .args
            .get(1)
            .and_then(|&index| frame.record.symbols.get(index as usize))
            .is_some_and(|name| {
                matches!(
                    name.as_str(),
                    "to_i"
                        | "nil?"
                        | "empty?"
                        | "length"
                        | "size"
                        | "bytesize"
                        | "!"
                        | "=="
                        | "!="
                        | "start_with?"
                        | "end_with?"
                        | "include?"
                )
            });
    scalar_send || crate::register_spans::pure(&ins.op) || ins.op == Jump
}

fn path(frame: &Activation, mut pc: usize, extended: bool) -> Vec<usize> {
    let mut path = Vec::new();
    for _ in 0..REGION_LIMIT {
        if pc >= frame.record.instructions.len() {
            break;
        }
        path.push(pc);
        if !frame.flow.protection[pc].is_empty() {
            break;
        }
        if !scalar_step(frame, pc, extended) {
            break;
        }
        let successors = &frame.flow.normal[pc];
        let Some(&next) = successors
            .first()
            .filter(|&&next| successors.len() == 1 && next > pc)
        else {
            break;
        };
        pc = next;
    }
    path
}

fn merge_value(m: &Machine, test: &Value, left: &Value, right: &Value) -> Option<Value> {
    if left == right {
        return Some(left.clone());
    }
    let scalar = Types::NIL.union(Types::BOOL).union(Types::INT);
    let literal_compatible = |value: &Value| {
        expr::types(value).is_some()
            && !matches!(value, Value::Dynamic { types, .. }
                if types.contains(Types::NIL) || types.contains(Types::BYTES))
    };
    if [left, right]
        .iter()
        .all(|value| expr::types(value).is_some_and(|t| t.subset(scalar)))
        || (literal_compatible(left) && literal_compatible(right))
    {
        return m
            .expressions
            .borrow_mut()
            .select(test.clone(), left.clone(), right.clone())
            .ok();
    }
    None
}

type Join = Option<(Machine, Option<Value>)>;

pub(crate) fn probe(
    m: &Machine,
    test: &Value,
    original: &Value,
    nil_test: bool,
    yes_pc: usize,
    no_pc: usize,
) -> Result<(Join, u64), Failure> {
    let frame = m.stack.last().ok_or("join activation")?;
    let extended = frame.record.children.is_empty();
    if yes_pc <= frame.pc || no_pc <= frame.pc {
        return Ok((None, 0));
    }
    let yes = path(frame, yes_pc, extended);
    let no = path(frame, no_pc, extended);
    let join = yes.iter().find(|pc| no.contains(pc)).copied();
    let returns = extended
        && join.is_none()
        && frame.record.catch_handlers.is_empty()
        && [&yes, &no].iter().all(|path| {
            path.last()
                .is_some_and(|&pc| ordinary_return(&frame.record.instructions[pc]))
        });
    if join.is_none() && !returns {
        return Ok((None, 0));
    }

    let mut visits = 0;
    let mut arms = Vec::new();
    for (path, truth) in [(&yes, true), (&no, false)] {
        let mut branch = m.clone();
        if extended {
            refine(&mut branch, original, test, nil_test, truth);
        }
        let aliases = branch.state.aliases.clone();
        let assumptions = branch.state.assumptions.clone();
        let resolved: Vec<_> = frame
            .registers
            .iter()
            .map(|value| branch.resolve(value))
            .collect();
        let mut returned = None;
        let mut reached = false;
        branch.stack.last_mut().unwrap().pc = path[0];
        for &pc in path {
            if branch.stack.last().unwrap().pc != pc {
                return Ok((None, visits));
            }
            if Some(pc) == join {
                reached = true;
                break;
            }
            let nested = branch.nested_analysis_visits;
            let step = branch.step();
            visits += 1 + (branch.nested_analysis_visits - nested);
            match step {
                Ok(Step::Continue) => {}
                Ok(Step::Complete(Completion::Control(Value::Transfer {
                    kind,
                    value,
                    target,
                }))) if returns && kind.as_ref() == "return" && *target == Value::Nil => {
                    returned = Some(*value);
                    reached = true;
                    break;
                }
                _ => return Ok((None, visits)),
            }
        }
        if !reached
            || branch.state.aliases != aliases
            || branch.state.assumptions != assumptions
            || branch.effects != m.effects
            || branch.types != m.types
        {
            return Ok((None, visits));
        }
        // An arm can reach the join directly, without executing an
        // instruction that would otherwise resolve its narrowed registers.
        if extended && join.is_some() {
            branch.resolve_registers()?;
        }
        branch.state.aliases = m.state.aliases.clone();
        branch.state.assumptions = m.state.assumptions.clone();
        if extended {
            let spilled = m.state.object(&frame.frame)?.data.clone();
            branch.state = branch.state.replace_data(&frame.frame, spilled)?;
        }
        arms.push((branch, returned, resolved));
    }
    let (mut no, no_return, no_original) = arms.pop().unwrap();
    let (mut yes, yes_return, yes_original) = arms.pop().unwrap();
    if yes.state != no.state {
        return Ok((None, visits));
    }
    let yes_frame = yes.stack.last_mut().unwrap();
    let no_frame = no.stack.last_mut().unwrap();
    crate::control_context::normalize(yes_frame);
    crate::control_context::normalize(no_frame);
    if yes_frame.handled != no_frame.handled
        || yes_frame.exception_contexts != no_frame.exception_contexts
        || yes_frame.inherited_exception != no_frame.inherited_exception
    {
        return Ok((None, visits));
    }
    yes_frame.visits.merge_max(&no_frame.visits);
    let result = if let (Some(left), Some(right)) = (yes_return, no_return) {
        let Some(value) = merge_value(m, test, &left, &right) else {
            return Ok((None, visits));
        };
        Some(value)
    } else {
        let liveness = m.register_liveness(frame);
        let live = liveness.as_ref().and_then(|live| join.and_then(|pc| live.before.get(pc)));
        for (i, register) in yes_frame.registers.iter_mut().enumerate() {
            let right = &no_frame.registers[i];
            let known_original = register == &yes_original[i] && right == &no_original[i];
            let dead = live.is_some_and(|live| !live.bit(i as u64));
            if dead {
                *register = Value::Nil;
            } else if known_original {
                *register = frame.registers[i].clone();
            } else {
                let Some(value) = merge_value(m, test, register, right) else {
                    return Ok((None, visits));
                };
                *register = value;
            }
        }
        None
    };
    yes.counts.instructions = yes.counts.instructions.max(no.counts.instructions);
    Ok((Some((yes, result)), visits))
}

/// A nested region joins only after each arm reaches the same source position.
pub(crate) fn probe_nested(
    m: &Machine,
    test: &Value,
    original: &Value,
    nil_test: bool,
    yes_pc: usize,
    no_pc: usize,
    boundary: Option<usize>,
) -> Result<(Option<Machine>, u64), Failure> {
    let frame = m.stack.last().ok_or("join activation")?;
    if !frame.record.children.is_empty() {
        return Ok((None, 0));
    }
    let limit = boundary.unwrap_or_else(|| frame.record.instructions.len().saturating_sub(1));
    let Some(join) = forward_join(frame, limit) else {
        return Ok((None, 0));
    };
    let mut region = ForwardRegion { visits: 0 };
    let predicate = Predicate { original, test, nil_test, yes_pc, no_pc };
    let merged = region.merge(m, predicate, join);
    Ok((merged, region.visits))
}

fn forward_step(frame: &Activation, pc: usize) -> bool {
    scalar_step(frame, pc, true)
        || crate::flow::conditional(&frame.record.instructions[pc].op)
        || matches!(&frame.record.instructions[pc], crate::flow::Instruction { op: Send, args, .. }
            if args.get(1).and_then(|&i| frame.record.symbols.get(i as usize))
                .is_some_and(|name| matches!(name.as_str(), "is_a?" | "kind_of?" | ">" | "<" | ">=" | "<=")))
        || matches!(frame.record.instructions[pc].op,
            SetIvar | Add | Subtract | Multiply | AddImmediate | SubtractImmediate
            | Equal | Less | LessEqual | Greater | GreaterEqual)
}

fn forward_join(frame: &Activation, limit: usize) -> Option<usize> {
    if !frame.flow.protection.get(frame.pc)?.is_empty() {
        return None;
    }
    crate::block_flow::join(&frame.record, &frame.flow, frame.pc, limit, REGION_LIMIT,
        |pc| forward_step(frame, pc))
}

// The control proof and the live-in mask are identical for local folding
// and partial evaluation. Each supplies its own policy for merging values.
pub(crate) fn join_registers(
    a: &mut Activation, b: &Activation, live: &num_bigint::BigUint,
    mut merge: impl FnMut(usize, &Value, &Value) -> Option<Value>,
) -> Option<()> {
    if !std::rc::Rc::ptr_eq(&a.identity, &b.identity) || a.pc != b.pc
        || a.handled != b.handled || a.exception_contexts != b.exception_contexts
        || a.inherited_exception != b.inherited_exception || a.fresh_split != b.fresh_split
        || a.registers.len() != b.registers.len()
    {
        return None;
    }
    for (index, register) in a.registers.iter_mut().enumerate() {
        *register = if live.bit(index as u64) {
            merge(index, register, &b.registers[index])?
        } else {
            Value::Nil
        };
    }
    a.visits.merge_max(&b.visits);
    Some(())
}

struct Predicate<'a> {
    original: &'a Value,
    test: &'a Value,
    nil_test: bool,
    yes_pc: usize,
    no_pc: usize,
}

struct ForwardRegion {
    visits: u64,
}

// A conditional store may select an existing String reference or nil.
// Keep the selection lazy: an expression in one arm can require the
// non-nil refinement of the outer guard.
fn field_value(m: &Machine, test: &Value, left: &Value, right: &Value) -> Option<Value> {
    if (left == &Value::Nil || right == &Value::Nil)
        && [left, right].iter().all(|v| expr::types(v).is_some_and(|t| t.subset(Types::OPTIONAL_BYTES)))
    {
        return m.expressions.borrow_mut().select(test.clone(), left.clone(), right.clone()).ok();
    }
    merge_value(m, test, left, right)
}

// Only replace the values of existing receiver slots. The full State
// comparison below still checks shape, presence, aliases and other writes.
fn join_fields(m: &Machine, test: &Value, yes: &mut Machine, no: &Machine) -> Option<Vec<(Value, Value, Value)>> {
    let mut stores = Vec::new();
    if yes.state == m.state && no.state == m.state {
        return Some(stores);
    }
    let receiver = &m.stack.last()?.receiver;
    let before = m.state.object(receiver).ok()?;
    if before.kind != "Instance" { return None; }
    let a = yes.state.object(receiver).ok()?;
    let b = no.state.object(receiver).ok()?;
    if !a.ivars.keys().eq(before.ivars.keys()) || !b.ivars.keys().eq(before.ivars.keys()) {
        return None;
    }
    let restore = |arm: &Machine| {
        arm.state.update(receiver, |object| object.ivars = before.ivars.clone()).ok()
    };
    if restore(yes)? != m.state || restore(no)? != m.state { return None; }
    let mut fields = before.ivars.clone();
    for (key, value) in &mut fields {
        if &a.ivars[key] != value || &b.ivars[key] != value {
            *value = field_value(m, test, &a.ivars[key], &b.ivars[key])?;
            // An assignment can also be the result of the conditional.
            stores.push((a.ivars[key].clone(), b.ivars[key].clone(), value.clone()));
        }
    }
    yes.state = m.state.update(receiver, |object| object.ivars = fields).ok()?;
    Some(stores)
}

impl ForwardRegion {
    fn run(&mut self, mut m: Machine, stop: usize) -> Option<Machine> {
        loop {
            let frame = m.stack.last()?;
            if frame.pc == stop {
                return Some(m);
            }
            if frame.pc > stop || self.visits >= REGION_LIMIT as u64 {
                return None;
            }
            let ins = &frame.record.instructions[frame.pc];
            if crate::flow::conditional(&ins.op) {
                let original = m.resolve(frame.registers.get(*ins.args.first()? as usize)?);
                let nil_test = ins.op == JumpNil;
                let known = if nil_test { original.nil_known() } else { original.truth_known() };
                if known.is_none() {
                    let join = forward_join(frame, stop)?;
                    let target = frame.flow.targets[frame.pc]?;
                    let fallthrough = frame.pc + 1;
                    let (yes_pc, no_pc) = if ins.op == JumpNot {
                        (fallthrough, target)
                    } else {
                        (target, fallthrough)
                    };
                    let test = crate::symbolic::condition(&m, &original, nil_test);
                    self.visits += 1;
                    m.begin_instruction().ok()?;
                    if let Some(truth) = crate::branch_facts::known(&m, &test) {
                        m.stack.last_mut()?.pc = if truth { yes_pc } else { no_pc };
                    } else {
                        let predicate = Predicate { original: &original, test: &test, nil_test, yes_pc, no_pc };
                        m = self.merge(&m, predicate, join)?;
                    }
                    continue;
                }
            }
            let frame_id = frame.frame.clone();
            let flow = frame.flow.clone();
            let pc = frame.pc;
            let before = m.nested_analysis_visits;
            self.visits += 1;
            let step = m.step();
            self.visits += m.nested_analysis_visits - before;
            if !matches!(step, Ok(Step::Continue)) || self.visits > REGION_LIMIT as u64
                || !m.stack.last().is_some_and(|frame| frame.frame == frame_id
                    && flow.normal[pc].contains(&frame.pc))
            {
                return None;
            }
        }
    }

    fn merge(&mut self, m: &Machine, predicate: Predicate<'_>, stop: usize) -> Option<Machine> {
        let frame = m.stack.last()?;
        let live = m.register_liveness(frame)?;
        let spilled = m.state.object(&frame.frame).ok()?.data.clone();
        let mut arm = |pc: usize, truth| {
            let mut branch = m.clone();
            refine(&mut branch, predicate.original, predicate.test, predicate.nil_test, truth);
            let aliases = branch.state.aliases.clone();
            let assumptions = branch.state.assumptions.clone();
            let original: Vec<_> = frame.registers.iter().map(|v| branch.resolve(v)).collect();
            branch.stack.last_mut()?.pc = pc;
            let mut branch = self.run(branch, stop)?;
            if branch.state.aliases != aliases
                || branch.state.assumptions != assumptions
                || branch.effects != m.effects
                || branch.types != m.types
            {
                return None;
            }
            branch.resolve_registers().ok()?;
            branch.state.aliases = m.state.aliases.clone();
            branch.state.assumptions = m.state.assumptions.clone();
            branch.state = branch.state.replace_data(&frame.frame, spilled.clone()).ok()?;
            crate::control_context::normalize(branch.stack.last_mut()?);
            Some((branch, original))
        };
        let (mut yes, yes_original) = arm(predicate.yes_pc, true)?;
        let (no, no_original) = arm(predicate.no_pc, false)?;
        let stores = join_fields(m, predicate.test, &mut yes, &no)?;
        let a = yes.stack.last_mut()?;
        let b = no.stack.last()?;
        join_registers(a, b, &live.before[stop], |index, left, right| {
            if left == &yes_original[index] && right == &no_original[index] {
                Some(frame.registers[index].clone())
            } else if let Some((_, _, stored)) = stores.iter().find(|(x, y, _)| x == left && y == right) {
                Some(stored.clone())
            } else {
                merge_value(m, predicate.test, left, right)
            }
        })?;
        yes.counts.instructions = yes.counts.instructions.max(no.counts.instructions);
        Some(yes)
    }
}
