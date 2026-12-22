//! Find shared continuations with a bounded forward probe or a graph search.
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

// Scheduling only. Unlike join(), this search neither executes a region nor
// assumes every edge will reach the selected instruction. A return, a raise
// or an infinite path can bypass it. Only real arrivals supply join inputs.
#[derive(Clone, Debug, Default)]
pub(crate) struct Continuations(std::cell::RefCell<std::collections::HashMap<(usize, bool), Option<usize>>>);

pub(crate) fn meeting(flow: &Flow, origin: usize, recovery: bool) -> Option<usize> {
    if !flow.valid || !flow.context_known {
        return None;
    }
    let mut normal = flow.normal.get(origin)?.iter();
    let first = *normal.next()?;
    let others = if recovery { &flow.exceptional[origin] } else { &flow.normal[origin] };
    if others.iter().all(|&pc| pc == first) { return None; }
    *flow.continuations.0.borrow_mut().entry((origin, recovery)).or_insert_with(|| {
        // Walk the two frontiers independently. Handler entries are reached
        // by the unwinder. Within an arm follow normal and delayed jumps,
        // including back edges, visiting each instruction at most once.
        let distances = |starts: Vec<usize>, repeat: bool| {
            let mut d = vec![usize::MAX; flow.normal.len()];
            let mut pending = std::collections::VecDeque::new();
            for pc in starts {
                if pc < d.len() {
                    pending.push_back(pc);
                    d[pc] = 0;
                }
            }
            while let Some(pc) = pending.pop_front() {
                if pc == origin && !repeat { continue; }
                for &next in &flow.unwind[pc] {
                    if d[next] == usize::MAX {
                        d[next] = d[pc] + 1;
                        pending.push_back(next);
                    }
                }
            }
            d
        };
        // A short arm can reach the long arm through the *next*
        // iteration. Prefer a meeting within the current traversal.
        let search = |repeat| {
            let left = distances(vec![first], repeat);
            let right = distances(others.iter().copied().filter(|&i| i != first).collect(), repeat);
            (0..left.len()).filter(|&i| i != origin && left[i] != usize::MAX && right[i] != usize::MAX)
                .min_by_key(|&i| (left[i].max(right[i]), left[i] + right[i]))
        };
        search(false).or_else(|| search(true))
    })
}

// Traverse the common suffix, skipping the interiors of conditional
// arms. A register dying on just one arm is not a useful appointment.
pub(crate) fn last_use(flow: &Flow, origin: usize, dead: impl Fn(usize) -> bool) -> Option<usize> {
    let mut pc = origin;
    let mut seen = BTreeSet::new();
    while seen.insert(pc) {
        let normal = &flow.normal[pc];
        pc = if normal.len() == 1 {
            *normal.first()?
        } else {
            meeting(flow, pc, false)?
        };
        if pc >= flow.normal.len() { return None; }
        if pc != origin && dead(pc) { return Some(pc); }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn record(rows: Vec<serde_json::Value>) -> Record {
        serde_json::from_value(json!({
            "id": 1, "nregs": 4, "ilen": rows.len(), "instructions": rows,
        })).unwrap()
    }

    #[test]
    fn the_next_iteration_is_not_a_shortcut_to_an_arm() {
        let record = record(vec![
            json!({"pc": 0, "op":"JMPIF", "args":[1, 5]}),
            json!({"pc": 1, "op":"NOP"}),
            json!({"pc": 2, "op":"NOP"}),
            json!({"pc": 3, "op":"NOP"}),
            json!({"pc": 4, "op":"NOP"}),
            json!({"pc": 5, "op":"JMP", "args":[1]}),
            json!({"pc": 6, "op":"NOP"}),
            json!({"pc": 7, "op":"JMP", "args":[-8]}),
        ]);
        assert_eq!(meeting(&Flow::decode(&record), 0, false), Some(7));
    }

    #[test]
    fn the_shared_suffix_can_precede_the_fork_in_bytecode_order() {
        let record = record(vec![
            json!({"pc": 0, "op":"JMP", "args":[1]}),
            json!({"pc": 1, "op":"RETNIL"}),
            json!({"pc": 2, "op":"JMPIF", "args":[1, -2]}),
            json!({"pc": 3, "op":"JMP", "args":[-3]}),
        ]);
        let flow = Flow::decode(&record);
        assert_eq!(meeting(&flow, 2, false), Some(1));
        assert_eq!(last_use(&flow, 3, |pc| pc == 1), Some(1));
    }

    #[test]
    fn the_only_exit_from_a_loop_is_a_possible_meeting() {
        let record = record(vec![
            json!({"pc": 0, "op":"JMPIF", "args":[1, 2]}),
            json!({"pc": 1, "op":"MOVE", "args":[2, 1]}),
            json!({"pc": 2, "op":"JMP", "args":[-3]}),
            json!({"pc": 3, "op":"RETNIL"}),
        ]);
        let mut flow = Flow::decode(&record);
        assert_eq!(join(&record, &flow, 0, 3, 48, |_| true), None);
        assert_eq!(meeting(&flow, 0, false), Some(3));
        flow.context_known = false;
        assert_eq!(meeting(&flow, 0, false), None);
    }

    #[test]
    fn a_returning_arm_does_not_supply_an_input() {
        let record = record(vec![
            json!({"pc": 0, "op":"JMPIF", "args":[1, 1]}),
            json!({"pc": 1, "op":"RETNIL"}),
            json!({"pc": 2, "op":"RETTRUE"}),
        ]);
        assert_eq!(meeting(&Flow::decode(&record), 0, false), None);
    }

    #[test]
    fn handler_exit_and_normal_jump_meet_after_the_protected_call() {
        let mut record = record(vec![
            json!({"pc": 0, "op":"SEND0", "args":[1, 0]}),
            json!({"pc": 1, "op":"JMP", "args":[2]}),
            json!({"pc": 2, "op":"EXCEPT", "args":[1]}),
            json!({"pc": 3, "op":"MOVE", "args":[2,1]}),
            json!({"pc": 4, "op":"RETNIL"}),
        ]);
        record.catch_handlers.push(crate::flow::Handler {kind: 0, begin: 0, end: 1, target: 2});
        let flow = Flow::decode(&record);
        assert_eq!(meeting(&flow, 0, true), Some(4));
        assert_eq!(meeting(&flow, 0, false), None);
    }
}
