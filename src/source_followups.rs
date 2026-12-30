//! Continue source steps whose inputs prove that no new queue decision is needed.
use crate::{
    builtins::Failure,
    machine::{Activation, Completion, Machine, Step},
    opcode::Opcode,
    value::Value,
};

#[derive(Clone, Copy)]
enum Followup {
    NilRaise,
    ObjectClass,
    SymbolIntern,
    KeywordArgument,
    HandlerConstant,
    HandlerReference,
    HandlerClosure,
    BlockReturn,
    ArrayConcat,
    TransferConstant,
    PendingRaise,
    UnwindJump,
    ProtectedWrite,
    TransferReference,
    RescueConstant,
    HandlerHash,
    StringConcat,
    ArrayPush,
    ResponseQuery,
    ClassReader,
    LocalArrayRead,
    LoopBackedge,
    ScalarHashRead,
    ClassCaseTest,
    BooleanNegation,
}

impl Followup {
    const EXISTING: [Self; 10] = [
        Self::NilRaise,
        Self::ObjectClass,
        Self::SymbolIntern,
        Self::KeywordArgument,
        Self::HandlerConstant,
        Self::HandlerReference,
        Self::HandlerClosure,
        Self::BlockReturn,
        Self::ArrayConcat,
        Self::TransferConstant,
    ];

    const ADDITIONAL: [Self; 15] = [
        Self::PendingRaise,
        Self::UnwindJump,
        Self::ProtectedWrite,
        Self::TransferReference,
        Self::RescueConstant,
        Self::HandlerHash,
        Self::StringConcat,
        Self::ArrayPush,
        Self::ResponseQuery,
        Self::ClassReader,
        Self::LocalArrayRead,
        Self::LoopBackedge,
        Self::ScalarHashRead,
        Self::ClassCaseTest,
        Self::BooleanNegation,
    ];

    fn name(self) -> &'static str {
        match self {
            Self::NilRaise => "nil_raise",
            Self::ObjectClass => "object_class",
            Self::SymbolIntern => "symbol_intern",
            Self::KeywordArgument => "keyword_argument",
            Self::HandlerConstant => "handler_constant",
            Self::HandlerReference => "handler_reference",
            Self::HandlerClosure => "handler_closure",
            Self::BlockReturn => "block_return",
            Self::ArrayConcat => "array_concat",
            Self::TransferConstant => "transfer_constant",
            Self::PendingRaise => "pending_raise",
            Self::UnwindJump => "unwind_jump",
            Self::ProtectedWrite => "protected_write",
            Self::TransferReference => "transfer_reference",
            Self::RescueConstant => "rescue_constant",
            Self::HandlerHash => "handler_hash",
            Self::StringConcat => "string_concat",
            Self::ArrayPush => "array_push",
            Self::ResponseQuery => "response_query",
            Self::ClassReader => "class_reader",
            Self::LocalArrayRead => "local_array_read",
            Self::LoopBackedge => "loop_backedge",
            Self::ScalarHashRead => "scalar_hash_read",
            Self::ClassCaseTest => "class_case_test",
            Self::BooleanNegation => "boolean_negation",
        }
    }

    fn of(op: &Opcode, handler: bool, after_transfer: bool) -> Option<Self> {
        use Opcode::*;
        Some(match op {
            RaiseIf => Self::NilRaise,
            ObjectClass => Self::ObjectClass,
            Intern => Self::SymbolIntern,
            KeywordArg => Self::KeywordArgument,
            GetConstant | GetQualifiedConstant if handler => Self::HandlerConstant,
            GetConstant | GetQualifiedConstant if after_transfer => Self::TransferConstant,
            GetIvar | GetUpvar | LoadSelf if handler => Self::HandlerReference,
            Block | Lambda if handler => Self::HandlerClosure,
            ReturnBlock => Self::BlockReturn,
            ArrayConcat => Self::ArrayConcat,
            JumpUnwind => Self::UnwindJump,
            SetIvar if handler => Self::ProtectedWrite,
            GetIvar | GetUpvar | LoadSelf if after_transfer => Self::TransferReference,
            Rescue => Self::RescueConstant,
            Hash if handler => Self::HandlerHash,
            StringConcat => Self::StringConcat,
            ArrayPush => Self::ArrayPush,
            Send => Self::ResponseQuery,
            Jump => Self::LoopBackedge,
            _ => return None,
        })
    }
}

