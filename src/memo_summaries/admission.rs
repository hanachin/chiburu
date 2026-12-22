//! Estimate useful work before probing. Only the interpreter can determine
//! which operations complete, which results survive, and where replay stops.
//! Neither an estimate nor a past success authorizes replay on its own.
use crate::{
    flow::{self, Flow, Record},
    opcode::Opcode::{self, *},
};

#[derive(Clone, Copy, Debug, Default)]
pub(super) struct Work {
    computations: usize,
    decisions: usize,
    stores: usize,
}

impl Work {
    // A snapshot of this counter travels with the corresponding register
    // and heap snapshot. A rejected suffix cannot earn credit for a prefix.
    pub(super) fn observe(&mut self, op: &Opcode) {
        if flow::conditional(op) {
            self.decisions += 1;
        } else if matches!(op, SetIvar | SetUpvar) {
            self.stores += 1;
        } else if !crate::register_spans::pure(op) && !crate::block_reuse::constant_load(op)
            && !flow::terminal(op)
            && !matches!(op, Enter | Jump | JumpUnwind | Exception | Rescue | RaiseIf)
        {
            self.computations += 1;
        }
    }

    // Without a store, allow one operation each for binding inputs and
    // restoring the frame. This is a heuristic, not an instruction bound.
    pub(super) fn linear(&self) -> bool {
        self.stores != 0 || self.computations > 2
    }

    // A short call may still expose a complete return or a known branch.
    pub(super) fn useful(&self) -> bool {
        self.computations != 0 || self.decisions != 0 || self.stores != 0
    }
}

// Facts indexed by the original PC. No values from the current request,
// receiver layout, or specialization are retained in the flow cache.
#[derive(Debug, Clone, Default)]
pub(crate) struct Sites {
    call: Work,
    entry_field: Option<usize>,
    ends: Vec<usize>,
    next_store: Vec<usize>,
    incoming: Vec<bool>,
}

