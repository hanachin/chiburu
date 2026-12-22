//! Backward register liveness. Exceptional edges keep the old destination.
use crate::{
    flow::{Flow, Instruction, Record},
    opcode::Opcode::*,
    value::Value,
};
use num_bigint::BigUint;
use std::{collections::HashSet, rc::Rc};

fn mask(count: usize) -> BigUint {
    (BigUint::from(1u8) << count) - 1u8
}

/// Registers whose contents can be observed by a single instruction.
/// Unknown opcodes conservatively consume the entire frame.
pub(crate) fn operands(ins: &Instruction, count: usize) -> (BigUint, BigUint) {
    effects(ins, count, &mask(count))
}

fn effects(ins: &Instruction, count: usize, all: &BigUint) -> (BigUint, BigUint) {
    let slot = |at| ins.args.get(at).and_then(|&n| usize::try_from(n).ok());
    let range = |start: usize, width: usize| {
        (start.checked_add(width)? <= count).then(|| mask(width) << start)
    };
    let bit = |start| range(start, 1);
    let empty = BigUint::default;
    let compute = || -> Option<(BigUint, BigUint)> {
        let a = || slot(0);
        let dest = || bit(a()?);
        Some(match &ins.op {
            Nop | Jump | JumpUnwind | ReturnNil | ReturnTrue | ReturnFalse | Stop => (empty(), empty()),
            ReturnSelf => (bit(0)?, empty()),
            TargetDef => (empty(), dest()?),
            SingletonDef | SingletonClass | ClassExec | DeclareModule => (dest()?, dest()?),
            DeclareClass => (range(a()?, 2)?, dest()?),
            SetQualifiedConstant => (range(a()?, 2)?, empty()),
            Alias | Undef => (empty(), empty()),
            ArrayPost => (dest()?, range(a()?, slot(2)?.checked_add(1)?)?),
            Move | ArrayRef | GetIndexZero => (bit(slot(1)?)?, dest()?),
            op if crate::register_spans::pure(op) => (empty(), dest()?),
            Block | Lambda | GetIvar | GetUpvar | GetGlobal | Exception | GetConstant | GetClassVariable
            | ObjectClass | TargetClass | KeywordArg | KeywordPresent | BlockPush => (empty(), dest()?),
            JumpIf | JumpNot | JumpNil | SetIvar | SetUpvar | SetGlobal | SetConstant | SetClassVariable | Return | ReturnBlock | Break
            | RaiseIf | MatchError => (dest()?, empty()),
            GetQualifiedConstant | Intern | ArraySplat | AddImmediate | SubtractImmediate
            | AddImmediateLocal | SubtractImmediateLocal => (dest()?, dest()?),
            GetIndex | Add | Subtract | Multiply | Divide | Equal | Less | LessEqual | Greater
            | GreaterEqual | RangeInclusive | RangeExclusive | ArrayConcat | StringConcat => {
                (range(a()?, 2)?, dest()?)
            }
            HashConcat => (range(a()?, 2)?, empty()),
            HashAdd => (range(a()?, slot(1)?.checked_mul(2)?.checked_add(1)?)?, empty()),
            SetIndex => (range(a()?, 3)?, dest()?),
            Array => (range(a()?, slot(1)?)?, dest()?),
            Array2 => (range(slot(1)?, slot(2)?)?, dest()?),
            ArrayPush | BlockCall => (range(a()?, slot(1)?.checked_add(1)?)?, dest()?),
            Hash => (range(a()?, slot(1)?.checked_mul(2)?)?, dest()?),
            Rescue => {
                let target = bit(slot(1)?)?;
                (dest()? | &target, target)
            }
            Super => (all.clone(), dest()?),
            Send | SendZero | SendBlock | SendSelf | SendSelfZero | SendSelfBlock => {
                let encoded = if matches!(ins.op, SendZero | SendSelfZero) { 0 } else { slot(2)? };
                if encoded > 255 {
                    return None;
                }
                let positional = encoded & 15;
                let keywords = encoded >> 4;
                let positional = if positional == 15 { 1 } else { positional };
                let keywords = if keywords == 15 { 1 } else { 2 * keywords };
                let block = usize::from(matches!(ins.op, SendBlock | SendSelfBlock));
                let implicit = matches!(ins.op, SendSelf | SendSelfZero | SendSelfBlock);
                let start = a()?.checked_add(usize::from(implicit))?;
                let width = usize::from(!implicit) + positional + keywords + block;
                (bit(0)? | range(start, width)?, dest()?)
            }
            _ => return None,
        })
    };
    compute().unwrap_or_else(|| (all.clone(), empty()))
}

