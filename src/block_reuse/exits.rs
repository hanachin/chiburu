//! Project unobservable return tails backwards, bind their inputs forwards.
//! The cache holds source operands only. In particular no object, expression,
//! selected successor, or continuation identity comes from a previous input.
use super::{decode, Branch, Input, Operation};
use crate::continuation_demand::observations::Demand;
use crate::{
    analysis_profile::Profile, builtins::Failure, effect_join::Boundary, ids::NodeId, plan::Plan,
    machine::{Activation, Machine, ReturnTo}, opcode::Opcode::*, value::Value,
};
use std::{collections::HashMap, rc::Rc};

#[derive(Default)]
pub(crate) struct Exits {
    tails: HashMap<(u64, usize), (Rc<crate::flow::Record>, Option<Rc<Tail>>)>,
    active: Vec<usize>,
    pending: HashMap<NodeId, Delivery>,
}

struct Tail {
    end: usize,
    reads: Vec<Input>,
    array: bool,
}

impl Tail {
    // Follow normal edges only. Substituting in reverse order makes the
    // projection parallel even for shuffles that overwrite their sources.
    fn compile(a: &Activation, mut pc: usize) -> Option<Self> {
        let mut writes = Vec::new();
        let mut array = false;
        let limit = pc.saturating_add(32);
        let mut reads = loop {
            let ins = a.record.instructions.get(pc)?;
            if ins.core_fixed.is_some() || ins.core_operation.is_some() || ins.aot_jump_target.is_some()
                || !a.flow.protection.get(pc)?.is_empty() || pc >= limit { return None; }
            let slot = |i| usize::try_from(*ins.args.get(i)?).ok().filter(|&r| r < a.record.nregs);
            match ins.op {
                Return => break vec![Input::Register(slot(0)?)],
                ReturnSelf => break vec![Input::Receiver],
                ReturnNil => break vec![Input::Constant(Value::Nil)],
                ReturnTrue | ReturnFalse => break vec![Input::Constant(Value::Bool(ins.op == ReturnTrue))],
                Array | Array2 => {
                    let dst = slot(0)?;
                    let (start, count) = if ins.op == Array { (dst, 1) } else { (slot(1)?, 2) };
                    let end = start.checked_add(usize::try_from(*ins.args.get(count)?).ok()?)?;
                    if end > a.record.nregs { return None; }
                    pc += 1;
                    let ret = a.record.instructions.get(pc)?;
                    if ret.op != Return || ret.args.first() != Some(&(dst as i64))
                        || ret.core_fixed.is_some() || ret.core_operation.is_some() || ret.aot_jump_target.is_some()
                        || !a.flow.protection.get(pc)?.is_empty() { return None; }
                    array = true;
                    break (start..end).map(Input::Register).collect();
                }
                _ => match decode(&a.record, &a.flow, pc, ins)? {
                    Operation::Write(dst, arg @ (Input::Register(_) | Input::Receiver | Input::Constant(_))) =>
                        writes.push((dst, arg)),
                    Operation::Branch(Branch::Always(target)) => { pc = target; continue; }
                    Operation::Nop => {}
                    _ => return None,
                }
            }
            pc += 1;
        };
        for (dst, arg) in writes.into_iter().rev() {
            for src in &mut reads {
                if matches!(src, Input::Register(r) if *r == dst) { *src = arg.clone(); }
            }
        }
        Some(Self { end: pc, reads, array })
    }

    fn bind(&self, m: &Machine) -> Option<ResultValue> {
        let a = m.stack.last()?;
        let read = |src: &Input| match src {
            Input::Register(r) => Some(m.resolve(a.registers.get(*r)?)),
            Input::Receiver => Some(a.receiver.clone()),
            Input::Constant(v) => Some(v.clone()),
            _ => None,
        };
        if !self.array { return Some(ResultValue::One(read(&self.reads[0])?)); }
        let items = self.reads.iter().map(read).collect::<Option<Vec<_>>>()?;
        // Decimal conversion can raise or require a further refinement.
        let arena = m.expressions.borrow();
        items.iter().all(|v| crate::decimal_integer::already_exact(&arena, v))
            .then_some(ResultValue::Array(items))
    }
}

enum ResultValue { One(Value), Array(Vec<Value>) }

