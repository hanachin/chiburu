//! Trial continuations for hot adjacent source instructions.
use crate::{
    builtins::Failure,
    machine::{Activation, Completion, Machine, Step},
    opcode::Opcode,
    value::Value,
};

#[derive(Clone, Copy)]
pub(crate) struct Pairs(u16);

impl Pairs {
    const CANDIDATES: [(&'static str, Opcode, Opcode); 12] = {
        use Opcode::*;
        [
            ("send0-send", SendZero, Send),
            ("ssend0-send0", SendSelfZero, SendZero),
            ("send-send0", Send, SendZero),
            ("send-return", Send, Return),
            ("getconst-ssend0", GetConstant, SendSelfZero),
            ("send0-ssend", SendZero, SendSelf),
            ("ssend0-ssend0", SendSelfZero, SendSelfZero),
            ("getiv-send0", GetIvar, SendZero),
            ("send-send", Send, Send),
            ("ssend-return", SendSelf, Return),
            ("send0-send0", SendZero, SendZero),
            ("send-jmpnot", Send, JumpNot),
        ]
    };

    pub(crate) fn configured() -> Self {
        let setting = std::env::var("CHIBURU_SOURCE_PAIR_SWEEP")
            .unwrap_or_else(|_| "ssend0-send0,send-return,send0-send0,send-jmpnot".to_owned());
        Self(
            Self::CANDIDATES
                .iter()
                .enumerate()
                .fold(0, |mask, (i, (name, _, _))| {
                    if setting == "all" || setting.split(',').any(|choice| choice == *name) {
                        mask | 1 << i
                    } else {
                        mask
                    }
                }),
        )
    }

    pub(crate) fn at(self, frame: &Activation, prior: usize) -> Option<&'static str> {
        if self.0 == 0 {
            return None;
        }
        let [first, second] = frame
            .record
            .instructions
            .get(prior..prior.checked_add(2)?)?
        else {
            return None;
        };
        if [first, second].iter().any(|row| {
            row.core_fixed.is_some()
                || row.core_operation.is_some()
                || row.aot_jump_target.is_some()
        }) {
            return None;
        }
        Self::CANDIDATES
            .iter()
            .enumerate()
            .find_map(|(i, (name, left, right))| {
                (self.0 & (1 << i) != 0 && first.op == *left && second.op == *right)
                    .then_some(*name)
            })
    }
}

/// A source leaf may be reduced only with a current receiver and ordinary Ruby dispatch.
pub(crate) fn reader(
    machine: &mut Machine,
    origin: (u64, usize),
    depth: usize,
    stop: Option<usize>,
) -> Result<bool, Failure> {
    use Opcode::*;
    let Some(frame) = crate::branch_reuse::adjacent(machine, origin, depth, stop) else {
        return Ok(false);
    };
    let row = &frame.record.instructions[frame.pc];
    let destination = match row.args.as_ref() {
        [destination, _] if matches!(row.op, SendZero | SendSelfZero) => *destination,
        [destination, _, 0] if matches!(row.op, Send | SendSelf) => *destination,
        _ => return Ok(false),
    };
    let Some(destination) = usize::try_from(destination)
        .ok()
        .filter(|&slot| slot < frame.registers.len())
    else {
        return Ok(false);
    };
    if machine.native_frame.is_some()
        || machine.projection_capture.is_some()
        || !machine.world.dispatch_unchanged()
    {
        return Ok(false);
    }
    let implicit = matches!(row.op, SendSelfZero | SendSelf);
    let receiver = machine.resolve(if implicit {
        &frame.receiver
    } else {
        &frame.registers[destination]
    });
    if !matches!(&receiver, Value::Local(id) if machine.state.heap.get(id).is_some_and(|object| object.kind == "Instance"))
    {
        return Ok(false);
    }
    let name = frame.record.symbols[row.args[1] as usize].clone();
    let pc = frame.pc;
    let Some(target) = crate::ivar_getter::instance_reader(machine, &receiver, &name, implicit)
    else {
        return Ok(false);
    };
    let Some(value) = crate::ivar_getter::read(machine, target, &receiver)? else {
        return Ok(false);
    };
    machine.resolve_registers()?;
    machine.prepare_instruction()?;
    machine.flush()?;
    machine.resume_value(value, destination, pc + 1)?;
    Ok(true)
}

pub(crate) fn protected_return(
    machine: &mut Machine,
    origin: (u64, usize),
    depth: usize,
    stop: Option<usize>,
) -> Result<Option<Completion>, Failure> {
    let Some(frame) = crate::branch_reuse::adjacent_in_protection(machine, origin, depth, stop)
    else {
        return Ok(None);
    };
    if frame.record.instructions[frame.pc].op != Opcode::Return
        || matches!(frame.return_to, crate::machine::ReturnTo::RegexpSubstitution(_))
    {
        return Ok(None);
    }
    machine.resolve_registers()?;
    machine.prepare_instruction()?;
    match machine.step_prepared()? {
        Step::Complete(value) => Ok(Some(value)),
        _ => Err("ordinary return needs a completion".into()),
    }
}

