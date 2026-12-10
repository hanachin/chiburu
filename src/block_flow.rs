//! Find the nearest common continuation of a bounded forward region.
use crate::{flow::{Flow, Record}, opcode::Opcode};
use std::collections::BTreeSet;

pub(crate) fn join(
    record: &Record,
    flow: &Flow,
    origin: usize,
    limit: usize,
    budget: usize,
    mut allows: impl FnMut(usize) -> bool,
) -> Option<usize> {
    if !flow.valid || !flow.context_known || !crate::flow::conditional(&record.instructions.get(origin)?.op) {
        return None;
    }
    let protection = flow.protection.get(origin)?;
    let eligible = |pc: usize| {
        let Some(context) = flow.protection.get(pc) else { return false };
        let address = record.instructions[pc].pc;
        pc > origin && pc <= limit
            && !record.catch_handlers.iter().any(|handler| handler.target == address)
            && context.iter().all(|handler| protection.contains(handler))
            // A rescue interval can end at a normal successor without any
            // transfer. An ensure must retain its own unwind path.
            && protection.iter().all(|index| {
                let handler = &record.catch_handlers[*index];
                context.contains(index) || (handler.kind == 0 && handler.end == address)
            })
    };
    let mut frontier: BTreeSet<_> = flow.normal[origin].iter().copied().collect();
    for _ in 0..=budget {
        let pc = frontier.pop_first()?;
        if !eligible(pc) {
            return None;
        }
        if frontier.is_empty() {
            return Some(pc);
        }
        if pc == limit || &flow.protection[pc] != protection || !allows(pc)
            || matches!(record.instructions[pc].op,
                Opcode::Enter | Opcode::JumpUnwind | Opcode::Exception | Opcode::Rescue | Opcode::RaiseIf)
            || crate::flow::terminal(&record.instructions[pc].op)
        {
            return None;
        }
        let edges = &flow.normal[pc];
        if edges.is_empty() || edges.iter().any(|&edge| edge <= pc || !eligible(edge)) {
            return None;
        }
        frontier.extend(edges.iter().copied());
    }
    None
}
