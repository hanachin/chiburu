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
            EditPredicate | GetIndex | Add | Subtract | Multiply | Divide | Equal | Less | LessEqual | Greater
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
) -> Option<(BigUint, BigUint)> {
    captures(records, record, vec![(record, 0)])
}

// Only closures constructed before a loop can hold a reference to a
// register before the first read within its body.
pub(crate) fn captured_before(
    records: &im_rc::HashMap<u64, Rc<Record>>, record: &Record, pc: usize,
) -> Option<BigUint> {
    let mut pending = Vec::new();
    for ins in &record.instructions[..pc] {
        if matches!(ins.op, Block | Lambda) {
            let child = record.children.get(usize::try_from(*ins.args.get(1)?).ok()?)?;
            pending.push((records.get(child)?.as_ref(), 1));
        }
    }
    Some(captures(records, record, pending)?.0)
}

fn captures<'a>(
    records: &'a im_rc::HashMap<u64, Rc<Record>>, record: &Record, mut pending: Vec<(&'a Record, i64)>,
) -> Option<(BigUint, BigUint)> {
    let mut assigned = BigUint::default();
    let mut keep = mask(record.nregs.min(1));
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
                    if ins.op == SetUpvar { assigned.set_bit(slot as u64, true); }
                }
            }
        }
        for child in &body.children {
            pending.push((records.get(child)?.as_ref(), depth + 1));
        }
    }
    Some((keep, assigned))
}