pub(crate) fn known_branch(
    machine: &mut Machine,
    origin: (u64, usize),
    depth: usize,
    stop: Option<usize>,
) -> Result<bool, Failure> {
    let Some(frame) = crate::branch_reuse::adjacent_in_protection(machine, origin, depth, stop)
    else {
        return Ok(false);
    };
    let pc = frame.pc;
    let Some(branch) = crate::branch_reuse::Branch::decode(
        &frame.record.instructions[pc],
        pc,
        &frame.flow,
        frame.registers.len(),
    ) else {
        return Ok(false);
    };
    let Some(target) = branch.destination(
        |slot| {
            frame
                .registers
                .get(slot)
                .map(|value| machine.resolve(value))
        },
        pc,
    ) else {
        return Ok(false);
    };
    if stop.is_some_and(|cut| cut <= target)
        || frame.flow.protection.get(target) != frame.flow.protection.get(pc)
    {
        return Ok(false);
    }
    branch.observe(machine, pc, target);
    machine.resolve_registers()?;
    machine.prepare_instruction()?;
    machine.stack.last_mut().unwrap().pc = target;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        flow::{Handler, Instruction, Record},
        machine::Call,
        world::World,
    };
    use serde_json::json;

    fn branch_in_handler(end: u32) -> Machine {
        handler_branch(end, Opcode::Send, Opcode::JumpNot)
    }

    fn handler_branch(end: u32, previous: Opcode, branch: Opcode) -> Machine {
        let world =
            World::new(json!({"objects": [], "ireps": [], "classes": {}, "methods": {}})).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let operations = [
            (previous.clone(), if previous == Opcode::Nop { vec![] } else { vec![1, 0, 0] }),
            (branch.clone(), if branch == Opcode::Jump { vec![1] } else { vec![1, 1] }),
            (Opcode::Nop, vec![]),
            (Opcode::ReturnNil, vec![]),
            (Opcode::ReturnNil, vec![]),
        ];
        machine.insert(Record {
            id: 1,
            nregs: 2,
            nlocals: 2,
            ilen: 5,
            instructions: operations
                .into_iter()
                .enumerate()
                .map(|(pc, (op, args))| Instruction {
                    pc: pc as u32,
                    op,
                    args: args.into(),
                    aot_jump_target: None,
                    core_fixed: None,
                    core_operation: None,
                })
                .collect(),
            catch_handlers: vec![Handler {
                kind: 1,
                begin: 0,
                end,
                target: 4,
            }],
            symbols: vec!["predicate".to_owned()],
            children: vec![],
            pool: vec![],
        });
        machine
            .enter(Call {
                rid: 1,
                receiver: Value::Nil,
                args: vec![],
                closure: Value::Nil,
                block: Value::Nil,
                entry: None,
                keywords: vec![],
                destination: 0,
            })
            .unwrap();
        machine.stack[0].pc = 1;
        machine.stack[0].registers[1] = Value::Bool(false);
        machine
    }

    #[test]
    fn handler_guards_rejoin_the_queue_with_the_ordinary_pc_and_handler_state() {
        use crate::branch_reuse::{finish, Continuation};
        for (opcode, value) in [
            (Opcode::JumpIf, Value::Bool(true)), (Opcode::JumpNot, Value::Bool(false)),
            (Opcode::JumpNil, Value::Nil), (Opcode::JumpNil, Value::int(1)), (Opcode::Jump, Value::Nil),
        ] {
            let mut machine = handler_branch(4, Opcode::Nop, opcode);
            machine.stack[0].handled.insert(0);
            crate::control_context::push(&mut machine.stack[0], (0, 4), Value::text("active"));
            machine.stack[0].registers[1] = value;
            let mut ordinary = machine.clone();
            assert!(matches!(ordinary.step().unwrap(), Step::Continue));
            assert_eq!(finish(&mut machine, (1, 0), 1, None, true, true).unwrap(), Some(Continuation::Handler));
            assert_eq!(machine.stack[0].pc, ordinary.stack[0].pc);
            assert_eq!(machine.stack[0].handled, ordinary.stack[0].handled);
            assert_eq!(machine.stack[0].visits, ordinary.stack[0].visits);
            assert_eq!(machine.stack[0].exception_contexts, ordinary.stack[0].exception_contexts);
        }
        for (end, cut) in [(4, Some(3)), (3, None)] {
            let mut machine = handler_branch(end, Opcode::Nop, Opcode::JumpNil);
            machine.stack[0].handled.insert(0);
            machine.stack[0].registers[1] = Value::Nil;
            assert_eq!(finish(&mut machine, (1, 0), 1, cut, true, true).unwrap(), None);
            assert!(machine.stack[0].visits.is_empty());
            assert!(machine.stack[0].handled.contains(&0));
        }
    }

    #[test]
    fn a_known_pair_branch_keeps_the_cut_and_exception_range() {
        let mut machine = branch_in_handler(4);
        assert!(!known_branch(&mut machine, (1, 0), 1, Some(3)).unwrap());
        assert_eq!(machine.stack[0].pc, 1);
        assert!(machine.stack[0].visits.is_empty());

        let mut outside = branch_in_handler(3);
        assert!(!known_branch(&mut outside, (1, 0), 1, None).unwrap());
        assert_eq!(outside.stack[0].pc, 1);

        let mut ordinary = machine.clone();
        assert!(matches!(ordinary.step().unwrap(), Step::Continue));
        assert!(known_branch(&mut machine, (1, 0), 1, None).unwrap());
        assert_eq!(machine.stack[0].pc, ordinary.stack[0].pc);
        assert_eq!(machine.stack[0].pc, 3);
        assert_eq!(machine.stack[0].visits, ordinary.stack[0].visits);
    }
}
