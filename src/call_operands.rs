//! Bind an initialized class receiver at a source call site. Ruby overrides
//! keep their ordinary send. A verified class membership test needs no call.
use crate::{
    builtins::Failure, flow::{Flow, Record}, machine::Machine,
    opcode::Opcode::*, value::Value, world::World,
};
use std::rc::Rc;

#[derive(Debug)]
pub(crate) struct Setup {
    send: usize,
    destination: usize,
    constant: Value,
    copy: Option<usize>,
    constant_is_receiver: bool,
    membership: Option<Membership>,
}

#[derive(Debug)]
struct Membership {
    operator: MembershipOperator,
    branch: Option<(bool, usize)>,
}

#[derive(Debug)]
enum MembershipOperator {
    CaseEqual(String),
    IsA,
    KindOf,
}

/// Keep this argument copy for the checked membership transfer.
pub(crate) fn starts_moved_membership(record: &Record, pc: usize) -> bool {
    let Some([copy, constant, call]) = record.instructions.get(pc..pc + 3) else { return false; };
    let ([destination, _], [target, _], [base, selector, 1]) =
        (copy.args.as_ref(), constant.args.as_ref(), call.args.as_ref()) else { return false; };
    copy.op == Move && constant.op == GetConstant && call.op == Send
        && destination == base && base.checked_add(1) == Some(*target)
        && usize::try_from(*selector).ok().and_then(|i| record.symbols.get(i))
            .is_some_and(|name| matches!(name.as_str(), "is_a?" | "kind_of?"))
}

impl Setup {
    /// Evaluate an entry guard on a positional argument. Any Ruby override
    /// keeps the original instruction sequence.
    pub(crate) fn argument_guard(&self, m: &mut Machine, args: &[Value], allow_union: bool)
        -> Option<(usize, usize, bool, &Value)>
    {
        if self.constant_is_receiver || self.destination <= args.len() + 1 {
            return None;
        }
        let argument = m.resolve(args.get(self.copy?.checked_sub(1)?)?);
        let test = self.membership.as_ref()?;
        let (on_true, target) = test.branch?;
        let selector = match test.operator {
            MembershipOperator::IsA => "is_a?",
            MembershipOperator::KindOf => "kind_of?",
            MembershipOperator::CaseEqual(_) => return None,
        };
        let result = crate::dynamic::builtin_kind_of(m, &argument, selector, &self.constant).or_else(|| {
            // The ordinary send checks each possible class's dispatch. The
            // caller can reuse a result only when all classes give one answer.
            if !allow_union { return None; }
            crate::dynamic::class_union_test(m, &argument, selector, std::slice::from_ref(&self.constant), false)
                .ok().flatten()
        });
        let Value::Bool(truth) = result? else {
            return None;
        };
        let next = if truth == on_true { target } else { self.send + 2 };
        Some((next, self.destination, truth, &self.constant))
    }

    /// Only scratch registers may be overwritten on the way to a store arm.
    pub(crate) fn argument_case_target(&self, m: &mut Machine, argument: &Value) -> Option<usize> {
        if self.destination <= 2 || self.copy != Some(1) || !self.constant_is_receiver { return None; }
        let test = self.membership.as_ref()?;
        let MembershipOperator::CaseEqual(owner) = &test.operator else { return None };
        let (on_true, target) = test.branch?;
        let Value::Bool(truth) = crate::dynamic::builtin_case_equal(m, owner, &self.constant, argument)?
            else { return None };
        Some(if truth == on_true { target } else { self.send + 2 })
    }