impl Sites {
    pub(super) fn get<'a>(flow: &'a Flow, record: &Record) -> &'a Self {
        flow.partial_evaluation.get_or_init(|| Self::discover(flow, record))
    }

    // A call proof starts on the initialized heap. If even the first
    // observation conflicts, no useful prefix can precede it. In contrast,
    // a later field access may be unreachable or beyond the verified cut.
    pub(super) fn call(&self, record: &Record, changed: impl FnOnce(&str) -> bool) -> bool {
        self.call.useful() && !self.entry_field.and_then(|i| record.symbols.get(i))
            .is_some_and(|name| changed(name))
    }

    pub(super) fn updates(&self, start: usize, limit: usize) -> bool {
        self.next_store.get(start).is_some_and(|&pc| pc < limit)
    }

    pub(super) fn end(&self, pc: usize, entry: bool) -> Option<usize> {
        if !entry && !*self.incoming.get(pc)? { return None; }
        self.ends.get(pc).copied().filter(|&end| end > pc)
    }

    fn discover(flow: &Flow, record: &Record) -> Self {
        let code = &record.instructions;
        let entry_field = code.iter().skip(1).find(|ins| !crate::register_spans::pure(&ins.op))
            .filter(|ins| matches!(ins.op, GetIvar | SetIvar))
            .and_then(|ins| usize::try_from(*ins.args.get(1)?).ok());
        let mut call = Work::default();
        let mut ends = vec![0; code.len()];
        let mut incoming = vec![false; code.len()];
        let mut next_store = vec![code.len(); code.len()];
        let mut store = code.len();
        let lexical = code.iter().any(|i| matches!(i.op, GetUpvar | SetUpvar));
        let mut work = Work::default();
        let mut end = 0;
        for (pc, ins) in code.iter().enumerate().rev() {
            let op = &ins.op;
            call.observe(op);
            if matches!(op, SetIvar | SetUpvar) { store = pc; }
            next_store[pc] = store;
            let transfer = flow::conditional(op) || (*op == Enter && lexical) || matches!(op, Jump | Exception | Rescue
                | BlockCall | SendBlock | SendSelfBlock | SendSelf | SendSelfZero | Send | SendZero
                | GetIndex | GetIndexZero | SetIndex | ArrayPush | ArrayConcat | HashAdd | HashConcat);
            if transfer {
                for &next in &flow.normal[pc] {
                    if next < code.len() { incoming[next] = true; }
                }
            }
            // Forks and ordered operations have their own entry points.
            // For a straight line stop before any change of control or
            // protection. The proof can always choose an earlier cut.
            if flow::terminal(op) || flow::conditional(op)
                || matches!(op, Enter | Jump | JumpUnwind | Exception | Rescue | RaiseIf
                    | BlockCall | SendBlock | SendSelfBlock | Super | BlockPush | ArgumentArray
                    | KeywordArg | KeywordPresent | KeywordEnd)
            {
                end = 0;
                work = Work::default();
                continue;
            }
            if end == 0 || flow.protection.get(pc) != flow.protection.get(pc + 1) {
                work = Work::default();
                end = pc + 1;
            }
            work.observe(op);
            if work.linear() { ends[pc] = end; }
        }
        // Register transfers can run singly or in a batch. For a pure
        // computation mark just the first consumer, so both sides of
        // the same group of moves cannot trigger overlapping probes.
        // Keep stores eligible even when only the leading move and the
        // store fit in the interval.
        for pc in 1..code.len() {
            if incoming[pc - 1] && crate::register_spans::pure(&code[pc - 1].op)
                && flow.protection[pc - 1] == flow.protection[pc] {
                incoming[pc] = true;
                if next_store[pc - 1] >= ends[pc - 1] {
                    incoming[pc - 1] = false;
                }
            }
        }
        Self { call, entry_field, ends, next_store, incoming }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_truncated_interval_must_pay_for_its_own_replay() {
        let mut work = Work::default();
        for op in [Move, GetConstant, GetQualifiedConstant, LoadI2] {
            work.observe(&op);
        }
        assert!(!work.useful());
        work.observe(&Multiply);
        work.observe(&AddImmediate);
        let prefix = work;
        assert!(prefix.useful());
        work.observe(&Subtract);
        assert!(work.linear());
        assert!(!prefix.linear());
        let mut update = Work::default();
        update.observe(&SetUpvar);
        assert!(update.linear());
    }

    #[test]
    fn skip_transfers_and_stop_before_a_protection_change() {
        let record = serde_json::from_value(serde_json::json!({
            "id": 1, "nregs": 4, "ilen": 20, "symbols": ["@n"],
            "instructions": [
                {"pc":0,"op":"ENTER","args":[0]},
                {"pc":4,"op":"BLKCALL","args":[1,0]},
                {"pc":6,"op":"MOVE","args":[2,1]},
                {"pc":9,"op":"ADD","args":[2]},
                {"pc":11,"op":"SUB","args":[2]},
                {"pc":13,"op":"MUL","args":[2]},
                {"pc":15,"op":"SETIV","args":[2,0]},
                {"pc":18,"op":"RETURN","args":[2]}
            ]
        })).unwrap();
        let mut flow = Flow::decode(&record);
        flow.protection[6].push(0);
        let sites = Sites::get(&flow, &record);
        assert_eq!(sites.end(2, false), None);
        assert_eq!(sites.end(3, false), Some(6));
        assert_eq!(sites.end(4, true), None);
        assert!(!sites.updates(3, 6));
        assert!(sites.updates(3, 7));
        assert!(sites.call(&record, |_| true));
    }

    #[test]
    fn only_the_first_observation_can_preclude_every_prefix() {
        let record = serde_json::from_value(serde_json::json!({
            "id": 1, "nregs": 3, "ilen": 15, "symbols": ["@base", "@later"],
            "instructions": [
                {"pc":0,"op":"ENTER","args":[0]},
                {"pc":4,"op":"MOVE","args":[2,1]},
                {"pc":7,"op":"GETIV","args":[1,0]},
                {"pc":10,"op":"SETIV","args":[1,1]},
                {"pc":13,"op":"RETURN","args":[1]}
            ]
        })).unwrap();
        let flow = Flow::decode(&record);
        let sites = Sites::get(&flow, &record);
        assert!(!sites.call(&record, |field| field == "@base"));
        assert!(sites.call(&record, |field| field == "@later"));
        let mut work = Work::default();
        work.observe(&Move);
        let prefix = work;
        work.observe(&SetIvar);
        assert!(!prefix.useful());
        assert!(work.useful());
    }
}
