//! What part of a register can the continuation observe? A result can pass
//! through copies, branches and several ordinary returns. Effects and captures
//! that read the value require its exact identity. This is a property of the
//! source, not of the first execution to reach the instruction.
use crate::{
    frame_liveness::{self, Liveness}, ids::NodeId, machine::{Activation, Machine, ReturnTo},
    opcode::Opcode::*, value::Value,
};
use std::collections::HashSet;

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub(crate) struct Demand(u8);
const TRUTH: u8 = 1;
const NIL: u8 = 2;
const RETURNED: u8 = 4;
const EXACT: u8 = 8;

impl Demand {
    // Build just the demanded slice of the def-use graph. Each node is a
    // union of its users' requirements so the union of reachable leaves is
    // also the least fixed point in a cycle. Cache the symbolic return bit,
    // never the concrete requirements of one particular caller.
    fn local(a: &Activation, live: &Liveness, start: usize, reg: usize) -> Self {
        let key = (start, reg);
        if let Some(d) = live.observations.borrow().get(&key) { return *d; }
        let mut seen = HashSet::new();
        let mut todo = vec![key];
        let mut bits = 0;
        while let Some((pc, r)) = todo.pop() {
            if !seen.insert((pc, r)) { continue; }
            if seen.len() > 256 || live.captured.bit(r as u64) { bits = EXACT; break; }
            let Some(row) = a.record.instructions.get(pc) else { bits = EXACT; break };
            if !live.at_join[pc].bit(r as u64) { continue; }
            if row.core_fixed.is_some() || row.core_operation.is_some() || row.aot_jump_target.is_some() {
                bits = EXACT; break;
            }
            let (reads, writes) = frame_liveness::operands(row, a.record.nregs);
            if reads.bit(r as u64) {
                match row.op {
                    JumpNil => bits |= NIL,
                    JumpIf | JumpNot => bits |= TRUTH,
                    Return => bits |= RETURNED,
                    Move if row.args.len() >= 2 && row.args[1] == r as i64
                        && (0..a.record.nregs as i64).contains(&row.args[0]) => {
                        todo.extend(a.flow.unwind[pc].iter().map(|&next| (next, row.args[0] as usize)));
                    }
                    _ => { bits = EXACT; break; }
                }
            }
            if !writes.bit(r as u64) {
                todo.extend(a.flow.unwind[pc].iter().map(|&next| (next, r)));
            }
            // A raising instruction need not have committed its destination.
            todo.extend(a.flow.exceptional[pc].iter().map(|&next| (next, r)));
        }
        let result = Self(bits);
        live.observations.borrow_mut().insert(key, result);
        result
    }

    pub(crate) fn caller(m: &Machine, base: usize) -> Self {
        let mut bits = 0;
        for child in (base.max(1)..m.stack.len()).rev() {
            let frame = &m.stack[child];
            let a = &m.stack[child - 1];
            let Some(dst) = frame.destination else { break };
            if frame.return_to != ReturnTo::Caller || dst >= a.record.nregs
                || !a.record.catch_handlers.is_empty() || !a.flow.valid || !a.flow.context_known
                || !a.record.instructions.get(a.pc).is_some_and(|row| matches!(row.op,
                    Send | SendZero | SendSelf | SendSelfZero | SendBlock | SendSelfBlock | Super | BlockCall))
            { break; }
            let Some(live) = m.register_liveness(a) else { break };
            let need = Self::local(a, &live, a.pc + 1, dst).0;
            bits |= need & !RETURNED;
            if need & RETURNED == 0 { return Self(bits); }
        }
        Self(EXACT)
    }

    // Canonical representatives must not refine a dynamic alias on behalf
    // of a different input. Use only inert immediate values.
    pub(crate) fn representative(self, value: &Value) -> Option<Value> {
        if self.0 & (EXACT | RETURNED) != 0 { return None; }
        if self.0 & NIL != 0 && value.nil_known()? { return Some(Value::Nil); }
        if self.0 & TRUTH != 0 { return Some(Value::Bool(value.truth_known()?)); }
        Some(if self.0 & NIL != 0 { Value::Bool(true) } else { Value::Nil })
    }
}

// Compute common observation columns before projecting the heaps. Only use
// them in candidate machines. A failed residual proof keeps every original
// register, effect and expression on its own edge.
pub(crate) fn columns(inputs: &[(NodeId, Machine)]) -> Vec<(usize, Value)> {
    let first = &inputs[0].1;
    let a = first.stack.last().unwrap();
    let mut result = vec![];
    if inputs.len() < 2 || first.source_loop.is_some() || first.iterator_return.is_some()
        || first.region_materializations.is_some() || first.pure_array_callback
        || first.native_frame.is_some() || !a.record.catch_handlers.is_empty()
        || !a.flow.valid || !a.flow.context_known { return result; }
    let Some(live) = first.register_liveness(a) else { return result };
    for (r, v) in a.registers.iter().enumerate() {
        if !live.at_join[a.pc].bit(r as u64) || live.captured.bit(r as u64) { continue; }
        if inputs[1..].iter().all(|(_, m)| &m.stack.last().unwrap().registers[r] == v) { continue; }
        let d = Demand::local(a, &live, a.pc, r);
        // Forwarded results can have different consumers on different
        // stacks. Resolve those at each return, not at this local meeting.
        let Some(rep) = d.representative(&first.resolve(v)) else { continue };
        if inputs[1..].iter().all(|(_, m)| d.representative(&m.resolve(&m.stack.last().unwrap().registers[r])).as_ref() == Some(&rep)) {
            result.push((r, rep));
        }
    }
    result
}