    pub(crate) fn decode(world: &mut World, record: &Record, flow: &Flow, pc: usize) -> Option<Self> {
        let clean = |i: usize| {
            let ins = record.instructions.get(i)?;
            (flow.protection.get(i) == flow.protection.get(pc)
                && ins.aot_jump_target.is_none() && ins.core_fixed.is_none()
                && ins.core_operation.is_none()).then_some(ins)
        };
        let first = clean(pc)?;
        let receiver_move = (first.op == Move).then_some(first);
        let constant_pc = pc + usize::from(receiver_move.is_some());
        let first = clean(constant_pc)?;
        let [dst, name] = first.args.as_ref() else { return None };
        let constant_slot = usize::try_from(*dst).ok().filter(|&d| d > 0 && d < record.nregs)?;
        if first.op != GetConstant { return None; }
        let mut names = vec![record.symbols.get(usize::try_from(*name).ok()?)?];
        let mut next = constant_pc + 1;
        while clean(next)?.op == GetQualifiedConstant {
            let [target, name] = clean(next)?.args.as_ref() else { return None };
            if target != dst { return None; }
            names.push(record.symbols.get(usize::try_from(*name).ok()?)?);
            next += 1;
        }
        let source = |slot: i64| usize::try_from(slot).ok().filter(|&reg| reg < record.nregs);
        let constant_is_receiver = receiver_move.is_none();
        let (destination, copy) = if let Some(row) = receiver_move {
            let [target, register] = row.args.as_ref() else { return None };
            let destination = source(*target)?;
            if destination == 0 || destination + 1 != constant_slot { return None; }
            (destination, Some(source(*register)?))
        } else if clean(next)?.op == Move {
            let [target, source] = clean(next)?.args.as_ref() else { return None };
            if usize::try_from(*target).ok()? != constant_slot + 1 || constant_slot + 1 >= record.nregs { return None; }
            let source = usize::try_from(*source).ok().filter(|&reg| reg < record.nregs)?;
            next += 1;
            (constant_slot, Some(source))
        } else {
            (constant_slot, None)
        };
        let send = clean(next)?;
        if next == pc + 1 || !matches!(send.op, Send | SendZero | SendBlock)
            || send.args.first().copied() != Some(destination as i64) { return None; }
        let selector = send.args.get(1).and_then(|arg| usize::try_from(*arg).ok()).and_then(|arg| record.symbols.get(arg));
        // Keep general constant receivers, but only combine a moved receiver
        // and class argument for the membership form recognized below.
        if !constant_is_receiver && !(send.op == Send && send.args.get(2) == Some(&1)
            && selector.is_some_and(|name| matches!(name.as_str(), "is_a?" | "kind_of?"))) { return None; }

        let mut owner: Option<Rc<str>> = None;
        for name in names {
            let Value::Class(class) = world.resolve_constant(record.id, name, owner.as_deref()).ok()?
                else { return None };
            owner = Some(class);
        }
        let class = owner?;
        let membership = (|| {
            if copy.is_none() || send.op != Send || send.args.len() != 3 || send.args[2] != 1 { return None; }
            let operator = match (constant_is_receiver, selector?.as_str()) {
                (true, "===") => {
                    let owner = world.class_dispatch_owner(&class).ok()?;
                    if world.lookup(&owner, "===", false, true, false, None).ok()?.is_some() { return None; }
                    MembershipOperator::CaseEqual(owner)
                }
                (false, "is_a?") => MembershipOperator::IsA,
                (false, "kind_of?") => MembershipOperator::KindOf,
                _ => return None,
            };
            let branch = clean(next + 1).and_then(|row| {
                if !matches!(row.op, JumpIf | JumpNot) || row.args.first().copied() != Some(destination as i64) { return None; }
                let target = flow.targets.get(next + 1).copied().flatten().filter(|&t| t > next + 1)?;
                Some((row.op == JumpIf, target))
            });
            Some(Membership { operator, branch })
        })();
        Some(Self { send: next, destination, constant: Value::Class(class), copy, constant_is_receiver, membership })
    }
}

pub(crate) fn run(m: &mut Machine, stop: Option<usize>) -> Result<bool, Failure> {
    let Some(frame) = m.stack.last() else { return Ok(false) };
    let pc = frame.pc;
    if !m.source_transfers_enabled || Some(pc) == stop || frame.fresh_split.is_some()
        || !frame.exception_contexts.is_empty()
        || !frame.record.instructions.get(pc).is_some_and(|i| i.op == GetConstant
            || i.op == Move && frame.record.instructions.get(pc + 1).is_some_and(|row| row.op == GetConstant)) {
        return Ok(false);
    }
    let Some(setup) = m.world.constant_call_setup(&frame.record, &frame.flow, pc) else { return Ok(false) };
    if stop.is_some_and(|cut| pc < cut && cut < setup.send) { return Ok(false); }
    m.begin_instruction()?;
    let frame = m.stack.last_mut().unwrap();
    let constant_slot = setup.destination + usize::from(!setup.constant_is_receiver);
    if setup.constant_is_receiver { frame.registers[constant_slot] = setup.constant.clone(); }
    if let Some(src) = setup.copy {
        frame.registers[setup.destination + usize::from(setup.constant_is_receiver)] = frame.registers[src].clone();
    }
    if !setup.constant_is_receiver { frame.registers[constant_slot] = setup.constant.clone(); }
    frame.pc = setup.send;
    if let Some(test) = setup.membership.as_ref().filter(|_| stop != Some(setup.send) && m.contracts.is_some()) {
        let value = frame.registers[setup.destination + usize::from(setup.constant_is_receiver)].clone();
        let result = match &test.operator {
            MembershipOperator::CaseEqual(owner) => crate::dynamic::builtin_case_equal(m, owner, &setup.constant, &value),
            MembershipOperator::IsA => crate::dynamic::builtin_kind_of(m, &value, "is_a?", &setup.constant),
            MembershipOperator::KindOf => crate::dynamic::builtin_kind_of(m, &value, "kind_of?", &setup.constant),
        };
        if let Some(result) = result {
            let next = setup.send + 1;
            let mut destination = next;
            if let (Some((on_true, target)), Value::Bool(truth)) = (test.branch, &result) {
                if stop != Some(next) {
                    let site = (m.stack.last().unwrap().record.id, next);
                    crate::observed_shapes::guard(m, site, Some(*truth));
                    destination = if *truth == on_true { target } else { next + 1 };
                }
            }
            let frame = m.stack.last_mut().unwrap();
            frame.pc = destination;
            frame.registers[setup.destination] = result;
        }
    }
    Ok(true)
}