fn capture_slots(
    records: &im_rc::HashMap<u64, Rc<Record>>,
    record: &Record,
) -> Option<BigUint> {
    let mut keep = mask(record.nregs.min(1));
    let mut pending = vec![(record, 0)];
    let mut seen = HashSet::new();
    while let Some((body, depth)) = pending.pop() {
        if depth > 255 {
            return None;
        }
        if !seen.insert((body.id, depth)) {
            continue;
        }
        if depth != 0 {
            for ins in &body.instructions {
                if let (ArgumentArray, [_, spec]) = (&ins.op, ins.args.as_ref()) {
                    if spec & 15 == depth {
                        let last = 1 + ((spec >> 11) & 63) + ((spec >> 10) & 1)
                            + ((spec >> 5) & 31) + ((spec >> 4) & 1);
                        if usize::try_from(last).ok()? >= record.nregs {
                            return None;
                        }
                        keep |= mask(last as usize) << 1;
                    }
                }
                let captured = match (&ins.op, ins.args.as_ref()) {
                    (GetUpvar | SetUpvar, [_, slot, level]) if *level == depth - 1 => Some(*slot),
                    (BlockPush, [_, spec]) if spec & 15 == depth => Some(
                        1 + ((spec >> 11) & 63) + ((spec >> 10) & 1)
                            + ((spec >> 5) & 31) + ((spec >> 4) & 1),
                    ),
                    (Unknown(_), _) => return None,
                    _ => None,
                };
                if let Some(slot) = captured {
                    let slot = usize::try_from(slot).ok()?;
                    if slot >= record.nregs {
                        return None;
                    }
                    keep.set_bit(slot as u64, true);
                }
            }
        }
        for child in &body.children {
            pending.push((records.get(child)?.as_ref(), depth + 1));
        }
    }
    Some(keep)
}

#[derive(Clone, Debug)]
pub(crate) struct Liveness {
    pub(crate) captured: BigUint,
    pub(crate) overwritten: Vec<Option<usize>>,
    pub(crate) at_join: Vec<BigUint>,
    pub(crate) before: Vec<BigUint>,
    pub(crate) after: Vec<BigUint>,
}

/// The first observable instruction must replace the same receiver field on
/// every path. A call, a read, an unwind or an unproved back edge is a barrier.
/// Whether the write can raise or goes through a cell depends on the receiver
/// and is checked separately at the join.
fn overwritten_fields(record: &Record, flow: &Flow) -> Vec<Option<usize>> {
    let mut writes = vec![None; record.instructions.len()];
    for (pc, ins) in record.instructions.iter().enumerate().rev() {
        if ins.core_fixed.is_some() || ins.core_operation.is_some() || !flow.protection[pc].is_empty() {
            continue;
        }
        if ins.op == SetIvar {
            writes[pc] = ins.args.get(1).and_then(|index| usize::try_from(*index).ok());
        } else if crate::register_spans::pure(&ins.op) || matches!(ins.op, Jump | JumpIf | JumpNot | JumpNil) {
            let mut successors = flow.normal[pc].iter();
            let Some(first) = successors.next().and_then(|&next| writes[next]) else { continue };
            if successors.all(|&next| writes[next] == Some(first)) {
                writes[pc] = Some(first);
            }
        }
    }
    writes
}

pub(crate) fn analyze(
    records: &im_rc::HashMap<u64, Rc<Record>>,
    record: &Record,
    flow: &Flow,
) -> Option<Liveness> {
    if !flow.valid || !flow.context_known {
        return None;
    }
    let all = mask(record.nregs);
    let kept = capture_slots(records, record)?;
    let effects: Vec<_> = record.instructions.iter()
        .map(|ins| effects(ins, record.nregs, &all))
        .collect();
    let mut live = vec![kept.clone(); effects.len()];
    loop {
        let mut changed = false;
        for i in (0..live.len()).rev() {
            let (uses, defs) = &effects[i];
            let mut next = successors(&live, &flow.unwind[i]);
            let killed = &next & defs;
            next ^= killed;
            next |= successors(&live, &flow.exceptional[i]);
            next |= uses;
            next |= &kept;
            changed |= next != live[i];
            live[i] = next;
        }
        if !changed {
            let lexical = mask(record.nlocals.min(record.nregs));
            let at_join = live;
            let live: Vec<_> = at_join.iter().map(|v| v | &lexical).collect();
            let after = flow.unwind.iter().zip(&flow.exceptional).map(|(normal, exceptional)| {
                &kept | &lexical | successors(&live, normal) | successors(&live, exceptional)
            }).collect();
            return Some(Liveness { captured: kept, before: live, after, at_join,
                overwritten: overwritten_fields(record, flow) });
        }
    }
}