impl ResultValue {
    fn deliver(self, m: &mut Machine, depth: usize) -> Result<(), Failure> {
        let value = match self {
            Self::One(v) => v,
            Self::Array(items) => m.allocate_literal_array(items),
        };
        m.projected_return(depth, value)
    }
}

impl Exits {
    fn eligible(m: &Machine, base: usize) -> bool {
        if m.stack.len() <= base || !m.source_transfers_enabled || m.handler_arrival.is_some()
            || !m.effects.is_empty() || m.iterator_return.is_some() || m.source_loop.is_some()
            || m.region_materializations.is_some() || m.pure_array_callback { return false; }
        Self::ordinary(m.stack.last().unwrap())
    }

    fn ordinary(a: &Activation) -> bool {
        a.return_to == ReturnTo::Caller && a.destination.is_some() && a.record.children.is_empty()
            && a.flow.valid && a.flow.context_known && a.fresh_split.is_none()
            && a.handled.is_empty() && a.exception_contexts.is_empty()
    }

    fn get(&mut self, a: &Activation, start: usize, stop: Option<usize>) -> Option<Rc<Tail>> {
        let entry = self.tails.entry((a.record.id, start)).or_insert_with(||
            (a.record.clone(), Tail::compile(a, start).map(Rc::new)));
        if !Rc::ptr_eq(&entry.0, &a.record) {
            *entry = (a.record.clone(), Tail::compile(a, start).map(Rc::new));
        }
        let tail = entry.1.as_ref()?;
        stop.is_none_or(|pc| pc > tail.end).then(|| tail.clone())
    }

    // Both incoming alternatives can bypass a split if the *only*
    // observation in the caller is identical. Never conflate two heap
    // allocations or substitute one path's assumptions into another.
    pub(crate) fn common(&mut self, m: &Machine, base: usize, stop: Option<usize>, yes: usize, no: usize) -> Option<Value> {
        if !Self::eligible(m, base) { return None; }
        let a = m.stack.last()?;
        if yes <= a.pc || no <= a.pc || !a.flow.protection[a.pc].is_empty() { return None; }
        let left = self.get(a, yes, stop)?;
        let right = self.get(a, no, stop)?;
        if left.array || right.array { return None; }
        let (ResultValue::One(x), ResultValue::One(y)) = (left.bind(m)?, right.bind(m)?) else { return None };
        if x == y { return Some(x); }
        // A dynamic representative could refine another live alias when
        // the caller tests it. Use only inert immediates for a dead result.
        let demand = Demand::caller(m, base);
        let common = demand.representative(&x)?;
        (common == demand.representative(&y)?).then_some(common)
    }

    // Compose normal returns backwards through passthrough calls. The
    // caller need not use the same register number, and MOVE/JMP chains
    // need not have the same length. A real appointment takes precedence.
    fn destination(&mut self, m: &Machine, base: usize, cuts: &[Boundary]) -> usize {
        let mut depth = m.stack.len() - 1;
        while depth > base {
            let a = &m.stack[depth - 1];
            if !Self::ordinary(a) || !matches!(a.record.instructions[a.pc].op,
                Send | SendZero | SendSelf | SendSelfZero | SendBlock | SendSelfBlock | Super | BlockCall)
            { break; }
            let stop = cuts.iter().filter_map(|b| b.stop_at(a, depth)).min();
            let Some(tail) = self.get(a, a.pc + 1, stop) else { break };
            if tail.array || !matches!(tail.reads.as_slice(),
                [Input::Register(r)] if Some(*r) == m.stack[depth].destination) { break; }
            depth -= 1;
        }
        depth
    }

    // Determine the result now, but keep the producer's original stack
    // visible to siblings and handlers until its ticket actually runs.
    pub(crate) fn side_exit(&mut self, slot: NodeId, m: &Machine, base: usize, cuts: &[Boundary],
                            profile: &mut Option<Profile>) {
        if !Self::eligible(m, base) { return; }
        let a = m.stack.last().unwrap();
        let stop = cuts.iter().filter_map(|b| b.stop_at(a, m.stack.len())).min();
        let Some(tail) = self.get(a, a.pc, stop) else { return };
        let depth = self.destination(m, base, cuts);
        let caller = &m.stack[depth - 1];
        if !cuts.iter().any(|cut| cut.stop_at(caller, depth) == Some(caller.pc + 1)) { return; }
        let Some(value) = tail.bind(m) else { return };
        if let Some(p) = profile {
            p.scheduling.side_exits += 1;
            p.scheduling.forwarded_returns += m.stack.len() - depth - 1;
        }
        self.pending.insert(slot, Delivery::Return(value, depth));
    }