#[derive(Clone, Copy)]
pub(crate) struct Followups(u32);

impl Followups {
    pub(crate) fn configured() -> Self {
        let current =
            std::env::var("CHIBURU_SOURCE_FOLLOWUPS").unwrap_or_else(|_| "all".to_owned());
        let additional = std::env::var("CHIBURU_ADDITIONAL_SOURCE_FOLLOWUPS")
            .unwrap_or_else(|_| "all".to_owned());
        Self(
            Self::select(&Followup::EXISTING, &current)
                | Self::select(&Followup::ADDITIONAL, &additional),
        )
    }

    fn select(kinds: &[Followup], setting: &str) -> u32 {
        kinds
            .iter()
            .copied()
            .filter(|kind| setting == "all" || setting.split(',').any(|name| name == kind.name()))
            .fold(0, |mask, kind| mask | (1 << kind as u32))
    }

    fn includes(self, kind: Followup) -> bool {
        self.0 & (1 << kind as u32) != 0
    }

    pub(crate) fn may_continue(self, op: &Opcode) -> bool {
        use Opcode::*;
        Followup::of(op, true, false).is_some_and(|kind| self.includes(kind))
            || *op == RaiseIf && self.includes(Followup::PendingRaise)
            || matches!(op, GetConstant | GetQualifiedConstant)
                && self.includes(Followup::RescueConstant)
    }