fn successors(live: &[BigUint], edges: &indexmap::IndexSet<usize>) -> BigUint {
    let mut result = BigUint::default();
    for &index in edges {
        result |= &live[index];
    }
    result
}

pub(crate) fn clear_dead(registers: &mut [Value], live: &BigUint) -> bool {
    let mut changed = false;
    for (index, register) in registers.iter_mut().enumerate() {
        if *register != Value::Nil && !live.bit(index as u64) {
            *register = Value::Nil;
            changed = true;
        }
    }
    changed
}

pub(crate) fn loop_slots(
    record: &Record, flow: &Flow, header: usize, backedge: usize,
) -> Vec<usize> {
    let all = mask(record.nregs);
    let writes = record.instructions[header..backedge].iter().fold(BigUint::default(), |mut written, row| {
        written |= effects(row, record.nregs, &all).1;
        written
    });
    // Recompute without the conservative requirement of retaining all
    // lexical slots. This is only applicable to a frame with no closures.
    let mut live = vec![BigUint::default(); record.instructions.len() + 1];
    loop {
        let mut changed = false;
        for pc in (header..record.instructions.len()).rev() {
            let (uses, defs) = effects(&record.instructions[pc], record.nregs, &all);
            let mut before = successors(&live, &flow.normal[pc]);
            let killed = &before & defs;
            before ^= killed;
            before |= uses;
            changed |= before != live[pc];
            live[pc] = before;
        }
        if !changed { break; }
    }
    let carried = &live[header] & writes;
    (1..record.nregs).filter(|slot| carried.bit(*slot as u64)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_a_mandatory_first_store_kills_the_previous_value() {
        let mut record: Record = serde_json::from_value(json!({
            "id": 1, "nregs": 3, "ilen": 5, "symbols": ["@a", "@b"],
            "instructions": [
                {"pc": 0, "op": "JMPIF", "args": [1, 2]},
                {"pc": 1, "op": "LOADNIL", "args": [2]},
                {"pc": 2, "op": "SETIV", "args": [2, 0]},
                {"pc": 3, "op": "SETIV", "args": [1, 0]},
                {"pc": 4, "op": "RETNIL"}
            ]
        })).unwrap();
        let first = |r: &Record| overwritten_fields(r, &Flow::decode(r))[0];
        assert_eq!(first(&record), Some(0));
        record.instructions[3].args = Rc::from([1, 1]);
        assert_eq!(first(&record), None);
        record.instructions[3].args = Rc::from([1, 0]);
        for op in [GetIvar, SendZero, ReturnNil] {
            record.instructions[1].op = op;
            record.instructions[1].args = Rc::from([2, 0]);
            assert_eq!(first(&record), None);
        }
    }

    #[test]
    fn join_keeps_slots_read_by_closures_and_exception_handlers() {
        let parent: Record = serde_json::from_value(json!({
            "id": 1, "nregs": 6, "nlocals": 5, "ilen": 3, "children": [2],
            "instructions": [
                {"pc": 0, "op": "SEND0", "args": [1, 0]},
                {"pc": 1, "op": "RETNIL"},
                {"pc": 2, "op": "RETURN", "args": [4]}
            ], "catch_handlers": [{"type": 0, "begin": 0, "end": 1, "target": 2}]
        })).unwrap();
        let child: Record = serde_json::from_value(json!({
            "id": 2, "nregs": 2, "ilen": 2, "instructions": [
                {"pc": 0, "op": "GETUPVAR", "args": [1, 2, 0]},
                {"pc": 1, "op": "RETURN", "args": [1]}
            ]
        })).unwrap();
        let records = [(child.id, Rc::new(child))].into_iter().collect();
        let live = analyze(&records, &parent, &Flow::decode(&parent)).unwrap();
        assert!(live.at_join[0].bit(4));
        assert!(!live.at_join[1].bit(4));
        assert!(live.at_join[1].bit(2));
        assert!(!live.at_join[1].bit(3));
        assert!(live.before[1].bit(3));
    }
}
