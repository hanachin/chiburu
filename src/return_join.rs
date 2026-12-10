//! Prove that both sides of a forward branch return the same value and state.
use crate::{
    expr::{self, Types},
    machine::{Activation, Completion, Machine, Step},
    opcode::Opcode::{self, *},
    value::Value,
};

const ARM_LIMIT: usize = 32;

fn returned(op: &Opcode) -> bool {
    matches!(
        op,
        Return | ReturnNil | ReturnTrue | ReturnFalse | ReturnSelf
    )
}

fn fast_return(frame: &Activation, pc: usize, remaining: usize) -> Option<usize> {
    if remaining == 0 {
        return None;
    }
    let op = &frame.record.instructions.get(pc)?.op;
    if returned(op) {
        return Some(pc);
    }
    if !crate::register_spans::pure(op) && !crate::flow::conditional(op) {
        return None;
    }
    frame.flow.normal[pc]
        .iter()
        .filter(|&&next| next > pc)
        .find_map(|&next| fast_return(frame, next, remaining - 1))
}

fn reaches(frame: &Activation, pc: usize, target: usize, remaining: usize) -> bool {
    if pc == target {
        return true;
    }
    if pc > target || remaining == 0 {
        return false;
    }
    let op = &frame.record.instructions[pc].op;
    if !(crate::register_spans::pure(op)
        || matches!(
            op,
            Array
                | ArrayConcat
                | Send
                | SendZero
                | SendSelf
                | SendSelfZero
                | Jump
                | JumpIf
                | JumpNot
                | JumpNil
        ))
    {
        return false;
    }
    frame.flow.normal[pc]
        .iter()
        .any(|&next| next > pc && reaches(frame, next, target, remaining - 1))
}

fn permitted(frame: &Activation, op: &Opcode) -> bool {
    if matches!(op, Send | SendZero) {
        let ins = &frame.record.instructions[frame.pc];
        return ins
            .args
            .get(1)
            .and_then(|&i| frame.record.symbols.get(i as usize))
            .is_some_and(|name| {
                matches!(name.as_str(), "==" | "!=" | "respond_to?" | "nil?" | "!")
            });
    }
    crate::register_spans::pure(op)
        || matches!(
            op,
            Array
                | ArrayConcat
                | Enter
                | SendSelf
                | SendSelfZero
                | Jump
                | JumpIf
                | JumpNot
                | JumpNil
        )
        || returned(op)
}

fn run(
    entry: &Machine,
    start: usize,
    target: usize,
    original: &Value,
    test: &Value,
    nil_test: bool,
    truth: bool,
    visits: &mut u64,
) -> Option<Value> {
    let mut m = entry.clone();
    crate::symbolic::refine(&mut m, original, test, nil_test, truth);
    let base = m.stack.len();
    let a = m.stack.last_mut()?;
    let frame = a.frame.clone();
    a.pc = start;
    let aliases = m.state.aliases.clone();
    let assumptions = m.state.assumptions.clone();
    let spilled = m.state.object(&frame).ok()?.data.clone();
    for _ in 0..ARM_LIMIT {
        let active = m.stack.last()?;
        let pc = active.pc;
        let op = &active.record.instructions.get(pc)?.op;
        if !permitted(active, op) || (m.stack.len() == base && returned(op) && pc != target) {
            return None;
        }
        let source_call = matches!(op, SendSelf | SendSelfZero);
        let getters = m.inlined_getters;
        let nested = m.nested_analysis_visits;
        let step = m.step();
        *visits += 1 + (m.nested_analysis_visits - nested);
        match step.ok()? {
            Step::Continue
                if m.stack.last()?.pc > pc && (!source_call || m.inlined_getters > getters) => {}
            Step::Call(call)
                if call.closure == Value::Nil
                    && call.block == Value::Nil
                    && call.keywords.is_empty()
                    && m.records.get(&call.rid).is_some_and(|record| {
                        record.children.is_empty() && record.catch_handlers.is_empty()
                    }) =>
            {
                if let Ok(value) = crate::pure_summaries::result(&mut m, &call, visits) {
                    m.reload().ok()?;
                    let caller = m.stack.last_mut()?;
                    caller.registers[call.destination] = value;
                    caller.pc += 1;
                } else {
                    m.enter_for(call, "return join probe").ok()?;
                }
            }
            Step::Complete(Completion::Control(Value::Transfer {
                kind,
                value,
                target,
            })) if kind.as_ref() == "return" && *target == Value::Nil => {
                if m.stack.len() != base {
                    m.unwind(Completion::Return(*value)).ok()?;
                    continue;
                }
                if m.state.aliases != aliases
                    || m.state.assumptions != assumptions
                    || m.effects != entry.effects
                    || m.types != entry.types
                {
                    return None;
                }
                let mut refs = Vec::new();
                value.references(&mut refs);
                if refs.into_iter().any(|id| id >= entry.state.next_id) {
                    return None;
                }
                m.state = m.state.replace_data(&frame, spilled).ok()?;
                m.state.aliases = entry.state.aliases.clone();
                m.state.assumptions = entry.state.assumptions.clone();
                for id in entry.state.next_id..m.state.next_id {
                    m.state.heap.remove(&id);
                }
                m.state.next_id = entry.state.next_id;
                return (m.state == entry.state).then_some(*value);
            }
            _ => return None,
        }
    }
    None
}

pub(crate) fn probe(
    m: &Machine,
    original: &Value,
    test: &Value,
    nil_test: bool,
    yes: usize,
    no: usize,
) -> (Option<Value>, u64) {
    let Some(frame) = m.stack.last() else {
        return (None, 0);
    };
    if !m.rack_resources
        || !frame.record.catch_handlers.is_empty()
        || yes <= frame.pc
        || no <= frame.pc
        || expr::types(original) != Some(Types::OPTIONAL_BYTES)
        || crate::branch_facts::field(&m.expressions.borrow(), original).is_none()
    {
        return (None, 0);
    }
    let Some(target) = fast_return(frame, yes, 4)
        .filter(|&target| reaches(frame, no, target, 12))
        .or_else(|| fast_return(frame, no, 4).filter(|&target| reaches(frame, yes, target, 12)))
    else {
        return (None, 0);
    };
    if frame
        .visits
        .visited()
        .any(|pc| matches!(frame.record.instructions[pc].op, Block | Lambda))
    {
        return (None, 0);
    }
    let first_expression = m.expressions.borrow().nodes.len();
    let mut visits = 0;
    let yes = run(m, yes, target, original, test, nil_test, true, &mut visits);
    let Some(value) = yes else {
        return (None, visits);
    };
    // Require an entry value or immediate. A residual expression made while
    // probing can reference allocations that the probe has just discarded.
    if matches!(&value, Value::Dynamic { id, .. } if id.0 as usize >= first_expression) {
        return (None, visits);
    }
    let no = run(m, no, target, original, test, nil_test, false, &mut visits);
    ((no == Some(value.clone())).then_some(value), visits)
}