    pub(crate) fn next(
        self,
        m: &mut Machine,
        origin: (u64, usize),
        depth: usize,
        stop: Option<usize>,
        after_transfer: bool,
    ) -> Result<Option<(&'static str, Option<Completion>)>, Failure> {
        if self.0 == 0 {
            return Ok(None);
        }
        let Some(frame) = m.stack.last() else {
            return Ok(None);
        };
        let pc = frame.pc;
        // The loop owns the entry state. Following the first read here
        // would let a recursive append allocate a second set of rows
        // before the loop has chosen the shared element layout.
        if frame.flow.loop_headers.contains(&pc) && crate::source_while::can_outline(m, frame) {
            return Ok(None);
        }
        let Some(row) = frame.record.instructions.get(pc) else {
            return Ok(None);
        };
        let handler = !frame.handled.is_empty() || !frame.exception_contexts.is_empty();
        let destination = register_index(frame, row.args.first().copied());
        let selector = || row.args.get(1)
            .and_then(|&index| frame.record.symbols.get(index as usize)).map(String::as_str);
        let kind = match row.op {
            Opcode::RaiseIf
                if destination
                    .is_some_and(|slot| m.resolve(&frame.registers[slot]) != Value::Nil) =>
            {
                Some(Followup::PendingRaise)
            }
            Opcode::GetConstant | Opcode::GetQualifiedConstant
                if self.includes(Followup::RescueConstant)
                    && frame
                        .record
                        .instructions
                        .get(pc + 1)
                        .is_some_and(|next| next.op == Opcode::Rescue) =>
            {
                Some(Followup::RescueConstant)
            }
            Opcode::SendZero if destination.is_some_and(|slot| {
                matches!(frame.registers[slot], Value::Class(_))
                    || row.args.get(1).and_then(|&index| frame.record.symbols.get(index as usize))
                        .is_some_and(|name| name == "superclass")
            }) => Some(Followup::ClassReader),
            Opcode::SendZero | Opcode::SendSelfZero if matches!(selector(), Some("length" | "size" | "empty?")) =>
                Some(Followup::LocalArrayRead),
            Opcode::Send | Opcode::SendSelf if row.args.get(2) == Some(&1)
                && matches!(selector(), Some("[]" | "at"))
                && destination.and_then(|slot| frame.registers.get(slot + 1))
                    .is_some_and(|key| matches!(key, Value::Integer(_))) => Some(Followup::LocalArrayRead),
            Opcode::Send | Opcode::SendSelf if row.args.get(2) == Some(&1)
                && selector() == Some("[]") => Some(Followup::ScalarHashRead),
            Opcode::Send if row.args.get(2) == Some(&1) && selector() == Some("===")
                && destination.is_some_and(|slot| matches!(frame.registers[slot], Value::Class(_))) =>
                Some(Followup::ClassCaseTest),
            Opcode::SendZero if selector() == Some("!")
                && destination.is_some_and(|slot| matches!(frame.registers[slot], Value::Bool(_))) =>
                Some(Followup::BooleanNegation),
            _ => Followup::of(&row.op, handler, after_transfer),
        };
        let Some(kind) = kind.filter(|&kind| self.includes(kind)) else {
            return Ok(None);
        };
        if row.core_fixed.is_some()
            || row.core_operation.is_some()
            || row.aot_jump_target.is_some()
            || crate::branch_reuse::adjacent_in_protection(m, origin, depth, stop).is_none()
        {
            return Ok(None);
        }
        let write = match kind {
            Followup::ClassCaseTest => {
                let Some(destination) = destination else { return Ok(None) };
                if !crate::call_operands::finish_class_case_test(m, destination)? {
                    return Ok(None);
                }
                m.counts.calls += 1;
                return Ok(Some((kind.name(), None)));
            }
            Followup::BooleanNegation => {
                let Some(destination) = destination else { return Ok(None) };
                let Value::Bool(value) = m.resolve(&frame.registers[destination])
                    else { return Ok(None) };
                let owner = if value { "TrueClass" } else { "FalseClass" };
                if m.contracts.is_none() || m.native_frame.is_some() || m.projection_capture.is_some()
                    || !m.world.dispatch_unchanged()
                    || !matches!(m.world.lookup(owner, "!", false, true, false, None), Ok(None))
                    || crate::dynamic::verify(m, owner, "!", false).is_err()
                {
                    return Ok(None);
                }
                None
            }
            Followup::LocalArrayRead => {
                let (Some(destination), Some(selector)) = (destination, selector()) else { return Ok(None) };
                let implicit = matches!(row.op, Opcode::SendSelfZero | Opcode::SendSelf);
                let receiver = m.resolve(if implicit { &frame.receiver } else { &frame.registers[destination] });
                let element = if matches!(row.op, Opcode::Send | Opcode::SendSelf) {
                    let Some(index) = frame.registers.get(destination + 1) else { return Ok(None) };
                    Some(m.resolve(index))
                } else { None };
                let selector = selector.to_owned();
                if !crate::array_core::local_read_ready(m, &receiver, &selector, element.as_ref(), implicit) {
                    return Ok(None);
                }
                None
            }
            Followup::ScalarHashRead => {
                let Some(destination) = destination else { return Ok(None) };
                let Some(key) = frame.registers.get(destination + 1) else { return Ok(None) };
                let implicit = row.op == Opcode::SendSelf;
                let receiver = m.resolve(if implicit { &frame.receiver } else { &frame.registers[destination] });
                let key = m.resolve(key);
                if !crate::hash_keys::read_ready(m, &receiver, &key, implicit) {
                    return Ok(None);
                }
                None
            }
            Followup::ClassReader => {
                let Some(destination) = destination else { return Ok(None) };
                let Some(selector) = row.args.get(1).and_then(|index| frame.record.symbols.get(*index as usize)).cloned()
                    else { return Ok(None) };
                let receiver = m.resolve(&frame.registers[destination]);
                let Some(value) = crate::ivar_getter::class_reader(m, &receiver, &selector)?
                    else { return Ok(None) };
                m.resolve_registers()?;
                m.prepare_instruction()?;
                m.flush()?;
                m.counts.calls += 1;
                m.resume_value(value, destination, pc + 1)?;
                return Ok(Some((kind.name(), None)));
            }
            Followup::ResponseQuery => {
                let applied = crate::reflection::finish_response(m, origin, depth, stop)?;
                return Ok(applied.then_some((kind.name(), None)));
            }

            Followup::RescueConstant if row.op == Opcode::Rescue => {
                let matched = crate::block_reuse::finish_rescue_match(m, origin, depth, stop)?;
                return Ok(matched.then_some((kind.name(), None)));
            }
            Followup::ProtectedWrite => {
                let written = crate::block_reuse::finish_protected_write(m, origin, depth)?;
                return Ok(written.then_some((kind.name(), None)));
            }
            Followup::HandlerHash => {
                let applied = crate::block_reuse::finish_handler_hash(m, origin, depth)?;
                return Ok(applied.then_some((kind.name(), None)));
            }
            Followup::HandlerConstant
            | Followup::TransferConstant
            | Followup::HandlerReference
            | Followup::TransferReference
            | Followup::RescueConstant => {
                let constant = !matches!(
                    kind,
                    Followup::HandlerReference | Followup::TransferReference
                );
                let Some(write) = crate::block_reuse::followup_read(
                    m,
                    constant,
                    matches!(kind, Followup::RescueConstant),
                ) else {
                    return Ok(None);
                };
                Some(write)
            }
            Followup::SymbolIntern => {
                let Some(destination) = destination else {
                    return Ok(None);
                };
                let input = m.resolve(&frame.registers[destination]);
                let Some(value) = m.intern_symbol(&input).ok() else {
                    return Ok(None);
                };
                Some((destination, value))
            }
            Followup::StringConcat => {
                if !destination.is_some_and(|slot| string_concat_ready(m, slot)) {
                    return Ok(None);
                }
                None
            }
            _ if !ready(m, frame, row, kind, destination) => return Ok(None),
            _ => None,
        };

        m.resolve_registers()?;
        m.prepare_instruction()?;
        let completion = if let Some((destination, value)) = write {
            m.resume_value(value, destination, pc + 1)?;
            None
        } else {
            match m.step_prepared()? {
                Step::Continue => None,
                Step::Complete(completion) => Some(completion),
                _ => return Err(format!(
                    "source followup {} requires a queue decision at {}:{pc}", kind.name(), origin.0,
                ).into()),
            }
        };
        Ok(Some((kind.name(), completion)))
    }
}