#[derive(Clone, Debug)]
pub(crate) struct Liveness {
    pub(crate) captured: BigUint,
    pub(crate) assigned_by_child: BigUint,
    pub(crate) observations: std::cell::RefCell<std::collections::HashMap<(usize, usize), crate::continuation_demand::observations::Demand>>,
    pub(crate) stores: std::cell::OnceCell<crate::continuation_demand::Stores>,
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
    let mut pending = Vec::new();
    let direct = |pc: usize| {
        let row = &record.instructions[pc];
        row.core_fixed.is_none() && row.core_operation.is_none() && flow.protection[pc].is_empty()
    };
    for (pc, ins) in record.instructions.iter().enumerate() {
        if ins.op == SetIvar && direct(pc) {
            writes[pc] = ins.args.get(1).and_then(|index| usize::try_from(*index).ok());
            if writes[pc].is_some() { pending.push(pc); }
        }
    }
    if pending.is_empty() { return writes; }
    let Some(pred) = flow.predecessors() else { return writes };
    // Least fixed point. A cycle cannot prove its own overwrite, but
    // instruction order does not matter for jumps to an earlier store.
    while let Some(next) = pending.pop() {
        let field = writes[next];
        for &pc in &pred[next] {
            if writes[pc].is_some() || !direct(pc) { continue; }
            let op = &record.instructions[pc].op;
            if (crate::register_spans::pure(op) || matches!(op, Jump | JumpIf | JumpNot | JumpNil))
                && flow.normal[pc].iter().all(|&i| writes.get(i) == Some(&field))
            {
                writes[pc] = field;
                pending.push(pc);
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
    let (kept, assigned_by_child) = capture_slots(records, record)?;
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
            return Some(Liveness { observations: Default::default(), stores: Default::default(), captured: kept, assigned_by_child, before: live, after, at_join,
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

// Capture liveness normally keeps a local at every PC. An iteration
// can instead create a fresh object and then pass a block reading it.
// Prove the incoming value dead on *all* paths, including a zero-trip
// exit. A block created outside the loop could observe the old value
// through a call. Inside, treat each block creation as a read. The
// loop's ordinary exit projection still has to rule out escaping cells.
fn overwritten_capture(record: &Record, flow: &Flow, header: usize, backedge: usize, slot: usize) -> bool {
    if !record.catch_handlers.is_empty() || record.instructions.iter().enumerate().any(|(pc, row)| {
        row.op == Lambda || row.op == Block && (!(header..backedge).contains(&pc)
            || !matches!(record.instructions[pc + 1].op, SendBlock | SendSelfBlock))
    }) { return false; }
    let mut pending = vec![header];
    let mut seen = HashSet::new();
    while let Some(pc) = pending.pop() {
        if pc >= record.instructions.len() || !seen.insert(pc) { continue; }
        let row = &record.instructions[pc];
        let (uses, defs) = operands(row, record.nregs);
        if matches!(row.op, Block | Lambda) || uses.bit(slot as u64) { return false; }
        if !defs.bit(slot as u64) { pending.extend(flow.unwind[pc].iter().copied()); }
        pending.extend(flow.exceptional[pc].iter().copied());
    }
    true
}

pub(crate) fn loop_slots(
    record: &Record, flow: &Flow, live: &Liveness, header: usize, backedge: usize,
) -> Vec<usize> {
    let all = mask(record.nregs);
    let writes = record.instructions[header..backedge].iter().fold(BigUint::default(), |mut written, row| {
        written |= effects(row, record.nregs, &all).1;
        written
    });
    // Handler edges can read values that are dead on normal paths.
    // A child block can assign a local without a store in this frame.
    let carried = &live.at_join[header] & (writes | &live.assigned_by_child);
    (1..record.nregs).filter(|&slot| carried.bit(slot as u64)
        && (!live.captured.bit(slot as u64) || live.assigned_by_child.bit(slot as u64)
            || !overwritten_capture(record, flow, header, backedge, slot))).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn capture_must_be_replaced_before_block_creation_and_on_every_read_path() {
        let mut record: Record = serde_json::from_value(json!({
            "id": 1, "nregs": 5, "ilen": 6, "symbols": ["each"],
            "instructions": [
                {"pc": 0, "op": "JMPIF", "args": [1, 4]},
                {"pc": 1, "op": "MOVE", "args": [2, 1]},
                {"pc": 2, "op": "BLOCK", "args": [4, 0]},
                {"pc": 3, "op": "SENDB", "args": [3, 0, 0]},
                {"pc": 4, "op": "JMP", "args": [-5]},
                {"pc": 5, "op": "RETURN", "args": [1]}
            ]
        })).unwrap();
        let dead = |r: &Record| overwritten_capture(r, &Flow::decode(r), 0, 4, 2);
        assert!(dead(&record));
        record.instructions[5].args = Rc::from([2]);
        assert!(!dead(&record)); // exit before the first iteration
        record.instructions[5].args = Rc::from([1]);
        record.instructions[0].args = Rc::from([1, 1]);
        assert!(!dead(&record)); // skip the assignment and invoke the block
        record.instructions[0].args = Rc::from([1, 4]);
        record.instructions[1].args = Rc::from([2, 2]);
        assert!(!dead(&record)); // direct read before the write
    }

    #[test]
    fn a_backward_jump_can_prove_a_store_but_a_cycle_cannot() {
        let mut record: Record = serde_json::from_value(json!({
            "id": 1, "nregs": 3, "ilen": 4, "symbols": ["@a"],
            "instructions": [
                {"pc": 0, "op": "JMP", "args": [1]},
                {"pc": 1, "op": "SETIV", "args": [2, 0]},
                {"pc": 2, "op": "JMPIF", "args": [1, -2]},
                {"pc": 3, "op": "JMP", "args": [-3]}
            ]
        })).unwrap();
        let first = |r: &Record| overwritten_fields(r, &Flow::decode(r))[0];
        assert_eq!(first(&record), Some(0));
        record.instructions[3].args = Rc::from([-2]);
        assert_eq!(first(&record), None);
    }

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
    fn a_later_capture_does_not_appear_at_an_earlier_loop_header() {
        let parent: Record = serde_json::from_value(json!({
            "id": 1, "nregs": 5, "nlocals": 4, "ilen": 3, "children": [2,3],
            "instructions": [
                {"pc": 0, "op": "BLOCK", "args": [4, 0]},
                {"pc": 1, "op": "BLOCK", "args": [4, 1]},
                {"pc": 2, "op": "RETNIL"}
            ]
        })).unwrap();
        let records = [2,3].into_iter().map(|id| {
            let block: Record = serde_json::from_value(json!({
                "id": id, "nregs": 2, "ilen": 2, "instructions": [
                    {"pc": 0, "op": "GETUPVAR", "args": [1, id, 0]},
                    {"pc": 1, "op": "RETURN", "args": [1]}
                ]
            })).unwrap();
            (block.id, Rc::new(block))
        }).collect();
        let earlier = captured_before(&records, &parent, 1).unwrap();
        assert!(earlier.bit(2));
        assert!(!earlier.bit(3));
        assert!(captured_before(&records, &parent, 2).unwrap().bit(3));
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