    // Partition on the next operation, not on machine equality. Only
    // indices move. A failed binding leaves its original job untouched.
    pub(crate) fn forward(&mut self, batch: &[(NodeId, Machine)], base: usize, cuts: &[Boundary],
                          plan: &mut Plan, profile: &mut Option<Profile>) {
        if batch.len() < 2 { return; }
        let mut active = std::mem::take(&mut self.active);
        active.extend((0..batch.len()).filter(|&i| {
            let (slot, m) = &batch[i];
            Self::eligible(m, base) && !self.pending.contains_key(slot) && !cuts.iter().any(|cut| cut.arrived(m))
        }));
        let key = |i: usize| {
            let a = batch[i].1.stack.last().unwrap();
            (a.record.id, a.pc)
        };
        active.sort_unstable_by_key(|&i| key(i));
        for rows in active.chunk_by(|&i, &j| key(i) == key(j)) {
            // The ordinary loop can fuse an isolated return with the next
            // send. Keep that path when there is no set to advance.
            if rows.len() < 2 { continue; }
            let first = &batch[rows[0]].1;
            let a = first.stack.last().unwrap();
            let site = key(rows[0]);
            let hit = self.tails.contains_key(&site);
            let transfer = self.get(a, a.pc, None);
            let branch = if transfer.is_none() {
                let Some(row) = a.record.instructions.get(a.pc) else { continue };
                if !crate::flow::conditional(&row.op) || !a.flow.protection[a.pc].is_empty()
                    || row.core_fixed.is_some() || row.core_operation.is_some() || row.aot_jump_target.is_some()
                { continue; }
                Branch::decode(row, a.pc, &a.flow, a.record.nregs)
            } else { None };
            let mut advanced = 0;
            for &i in rows {
                let (slot, m) = &batch[i];
                let frame = m.stack.last().unwrap();
                if !Rc::ptr_eq(&frame.record, &a.record) { continue; }
                let end = transfer.as_ref().map_or(frame.pc, |tail| tail.end);
                if cuts.iter().any(|cut| cut.stop_at(frame, m.stack.len()).is_some_and(|pc| pc <= end)) { continue; }
                let delivery = if let Some(tail) = &transfer {
                    let Some(value) = tail.bind(m) else { continue };
                    let depth = self.destination(m, base, cuts);
                    if let Some(p) = profile { p.scheduling.forwarded_returns += m.stack.len() - depth - 1; }
                    Delivery::Return(value, depth)
                } else if let Some(guard) = &branch {
                    let Some(dest) = guard.destination(|r| frame.registers.get(r).map(|v| m.resolve(v)), frame.pc)
                        else { continue };
                    if !frame.flow.protection.get(dest).is_some_and(Vec::is_empty) { continue; }
                    Delivery::Guard(guard.clone(), dest)
                } else { break };
                self.pending.insert(*slot, delivery);
                advanced += 1;
            }
            if advanced != 0 {
                // One source transfer, with separate bindings per row.
                plan.instruction_visits += 1;
                if let Some(p) = profile {
                    p.visit(site.0, first.stack.len());
                    p.scheduling.exit_groups += 1;
                    p.scheduling.exit_inputs += advanced;
                    if let Some(tail) = &transfer {
                        p.scheduling.exit_reuses += advanced - usize::from(!hit);
                        p.scheduling.exit_arrays += advanced * usize::from(tail.array);
                    } else {
                        p.scheduling.exit_guards += advanced;
                    }
                }
            }
        }
        active.clear();
        self.active = active;
    }

    pub(crate) fn resume(&mut self, slot: NodeId, m: &mut Machine) -> Result<(), Failure> {
        match self.pending.remove(&slot) {
            Some(Delivery::Return(value, depth)) => value.deliver(m, depth),
            Some(Delivery::Guard(guard, dest)) => {
                guard.observe(m, m.stack.last().unwrap().pc, dest);
                m.begin_instruction()?;
                m.stack.last_mut().unwrap().pc = dest;
                Ok(())
            }
            None => Ok(()),
        }
    }
}