fn register_index(frame: &Activation, slot: Option<i64>) -> Option<usize> {
    usize::try_from(slot?)
        .ok()
        .filter(|&slot| slot < frame.registers.len())
}

fn ready(
    m: &Machine,
    frame: &Activation,
    row: &crate::flow::Instruction,
    kind: Followup,
    destination: Option<usize>,
) -> bool {
    let operand = || destination.map(|slot| m.resolve(&frame.registers[slot]));
    match kind {
        Followup::LoopBackedge => m.source_loop.is_none()
            && frame.flow.targets.get(frame.pc).copied().flatten().is_some_and(|target| {
                target < frame.pc && frame.flow.protection[target] == frame.flow.protection[frame.pc]
                    // The queue must see a backedge it might outline as a Wasm loop.
                    && !crate::source_while::can_outline(m, frame)
            }),
        Followup::NilRaise => operand() == Some(Value::Nil),
        Followup::PendingRaise => operand().is_some_and(|pending| {
            matches!(
                crate::continuation_boundary::completion(pending),
                Ok(Some(_))
            )
        }),
        Followup::UnwindJump => !crate::source_while::can_outline(m, frame) && frame
            .flow
            .targets
            .get(frame.pc)
            .is_some_and(Option::is_some),
        Followup::ObjectClass => destination.is_some(),
        Followup::KeywordArgument => destination.is_some() && keyword_available(m, frame, row),
        Followup::HandlerClosure => {
            destination.is_some()
                && row
                    .args
                    .get(1)
                    .copied()
                    .and_then(|child| usize::try_from(child).ok())
                    .is_some_and(|child| {
                        child < frame.record.children.len() && frame.frame.local().is_ok()
                    })
        }
        Followup::ArrayConcat => destination.is_some_and(|slot| array_concat_ready(m, frame, slot)),
        Followup::ArrayPush => destination.is_some_and(|slot| {
            let target = m.resolve(&frame.registers[slot]);
            let window = row
                .args
                .get(1)
                .and_then(|&count| usize::try_from(count).ok())
                .and_then(|count| (slot + 1).checked_add(count));
            window.is_some_and(|end| end <= frame.registers.len())
                && (target == Value::Nil
                    || private_array(m, &target) && crate::array_edits::mutable(m, &target).is_ok())
        }),
        Followup::BlockReturn => {
            destination.is_some()
                && (matches!(
                    frame.closure,
                    Value::Nil | Value::Block { strict: true, .. }
                ) || m
                    .state
                    .object(&frame.frame)
                    .ok()
                    .and_then(|object| object.ivars.get("return_home"))
                    .is_some_and(|home| {
                        m.stack.iter().any(|frame| frame.frame == *home)
                            || m.outer_homes.contains(home)
                    }))
        }
        _ => unreachable!("followup handled as a register write"),
    }
}