/// Finish `Constant === reader` after the original implicit send has
/// successfully inlined a reader. Nontrivial getters keep ordinary dispatch.
pub(crate) fn finish_reader_case_test(
    m: &mut Machine, reader_pc: usize, stop: Option<usize>,
) -> Result<bool, Failure> {
    let Some(frame) = m.stack.last() else { return Ok(false); };
    let pc = frame.pc;
    if !m.source_transfers_enabled || m.contracts.is_none() || m.native_frame.is_some()
        || m.projection_capture.is_some() || !m.effects.is_empty()
        || pc != reader_pc + 1 || stop == Some(pc)
        || frame.fresh_split.is_some() || !frame.handled.is_empty() || !frame.exception_contexts.is_empty()
        || !frame.flow.valid || frame.flow.protection.get(reader_pc) != frame.flow.protection.get(pc)
    {
        return Ok(false);
    }
    let Some(start) = reader_pc.checked_sub(1) else { return Ok(false); };
    let Some([load, reader, test]) = frame.record.instructions.get(start..=pc) else { return Ok(false); };
    if load.op != GetConstant || reader.op != SendSelfZero || test.op != Send
        || test.aot_jump_target.is_some() || test.core_fixed.is_some() || test.core_operation.is_some()
    {
        return Ok(false);
    }
    let ([destination, _], [argument, _], [base, selector, 1]) =
        (load.args.as_ref(), reader.args.as_ref(), test.args.as_ref())
    else { return Ok(false); };
    if destination != base || base.checked_add(1) != Some(*argument)
        || !usize::try_from(*selector).ok().and_then(|i| frame.record.symbols.get(i))
            .is_some_and(|name| name == "===")
    {
        return Ok(false);
    }
    finish_class_case_test(m, *base as usize)
}

