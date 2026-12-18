//! Share a projected body on its first pass when the differing integers
//! feed only the result. This proposes a signature. The usual projected
//! analysis still checks dispatch, arithmetic, effects, exits and aliases.
use super::{Argument, Column, Leaf, Machine, Row, Shape};
use crate::{flow::{self, Flow, Record}, integer_limits::IntegerDomain, opcode::Opcode::*};

// Each register tracks whether it may depend on a field and which formal
// parameters it may contain. At joins take the union along *every* path.
// Retain the formal bits only for arguments used exclusively for equality:
// the encoding of those strings can travel with their runtime headers.
const FIELD: u32 = 1 << 31;

fn output_fields(record: &Record, flow: &Flow) -> Option<u32> {
    if !flow.valid || !record.catch_handlers.is_empty() || !record.children.is_empty()
        || record.nregs > 256 || record.instructions.len() > 256
    { return None; }
    let enter = record.instructions.first()?;
    let arity = usize::try_from(*enter.args.first()?).ok()? >> 18;
    if enter.op != Enter || arity > 31 || arity >= record.nregs || enter.args.as_ref() != [(arity as i64) << 18] {
        return None;
    }
    let mut eligible = (1 << arity) - 1;
    let mut entry = vec![0; record.nregs];
    for i in 0..arity { entry[i + 1] = 1 << i; }
    let mut incoming = vec![None; record.instructions.len()];
    incoming[0] = Some(entry);
    for (pc, ins) in record.instructions.iter().enumerate() {
        let Some(mut uses) = incoming[pc].take() else { continue };
        if ins.aot_jump_target.is_some() || ins.core_fixed.is_some() || ins.core_operation.is_some() {
            return None;
        }
        let dst = ins.args.first().copied().unwrap_or(-1) as usize;
        match ins.op {
            Enter if pc == 0 => {}
            Nop | Jump | ReturnNil | ReturnFalse | ReturnTrue => {}
            _ if dst >= uses.len() => return None,
            Return => eligible &= !uses[dst],
            JumpIf | JumpNot | JumpNil => {
                if uses[dst] & FIELD != 0 { return None; }
                eligible &= !uses[dst];
            }
            Move => uses[dst] = *uses.get(*ins.args.get(1)? as usize)?,
            GetIvar | SendSelfZero => uses[dst] = FIELD,
            SendZero => {
                eligible &= !uses[dst];
                uses[dst] = FIELD;
            }
            Equal | Add | Subtract | Send => {
                let equal = match (&ins.op, ins.args.as_ref()) {
                    (Equal, _) => true,
                    (Send, [_, sym, 1]) => match record.symbols.get(*sym as usize)?.as_str() {
                        "==" => true, "+" | "-" => false, _ => return None,
                    },
                    (Send, _) => return None,
                    _ => false,
                };
                let inputs = uses[dst] | *uses.get(dst + 1)?;
                if !equal { eligible &= !inputs; }
                uses[dst] = inputs & FIELD;
            }
            AddImmediate | SubtractImmediate => eligible &= !uses[dst],
            ref op if crate::register_spans::pure(op) => uses[dst] = 0,
            _ => return None,
        }
        if flow::terminal(&ins.op) { continue; }
        for &next in &flow.normal[pc] {
            if next <= pc { return None; }
            match incoming.get_mut(next)? {
                Some(input) => for (v, &read) in input.iter_mut().zip(&uses) { *v |= read; },
                slot => *slot = Some(uses.clone()),
            }
        }
    }
    Some(eligible)
}

pub(super) fn propose(m: &Machine, rid: u64, shape: &Shape, row: &Row) -> Option<Row> {
    if !shape.projection.object_inputs || shape.columns.is_empty()
        || !shape.columns.iter().all(|c| matches!(c, Column::Integer(..))) { return None; }
    let record = m.records.get(&rid)?;
    let flow = m.flow_for(record);
    let eligible = (*flow.output_fields.get_or_init(|| output_fields(record, &flow)))?;
    // A fixed, order-independent domain retains headroom for integer sums
    // in the tagged representation. Never assume an out-of-range input fits.
    let (lo, hi) = (i64::from(i32::MIN), i64::from(i32::MAX));
    let mut group = row.clone();
    let (fields, arguments) = group.split_at_mut(shape.columns.len());
    for item in fields {
        let Leaf::Integer(domain) = item else { return None };
        let (min, max) = domain.bounds();
        if min < lo || max > hi { return None; }
        *domain = IntegerDomain::Range(lo, hi);
    }
    for (argument, item) in shape.arguments.iter().zip(arguments) {
        if matches!(argument, Argument::String(slot) if *slot < 31 && eligible & (1 << slot) != 0) {
            *item = Leaf::String(None, false);
        }
    }
    Some(group)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{flow::Instruction, opcode::Opcode};

    fn classify(rows: &[(Opcode, &[i64])]) -> Option<u32> {
        let record = Record {
            id: 1, nregs: 5, nlocals: 3, ilen: rows.len() as u32,
            instructions: rows.iter().enumerate().map(|(pc, (op, args))| Instruction {
                pc: pc as u32, op: op.clone(), args: (*args).into(),
                core_fixed: None, core_operation: None, aot_jump_target: None,
            }).collect(),
            symbols: vec!["==".into(), "@field".into(), "other".into()],
            pool: vec![], catch_handlers: vec![], children: vec![],
        };
        output_fields(&record, &Flow::decode(&record))
    }

    #[test]
    fn field_on_one_incoming_edge_can_change_a_later_decision() {
        assert_eq!(classify(&[
            (Enter, &[2 << 18]), (JumpIf, &[1, 2]), (GetIvar, &[3, 1]), (Jump, &[1]),
            (LoadTrue, &[3]), (JumpNot, &[3, 1]), (ReturnTrue, &[]), (ReturnFalse, &[]),
        ]), None);
    }

    #[test]
    fn only_equality_operands_can_forget_their_static_encoding() {
        assert_eq!(classify(&[
            (Enter, &[2 << 18]), (Move, &[3, 1]), (StringLiteral, &[4, 0]),
            (Send, &[3, 0, 1]), (JumpNot, &[3, 1]), (Return, &[2]),
            (GetIvar, &[3, 1]), (Return, &[3]),
        ]), Some(1));
        assert_eq!(classify(&[
            (Enter, &[2 << 18]), (Send, &[1, 2, 1]), (Return, &[1]),
        ]), None);
    }
}