fn keyword_available(m: &Machine, frame: &Activation, row: &crate::flow::Instruction) -> bool {
    let Some(pairs) = m
        .state
        .object(&frame.frame)
        .ok()
        .and_then(|object| object.ivars.get("keywords"))
        .and_then(|keywords| m.state.object(keywords).ok())
        .map(|keywords| &keywords.pairs)
    else {
        return false;
    };
    let Some(name) = row
        .args
        .get(1)
        .and_then(|&symbol| usize::try_from(symbol).ok())
        .and_then(|symbol| frame.record.symbols.get(symbol))
    else {
        return false;
    };
    pairs
        .iter()
        .any(|(key, _)| matches!(key, Value::Symbol(key) if key.as_ref() == name))
}

fn array_concat_ready(m: &Machine, frame: &Activation, destination: usize) -> bool {
    let target = m.resolve(&frame.registers[destination]);
    let Some(tail) = frame
        .registers
        .get(destination + 1)
        .map(|tail| m.resolve(tail))
    else {
        return false;
    };
    private_array(m, &tail)
        && (target == Value::Nil
            || private_array(m, &target) && crate::array_edits::mutable(m, &target).is_ok())
}

fn private_array(m: &Machine, value: &Value) -> bool {
    value.local().ok().is_some_and(|id| {
        !m.state.runtime_arrays.contains_key(&id)
            && m.state
                .object(value)
                .is_ok_and(|object| object.kind == "Array")
    })
}