// Each placeholder has exactly one producer in this queue. A delivery
// belongs to that edge alone, even when its analysis was shared.
enum Delivery { Return(ResultValue, usize), Guard(Branch, usize) }

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{machine::Call, world::World};
    use serde_json::json;

    fn call(rid: u64) -> Call {
        Call { rid, receiver: Value::Nil, args: vec![], closure: Value::Nil,
            block: Value::Nil, keywords: vec![], entry: None, destination: 1 }
    }

    fn root() -> Machine {
        let mut m = Machine::new(World::new(json!({
            "objects": [], "classes": {}, "methods": {}, "ireps": [
                {"id":1, "ilen":7, "nregs":5, "symbols":["choose"], "instructions":[
                    {"pc":0,"op":"SEND0","args":[1,0]},
                    {"pc":1,"op":"MOVE","args":[2,1]},
                    {"pc":2,"op":"JMPIF","args":[2,1]},
                    {"pc":3,"op":"RETFALSE"}, {"pc":4,"op":"RETTRUE"},
                    {"pc":5,"op":"SEND0","args":[1,0]}, {"pc":6,"op":"RETURN","args":[1]}
                ]},
                {"id":2, "ilen":4, "nregs":5, "instructions":[
                    {"pc":0,"op":"JMPIF","args":[1,1]},
                    {"pc":1,"op":"RETNIL"},
                    {"pc":2,"op":"LOADFALSE","args":[2]}, {"pc":3,"op":"RETURN","args":[2]}
                ]},
                {"id":3, "ilen":5, "nregs":5, "instructions":[
                    {"pc":0,"op":"MOVE","args":[3,1]}, {"pc":1,"op":"MOVE","args":[1,2]},
                    {"pc":2,"op":"MOVE","args":[2,3]}, {"pc":3,"op":"ARRAY","args":[1,2]},
                    {"pc":4,"op":"RETURN","args":[1]}
                ]},
                {"id":4, "ilen":4, "nregs":5, "instructions":[
                    {"pc":0,"op":"JMPIF","args":[1,1]},
                    {"pc":1,"op":"RETNIL"}, {"pc":2,"op":"RETURN","args":[1]},
                    {"pc":3,"op":"JMP","args":[-4]}
                ]},
                {"id":5, "ilen":4, "nregs":5, "symbols":["choose"], "instructions":[
                    {"pc":0,"op":"SEND0","args":[1,0]},
                    {"pc":1,"op":"JMPNIL","args":[1,1]},
                    {"pc":2,"op":"RETFALSE"}, {"pc":3,"op":"RETTRUE"}
                ]}
            ]
        })).unwrap()).unwrap();
        m.enter(call(1)).unwrap();
        m
    }

    #[test]
    fn caller_demand_distinguishes_truth_nil_and_identity_across_forwarders() {
        let mut e = Exits::default();
        let mut m = root();
        m.enter(call(1)).unwrap();
        m.stack[1].pc = 5;
        m.enter(call(2)).unwrap();
        assert_eq!(e.common(&m, 1, None, 1, 2), Some(Value::Bool(false)));
        assert_eq!(e.common(&m, 1, Some(3), 1, 2), None);
        m.stack[0].pc = 5;
        assert_eq!(e.common(&m, 1, None, 1, 2), None);
        m.stack.clear();
        m.enter(call(5)).unwrap();
        m.enter(call(2)).unwrap();
        assert_eq!(e.common(&m, 1, None, 1, 2), None);
        m.stack[1].return_to = ReturnTo::Negate;
        assert_eq!(e.common(&m, 1, None, 1, 2), None);
    }

    #[test]
    fn a_side_exit_stops_at_the_nearest_caller_wait_just_like_normal_unwind() {
        use crate::machine::{Completion, Step};
        for nested in [false, true] {
            let mut m = root();
            let mut cuts = vec![Boundary::dispatch(&m, &Plan::default(), None).unwrap()];
            m.flush().unwrap();
            m.enter(call(1)).unwrap();
            m.stack[1].pc = 5;
            if nested { cuts.push(Boundary::dispatch(&m, &Plan::default(), None).unwrap()); }
            m.flush().unwrap();
            m.enter(call(2)).unwrap();
            m.stack[2].pc = 2;
            let mut expected = m.clone();
            let mut exits = Exits::default();
            exits.side_exit(NodeId(8), &m, 1, &cuts, &mut None);
            assert_eq!(m.stack.len(), 3);
            exits.resume(NodeId(8), &mut m).unwrap();
            assert_eq!(m.stack.len(), if nested { 2 } else { 1 });
            assert!(cuts.last().unwrap().arrived(&m));
            while !cuts.last().unwrap().arrived(&expected) {
                match expected.step().unwrap() {
                    Step::Complete(c @ Completion::Control(_)) => assert!(expected.unwind(c).unwrap().is_none()),
                    Step::Continue => {}
                    _ => panic!("unexpected operation in normal return"),
                }
            }
            assert_eq!(m.state, expected.state);
            assert!(m.same_forward_continuation(&expected));
        }
    }

    #[test]
    fn one_projection_binds_independent_arrays_and_restores_each_caller() {
        let mut e = Exits::default();
        let mut plan = Plan::default();
        let mut root = root();
        root.enter(call(3)).unwrap();
        for order in [[1, 2, 3], [3, 1, 2]] {
            let mut batch = order.map(|id| {
                let mut m = root.clone();
                let item = m.allocate_literal_array(vec![Value::int(id)]);
                m.stack[1].registers[1] = item.clone();
                m.stack[1].registers[2] = Value::int(id + 1);
                let frame = &m.stack[0].frame;
                let mut data = m.state.object(frame).unwrap().data.clone();
                data[4] = item;
                m.state = m.state.replace_data(frame, data).unwrap();
                (NodeId(id as u32), m)
            });
            let start = plan.instruction_visits;
            e.forward(&batch, 1, &[], &mut plan, &mut None);
            for (edge, m) in batch.iter_mut().rev() {
                assert_eq!(m.stack.len(), 2);
                e.resume(*edge, m).unwrap();
            }
            assert_eq!(plan.instruction_visits - start, 1);
            for ((edge, m), id) in batch.iter().zip(order) {
                assert_eq!(edge.0, id as u32);
                assert_eq!(m.stack.len(), 1);
                assert_eq!(m.stack[0].pc, 1);
                let regs = &m.stack[0].registers;
                let array = &m.state.object(&regs[1]).unwrap().data;
                assert_eq!(array, &[Value::int(id + 1), regs[4].clone()]);
                assert_eq!(m.state.object(&array[1]).unwrap().data, [Value::int(id)]);
            }
        }
    }

    #[test]
    fn only_observations_common_to_the_entire_input_set_can_replace_a_column() {
        use crate::continuation_demand::observations::columns;
        let mut m = root();
        m.stack[0].pc = 1;
        let mut rows = [(NodeId(0), m.clone()), (NodeId(1), m)];
        rows[1].1.stack[0].registers[1] = Value::Bool(false);
        assert_eq!(columns(&rows), vec![(1, Value::Bool(false))]);
        rows[1].1.stack[0].registers[1] = Value::int(0);
        assert!(columns(&rows).is_empty());
        for (_, m) in &mut rows {
            m.stack.clear();
            m.enter(call(4)).unwrap();
        }
        rows[0].1.stack[0].registers[1] = Value::int(3);
        rows[1].1.stack[0].registers[1] = Value::int(4);
        assert!(columns(&rows).is_empty());
        assert!(Tail::compile(rows[0].1.stack.last().unwrap(), 3).is_none());
    }

    #[test]
    fn only_resolved_guards_advance_and_input_slots_do_not_change() {
        use crate::expr::{Expr, Types};
        let mut m = root();
        let test = m.expressions.borrow_mut().fresh(
            Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, Types::BOOL,
        );
        m.enter(call(2)).unwrap();
        let mut batch = [Value::Bool(false), test.clone(), Value::Bool(true)].map(|v| {
            let mut m = m.clone();
            m.stack[1].registers[1] = v;
            (NodeId(7), m)
        });
        let mut plan = Plan::default();
        let mut exits = Exits::default();
        for (i, (slot, _)) in batch.iter_mut().enumerate() { *slot = NodeId(i as u32); }
        exits.forward(&batch, 1, &[], &mut plan, &mut None);
        for (slot, m) in &mut batch { exits.resume(*slot, m).unwrap(); }
        assert_eq!(batch[0].1.stack[1].pc, 1);
        assert_eq!(batch[1].1.stack[1].registers[1], test);
        assert_eq!(batch[1].1.stack[1].pc, 0);
        assert_eq!(batch[2].1.stack[1].pc, 2);
        assert_eq!(plan.instruction_visits, 1);
    }
}
