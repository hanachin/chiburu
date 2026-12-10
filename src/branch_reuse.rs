//! Re-evaluate forward branches against this activation, never a prior path.
use crate::{builtins::Failure, flow::{Flow, Instruction}, machine::{Activation, Machine}, opcode::Opcode, value::Value};

#[derive(Clone, Debug)]
pub(crate) enum Branch {
    Always(usize),
    Test { register: usize, nil: bool, invert: bool, target: usize },
}

impl Branch {
    pub(crate) fn decode(row: &Instruction, pc: usize, flow: &Flow, nregs: usize) -> Option<Self> {
        use Opcode::*;
        if !matches!(row.op, Jump | JumpIf | JumpNot | JumpNil) { return None; }
        let target = flow.targets.get(pc).copied().flatten().filter(|&target| target > pc)?;
        if row.op == Jump { return Some(Self::Always(target)); }
        let register = usize::try_from(*row.args.first()?).ok().filter(|&reg| reg < nregs)?;
        Some(Self::Test { register, nil: row.op == JumpNil, invert: row.op == JumpNot, target })
    }

    pub(crate) fn observe(&self, m: &Machine, pc: usize, destination: usize) {
        if let Self::Test { invert, target, .. } = self {
            if *target != pc + 1 {
                let outcome = (destination == *target) != *invert;
                crate::observed_shapes::guard(m, (m.stack.last().unwrap().record.id, pc), Some(outcome));
            }
        }
    }

    pub(crate) fn destination(&self, read: impl Fn(usize) -> Option<Value>, pc: usize) -> Option<usize> {
        match self {
            Self::Always(target) => Some(*target),
            Self::Test { register, nil, invert, target } => {
                let value = read(*register)?;
                let decision = if *nil { value.nil_known() } else { value.truth_known() }?;
                Some(if decision != *invert { *target } else { pc + 1 })
            }
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Continuation {
    Direct,
    General,
    ForwardJump,
    Handler,
}

pub(crate) fn adjacent(
    m: &Machine, origin: (u64, usize), depth: usize, stop: Option<usize>,
) -> Option<&Activation> {
    adjacent_in_protection(m, origin, depth, stop)
        .filter(|frame| frame.exception_contexts.is_empty() && frame.handled.is_empty())
}

/// A successfully admitted activation can continue inside the same protected interval.
pub(crate) fn adjacent_in_protection(
    m: &Machine, origin: (u64, usize), depth: usize, stop: Option<usize>,
) -> Option<&Activation> {
    let frame = m.stack.last()?;
    let pc = frame.pc;
    if !m.source_transfers_enabled || m.stack.len() != depth || frame.record.id != origin.0
        || pc != origin.1 + 1 || stop.is_some_and(|cut| cut <= pc) || !frame.flow.valid
        || !m.effects.is_empty() || m.handler_arrival.is_some()
        || frame.fresh_split.is_some()
        || frame.flow.protection.get(pc) != frame.flow.protection.get(origin.1)
    {
        return None;
    }
    Some(frame)
}

/// Continue a successful source instruction through an adjacent known branch.
/// Leave unknown guards and continuation cuts to the queue.
pub(crate) fn finish(
    m: &mut Machine, origin: (u64, usize), depth: usize, stop: Option<usize>,
    general: bool, forward_jumps: bool,
) -> Result<Option<Continuation>, Failure> {
    let Some(frame) = adjacent_in_protection(m, origin, depth, stop) else { return Ok(None) };
    let in_handler = !frame.exception_contexts.is_empty() || !frame.handled.is_empty();
    let pc = frame.pc;
    let Some(row) = frame.record.instructions.get(pc) else { return Ok(None) };
    if row.core_fixed.is_some() || row.core_operation.is_some() || row.aot_jump_target.is_some() {
        return Ok(None);
    }
    let Some(branch) = Branch::decode(row, pc, &frame.flow, frame.registers.len()) else { return Ok(None) };
    let Some(destination) = branch.destination(|slot| frame.registers.get(slot).map(|value| m.resolve(value)), pc)
        else { return Ok(None) };
    use Opcode::*;
    let before_cut = stop.is_none_or(|stop| stop > destination);
    let Some(next) = frame.record.instructions.get(destination) else { return Ok(None) };
    let continuation = if in_handler {
        let enabled = match branch { Branch::Test { .. } => general, Branch::Always(_) => forward_jumps };
        if !enabled || !before_cut || frame.flow.protection[destination] != frame.flow.protection[pc] {
            return Ok(None);
        }
        // prepare_instruction updates the active handler at the jump. Return to
        // the queue at its destination so pending catches and joins still run.
        Continuation::Handler
    } else if matches!(next.op, Send | SendZero | SendSelf | SendSelfZero | SendBlock | SendSelfBlock | Super)
        || before_cut && matches!(next.op, Return | ReturnNil | ReturnTrue | ReturnFalse | ReturnSelf)
    {
        Continuation::Direct
    } else if forward_jumps && matches!(branch, Branch::Always(_)) && before_cut {
        // The queue rechecks the destination, including its handler protection.
        Continuation::ForwardJump
    } else if general && matches!(branch, Branch::Test { .. }) && before_cut
        && frame.flow.protection[destination] == frame.flow.protection[pc]
    {
        // Run the destination through the normal queue, including any transfer.
        Continuation::General
    } else {
        return Ok(None);
    };
    branch.observe(m, pc, destination);
    m.resolve_registers()?;
    m.prepare_instruction()?;
    m.stack.last_mut().unwrap().pc = destination;
    Ok(Some(continuation))
}