fn string_concat_ready(m: &mut Machine, destination: usize) -> bool {
    let frame = m.stack.last().unwrap();
    let Some(right) = frame.registers.get(destination + 1) else {
        return false;
    };
    let left = m.resolve(&frame.registers[destination]);
    let right = m.resolve(right);
    [&left, &right]
        .iter()
        .all(|value| crate::expr::types(value) == Some(crate::expr::Types::BYTES))
        // String#to_s may take an ordered snapshot even when its return
        // type and encoding are already known. Schedule that action.
        && !crate::predicate_values::needs_snapshot(m, &right, false)
        && crate::branch_facts::compatible_strings(m, &left, &right)
        && matches!(
            m.world.lookup("String", "to_s", false, true, false, None),
            Ok(None)
        )
        && crate::dynamic::verify(m, "String", "to_s", false).is_ok()
        && crate::dynamic::verify(m, "String", "+", false).is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{flow::Record, machine::Call, world::World};
    use serde_json::json;

    #[test]
    fn boolean_negation_continuation_respects_cuts_and_ruby_overrides() {
        for overridden in [false, true] {
            let mut snapshot = json!({
                "objects": [], "classes": {
                    "Object": {"id":1}, "TrueClass": {"id":2,"super":1},
                }, "methods": {}, "ireps": [
                    {"id": 7, "nregs": 2, "ilen": 3, "symbols": ["!"], "instructions": [
                        {"pc": 0, "op": "LOADTRUE", "args": [1]},
                        {"pc": 1, "op": "SEND0", "args": [1, 0]},
                        {"pc": 2, "op": "RETURN", "args": [1]},
                    ]},
                    {"id": 8, "nregs": 2, "ilen": 2, "instructions": [
                        {"pc": 0, "op": "ENTER", "args": [0]},
                        {"pc": 1, "op": "RETTRUE", "args": []},
                    ]},
                ],
            });
            if overridden {
                snapshot["methods"]["TrueClass#!"] = json!(8);
            }
            let mut world = World::new(snapshot).unwrap();
            world.cache_analysis();
            let mut m = Machine::with_baseline(world.clone(), world).unwrap();
            m.enter(Call {
                rid: 7, receiver: Value::Nil, args: vec![], closure: Value::Nil, block: Value::Nil,
                entry: None, keywords: vec![], destination: 0,
            }).unwrap();
            assert!(matches!(m.step().unwrap(), Step::Continue));
            let followups = Followups(Followups::select(&Followup::ADDITIONAL, "boolean_negation"));
            assert!(followups.next(&mut m, (7, 0), 1, Some(1), false).unwrap().is_none());
            let mut ordinary = m.clone();
            // Dispatch the reference call without folding the overridden reader.
            ordinary.ivar_readers.clear();
            let expected = ordinary.step().unwrap();
            let continued = followups.next(&mut m, (7, 0), 1, None, false).unwrap();
            if overridden {
                assert!(matches!(expected, Step::Call(call) if call.rid == 8));
                assert!(continued.is_none());
                assert_eq!(m.stack[0].pc, 1);
                assert!(matches!(m.step().unwrap(), Step::Continue));
                assert_eq!(m.inlined_getters, 1);
                assert_eq!(m.stack[0].registers[1], Value::Bool(true));
            } else {
                assert!(matches!(expected, Step::Continue));
                assert!(matches!(continued, Some(("boolean_negation", None))));
                assert_eq!(m.stack[0].registers, ordinary.stack[0].registers);
                assert_eq!(m.stack[0].visits, ordinary.stack[0].visits);
                assert_eq!(m.stack[0].pc, ordinary.stack[0].pc);
                assert_eq!(m.stack[0].registers[1], Value::Bool(false));
            }
        }
    }

    #[test]
    fn nil_raise_continuation_preserves_pending_transfers_and_stops() {
        let mut m = Machine::new(
            World::new(json!({
                "objects": [], "ireps": [], "classes": {}, "methods": {},
            }))
            .unwrap(),
        )
        .unwrap();
        let record: Record = serde_json::from_value(json!({
            "id": 1, "nregs": 3, "nlocals": 2, "ilen": 3, "catch_handlers": [],
            "children": [], "symbols": [], "pool": [], "instructions": [
                {"pc": 0, "op": "NOP", "args": []},
                {"pc": 1, "op": "RAISEIF", "args": [1]},
                {"pc": 2, "op": "RETNIL", "args": []},
            ],
        }))
        .unwrap();
        m.insert(record);
        m.enter(Call {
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
        assert!(matches!(m.step().unwrap(), Step::Continue));
        let followups = Followups(Followups::select(&Followup::EXISTING, "nil_raise"));
        let frame = m.stack[0].frame.clone();
        let pending = Value::Transfer {
            kind: "return".into(),
            value: Box::new(Value::int(42)),
            target: Box::new(Value::Nil),
        };
        m.stack[0].registers[1] = pending.clone();
        assert!(followups
            .next(&mut m, (1, 0), 1, None, false)
            .unwrap()
            .is_none());
        assert_eq!(m.stack[0].registers[1], pending);
        assert_eq!(m.stack[0].pc, 1);
        let mut with_pending = m.clone();
        let pending_followup = Followups(Followups::select(&Followup::ADDITIONAL, "pending_raise"));
        assert!(pending_followup
            .next(&mut with_pending, (1, 0), 1, Some(1), false)
            .unwrap()
            .is_none());
        assert!(matches!(
            pending_followup.next(&mut with_pending, (1, 0), 1, Some(2), false),
            Ok(Some(("pending_raise", Some(Completion::Control(value))))) if value == pending
        ));
        assert_eq!(with_pending.stack[0].pc, 1);
        m.stack[0].registers[1] = Value::Nil;
        assert!(followups
            .next(&mut m, (1, 0), 1, Some(1), false)
            .unwrap()
            .is_none());
        let mut ordinary = m.clone();
        assert!(matches!(ordinary.step().unwrap(), Step::Continue));
        assert!(matches!(
            followups.next(&mut m, (1, 0), 1, Some(2), false),
            Ok(Some(("nil_raise", None)))
        ));
        assert_eq!(m.stack[0].registers, ordinary.stack[0].registers);
        assert_eq!(m.stack[0].visits, ordinary.stack[0].visits);
        assert_eq!(m.stack[0].pc, ordinary.stack[0].pc);
        assert_eq!(
            m.state.object(&frame).unwrap().data,
            ordinary.state.object(&frame).unwrap().data
        );
    }
}