/// Finish a source `===` send whose receiver is a known Ruby class.
pub(crate) fn finish_class_case_test(m: &mut Machine, destination: usize) -> Result<bool, Failure> {
    let Some(frame) = m.stack.last() else { return Ok(false); };
    let pc = frame.pc;
    if m.contracts.is_none() || m.native_frame.is_some() || m.projection_capture.is_some()
        || !frame.handled.is_empty() || !frame.exception_contexts.is_empty()
    {
        return Ok(false);
    }
    let (Some(receiver), Some(value)) = (
        frame.registers.get(destination), frame.registers.get(destination + 1),
    ) else { return Ok(false); };
    let receiver = m.resolve(receiver);
    let Value::Class(_) = receiver else { return Ok(false); };
    let value = m.resolve(value);
    // A saved argument can need materialization and a Hash can be mid-rebuild.
    // Leave those sends and values with deferred dispatch in the ordinary path.
    let supported = match &value {
        Value::Local(id) => m.state.heap.get(id).is_some_and(|object| object.kind == "Array"),
        Value::Dynamic { types, .. } => *types == crate::expr::Types::ARRAY,
        Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Symbol(_) | Value::Bytes(_) => true,
        _ => false,
    };
    if !supported || frame.flow.targets.contains(&Some(pc)) || !m.world.dispatch_unchanged() {
        return Ok(false);
    }
    let Ok(owner) = m.world.owner(&receiver, &m.state) else { return Ok(false); };
    if !m.world.lookup(&owner, "===", false, true, false, None).is_ok_and(|method| method.is_none()) {
        return Ok(false);
    }
    let Some(result @ Value::Bool(_)) = crate::dynamic::builtin_case_equal(m, &owner, &receiver, &value)
    else { return Ok(false); };
    m.resolve_registers()?;
    m.prepare_instruction()?;
    m.flush()?;
    let frame = m.stack.last_mut().unwrap();
    frame.registers[destination] = result;
    frame.pc += 1;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::machine::Call;
    use serde_json::json;

    #[test]
    fn reader_case_test_uses_current_operands_and_keeps_ruby_overrides() {
        let mut snapshot = json!({
            "classes":{"Object":{"id":1,"constants":{"Array":{"ref":10}}},
                "Class":{"id":2,"super":1}, "Array":{"id":3,"super":1},
                "NilClass":{"id":4,"super":1}, "Example":{"id":5,"super":1}},
            "objects":[{"id":10,"kind":"ClassRef","name":"Array"}],
            "methods":{"Example#body":8}, "irep_owners":{"7":"Object"}, "irep_nesting":{"7":["Object"]},
            "ireps":[{"id":7,"nregs":3,"ilen":4,"symbols":["Array","body","==="],"instructions":[
                {"pc":0,"op":"GETCONST","args":[1,0]}, {"pc":1,"op":"SSEND0","args":[2,1]},
                {"pc":2,"op":"SEND","args":[1,2,1]}, {"pc":3,"op":"RETURN","args":[1]}]},
                {"id":8,"nregs":2,"ilen":3,"symbols":["@body"],"instructions":[
                    {"pc":0,"op":"ENTER","args":[0]}, {"pc":1,"op":"GETIV","args":[1,0]},
                    {"pc":2,"op":"RETURN","args":[1]}]},
                {"id":9,"nregs":3,"ilen":2,"instructions":[
                    {"pc":0,"op":"ENTER","args":[262144]}, {"pc":1,"op":"RETFALSE","args":[]}]}]
        });
        for overridden in [false, true] {
            if overridden { snapshot["methods"]["Class#==="] = json!(9); }
            let mut world = World::new(snapshot.clone()).unwrap();
            world.cache_analysis();
            let mut m = Machine::with_baseline(world.clone(), world).unwrap();
            m.rack_resources = true;
            let (body, state) = m.state.allocate("Array", "Array", Default::default(), vec![]);
            let (receiver, state) = state.allocate(
                "Example", "Instance", [("@body".into(), body)].into(), vec![],
            );
            m.state = state;
            m.enter(Call { rid: 7, receiver, args: vec![], block: Value::Nil,
                closure: Value::Nil, keywords: vec![], entry: None, destination: 0 }).unwrap();
            assert!(matches!(m.step().unwrap(), crate::machine::Step::Continue));
            assert!(matches!(m.step().unwrap(), crate::machine::Step::Continue));
            assert_eq!(m.inlined_getters, 1);
            finish_reader_case_test(&mut m, 1, Some(2)).unwrap();
            assert_eq!(m.stack[0].pc, 2);
            let mut ordinary = m.clone();
            let result = ordinary.step().unwrap();
            finish_reader_case_test(&mut m, 1, None).unwrap();
            if overridden {
                assert!(matches!(result, crate::machine::Step::Call(call) if call.rid == 9));
                assert_eq!(m.stack[0].pc, 2);
            } else {
                assert!(matches!(result, crate::machine::Step::Continue));
                assert_eq!(m.state, ordinary.state);
                assert_eq!(m.stack[0].pc, 3);
                assert_eq!(m.stack[0].registers, ordinary.stack[0].registers);
                assert_eq!(m.stack[0].registers[1], Value::Bool(true));
                assert_eq!(m.stack[0].visits, ordinary.stack[0].visits);
            }
        }
    }

    #[test]
    fn cached_setup_respects_cuts_live_registers_and_constant_changes() {
        let mut world = World::new(json!({
            "classes":{"Object":{"id":1,"constants":{"Outer":{"ref":10}}},
                "Outer":{"id":2,"constants":{"Inner":{"ref":11}}},"Inner":{"id":3}},
            "objects":[{"id":10,"kind":"ClassRef","name":"Outer"},{"id":11,"kind":"ClassRef","name":"Inner"}],
            "methods":{}, "irep_owners":{"7":"Object"},"irep_nesting":{"7":["Object"]},
            "ireps":[{"id":7,"nregs":4,"ilen":5,"symbols":["Outer","Inner","choose"],"instructions":[
                {"pc":0,"op":"GETCONST","args":[2,0]},{"pc":1,"op":"GETMCNST","args":[2,1]},
                {"pc":2,"op":"MOVE","args":[3,1]},{"pc":3,"op":"SEND","args":[2,2,1]},
                {"pc":4,"op":"RETURN","args":[2]}]}]
        })).unwrap();
        world.cache_analysis();
        let mut m = Machine::new(world).unwrap();
        m.enter(Call { rid: 7, receiver: Value::Nil, args: vec![Value::int(41)], block: Value::Nil,
            closure: Value::Nil, keywords: vec![], entry: None, destination: 0 }).unwrap();
        assert!(!run(&mut m, Some(2)).unwrap());
        assert_eq!(m.counts.instructions, 0);
        let mut ordinary = m.clone();
        let mut changed = m.clone();
        assert!(run(&mut m, Some(3)).unwrap());
        assert_eq!(m.counts.instructions, 1);
        for _ in 0..3 { ordinary.step().unwrap(); }
        assert_eq!(m.stack[0].pc, ordinary.stack[0].pc);
        assert_eq!(m.stack[0].registers, ordinary.stack[0].registers);
        changed.world.request_constants_changed = true;
        assert!(!run(&mut changed, None).unwrap());
    }
}
