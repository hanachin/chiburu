//! Precompute the register state after a straight-line method entry with known arity.
pub(crate) mod guards;

use std::{cell::RefCell, collections::HashMap, rc::Rc};
use crate::{flow::{Flow, Record}, machine::{Call, Machine}, opcode::Opcode::*, value::Value};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Source {
    Receiver,
    Argument(usize),
    Rest,
    Block,
    Nil,
    Bool(bool),
    Symbol(usize),
}

#[derive(Clone, Debug)]
pub(crate) struct Prefix {
    pub next: usize,
    pub(super) rest_from: Option<usize>,
    assignments: Vec<(usize, Source)>,
    checks_block_given: bool,
    multiple_guards: bool,
}

impl Prefix {
    fn decode(record: &Record, flow: &Flow, arity: usize, block: bool) -> Option<Self> {
        let enter = record.instructions.first()?;
        let [spec] = enter.args.as_ref() else { return None };
        let optional = ((spec >> 13) & 31) as usize;
        let required = ((spec >> 18) & 31) as usize;
        let rest = spec & (1 << 12) != 0;
        let fixed = required + optional;
        if enter.op != Enter || spec & !((31 << 18) | (31 << 13) | (1 << 12) | 1) != 0
            || arity < required || (!rest && arity > fixed) || fixed + usize::from(rest) >= record.nregs ||
            !flow.valid || !record.catch_handlers.is_empty() || enter.aot_jump_target.is_some() ||
            enter.core_operation.is_some() || enter.core_fixed.is_some() { return None; }
        // Register zero remains self. Its value and the arguments stay symbolic.
        let slot = |arg: i64| usize::try_from(arg).ok().filter(|i| *i != 0 && *i < record.nregs);
        let mut values = vec![Source::Nil; record.nregs];
        values[0] = Source::Receiver;
        for (i, source) in values[1..1 + arity.min(fixed)].iter_mut().enumerate() {
            *source = Source::Argument(i);
        }
        if rest { values[1 + fixed] = Source::Rest; }
        if let Some(slot) = values.get_mut(1 + fixed + usize::from(rest)).filter(|_| block) {
            *slot = Source::Block;
        }
        let mut checks_block_given = false;
        // ENTER jumps over one default-argument entry per supplied optional.
        let mut i = 1 + optional.min(arity - required);
        for _ in 0..64 {
            let op = record.instructions.get(i)?;
            if op.aot_jump_target.is_some() || op.core_fixed.is_some() || op.core_operation.is_some() { break; }
            let mut next = i + 1;
            match (&op.op, op.args.as_ref()) {
                (LoadNil | LoadTrue | LoadFalse, [dst]) => {
                    values[slot(*dst)?] = match op.op { LoadTrue => Source::Bool(true), LoadFalse => Source::Bool(false), _ => Source::Nil };
                }
                (LoadSymbol, [dst, symbol]) => {
                    let index = usize::try_from(*symbol).ok()?;
                    record.symbols.get(index)?;
                    values[slot(*dst)?] = Source::Symbol(index);
                }
                (Nop, []) => {},
                (Move, [dst, src]) => {
                    if crate::call_operands::starts_moved_membership(record, i) { break; }
                    values[slot(*dst)?] = *values.get(usize::try_from(*src).ok()?)?;
                }
                (SendSelfZero, [dst, symbol]) if record.symbols.get(usize::try_from(*symbol).ok()?)?.as_str() == "block_given?" => {
                    values[slot(*dst)?] = Source::Bool(block);
                    checks_block_given = true;
                }
                (Jump, [_]) => next = flow.targets[i]?,
                (JumpIf | JumpNot | JumpNil, [src, _]) => {
                    let v = values[slot(*src)?];
                    if matches!(v, Source::Argument(_) | Source::Receiver | Source::Block | Source::Rest) { break; }
                    let truthy = !matches!(v, Source::Nil | Source::Bool(false));
                    let take = match op.op { JumpIf => truthy, JumpNot => !truthy, _ => v == Source::Nil };
                    if take { next = flow.targets[i]?; }
                }
                _ => break,
            }
            if next <= i { return None; }
            i = next;
        }
        if i >= record.instructions.len() { return None; }
        let assignments = values.into_iter().enumerate().skip(1).filter(|(_, v)| *v != Source::Nil).collect();
        // Amortize a symbolic probe only for methods with repeated checks near entry.
        let multiple_guards = record.instructions.iter().take(32)
            .filter(|ins| matches!(ins.op, JumpIf | JumpNot | JumpNil)).nth(1).is_some();
        Some(Self { next: i, rest_from: rest.then_some(arity.min(fixed)), assignments, checks_block_given, multiple_guards })
    }

    pub(crate) fn initialize(&self, registers: &mut [Value], call: &Call, rest: &Value, record: &Record) {
        for &(slot, source) in &self.assignments {
            registers[slot] = match source {
                Source::Receiver => call.receiver.clone(),
                Source::Block => call.block.clone(),
                Source::Rest => rest.clone(),
                Source::Argument(index) => call.args[index].clone(),
                Source::Bool(b) => Value::Bool(b),
                Source::Symbol(index) => Value::Symbol(record.symbols[index].as_str().into()),
                Source::Nil => Value::Nil,
            };
        }
    }
}

/// Check the exact path taken with no positional arguments, keywords or block.
pub(crate) fn reader_path(record: &Record, tail: usize) -> Option<bool> {
    if tail == 1 && record.instructions[0].args.as_ref() == [0] {
        return Some(false);
    }
    let prefix = Prefix::decode(record, &Flow::decode(record), 0, false)?;
    (prefix.rest_from.is_none() && prefix.next == tail).then_some(prefix.checks_block_given)
}

pub(crate) fn intrinsic_block_given(m: &mut Machine, receiver: &Value) -> bool {
    if m.contracts.is_none() || !matches!(receiver, Value::Local(id)
        if m.state.heap.get(id).is_some_and(|o| o.kind == "Instance")) { return false; }
    let Ok(owner) = m.world.owner(receiver, &m.state) else { return false };
    crate::exception_union::intrinsic(m, &owner, "block_given?", true).ok() == Some(true)
        && crate::dynamic::verify(m, &owner, "block_given?", true).is_ok()
}

#[derive(Clone, Debug, Default)]
pub(crate) struct Cache(RefCell<HashMap<(usize, bool), Option<Rc<Prefix>>>>);

fn guard_setup(m: &mut Machine, call: &Call, record: &Rc<Record>, flow: &Flow) -> Option<Rc<crate::call_operands::Setup>> {
    if !flow.valid || !m.source_transfers_enabled || m.contracts.is_none()
        || m.stack.is_empty() || m.native_frame.is_some() || m.projection_capture.is_some()
        || call.entry.is_none() || call.block != Value::Nil || call.closure != Value::Nil || !call.keywords.is_empty()
        || !record.children.is_empty() || !record.catch_handlers.is_empty() || !(1..=31).contains(&call.args.len())
        || record.instructions.first().is_none_or(|i| i.op != Enter || i.args.as_ref() != [(call.args.len() as i64) << 18]
            || i.aot_jump_target.is_some() || i.core_fixed.is_some() || i.core_operation.is_some())
    {
        return None;
    }
    m.world.constant_call_setup(record, flow, 1)
}

pub(crate) fn guarded_path(m: &mut Machine, call: &Call, record: &Rc<Record>, flow: &Flow)
    -> Option<(usize, usize, bool, Value)> {
    if m.region_materializations.is_some() || !starts_guard(record)
        || std::env::var_os("CHIBURU_GUARDED_ARGUMENT_ENTRY").as_deref() == Some("0".as_ref()) {
        return None;
    }
    let setup = guard_setup(m, call, record, flow)?;
    let (next, destination, truth, constant) = setup.argument_guard(m, &call.args, false)?;
    Some((next, destination, truth, constant.clone()))
}

/// Bind a fixed-arity method through a proved class guard. Both arms keep
/// their original bytecode, including the failure arm and its exceptions.
pub(crate) fn guarded_entry(m: &mut Machine, call: &Call, record: &Rc<Record>, flow: &Flow, registers: &mut [Value]) -> Option<usize> {
    let (next, destination, truth, constant) = guarded_path(m, call, record, flow)?;
    registers[1..1 + call.args.len()].clone_from_slice(&call.args);
    registers[destination] = Value::Bool(truth);
    registers[destination + 1] = constant;
    m.profile_shortcut(call.rid, "known argument guard at entry");
    Some(next)
}

#[derive(Clone, Debug)]
pub(crate) struct ArgumentReturns(Vec<(usize, usize)>);

impl ArgumentReturns {
    fn decode(record: &Record, flow: &Flow, arity: usize) -> Option<Self> {
        if !starts_guard(record) { return None; }
        let mut arms = Vec::new();
        for start in [5, flow.targets[4]?] {
            if start < 5 { continue; }
            if let Some(arg) = Self::returned_argument(record, flow, start, arity) {
                arms.push((start, arg));
            }
        }
        (!arms.is_empty()).then_some(Self(arms))
    }

    fn returned_argument(record: &Record, flow: &Flow, mut pc: usize, arity: usize) -> Option<usize> {
        let mut origins = vec![None; record.nregs];
        for (index, origin) in origins.get_mut(1..=arity)?.iter_mut().enumerate() {
            *origin = Some(index);
        }
        for _ in 0..8 {
            let ins = record.instructions.get(pc)?;
            if ins.aot_jump_target.is_some() || ins.core_fixed.is_some() || ins.core_operation.is_some() {
                return None;
            }
            let slot = |value| usize::try_from(value).ok().filter(|i| *i < record.nregs);
            match (&ins.op, ins.args.as_ref()) {
                (Move, [dst, src]) if *dst != 0 => origins[slot(*dst)?] = origins[slot(*src)?],
                (Jump, [_]) => {
                    pc = flow.targets[pc].filter(|next| *next > pc)?;
                    continue;
                }
                (Return, [value]) => return origins[slot(*value)?],
                _ => return None,
            }
            pc += 1;
        }
        None
    }
}

fn starts_guard(record: &Record) -> bool {
    crate::call_operands::starts_moved_membership(record, 1)
        && record.instructions.get(4).is_some_and(|ins| matches!(ins.op, JumpIf | JumpNot))
}

pub(crate) fn guarded_result(m: &mut Machine, call: &Call) -> Option<Value> {
    let record = m.records.get(&call.rid)?;
    let callback = m.region_materializations.is_some();
    if callback && !(m.hash_callback && m.iterator_hash_source.is_some()
        && std::env::var_os("CHIBURU_SUMMARIZE_HASH_CALLBACK_GUARDS").as_deref() != Some("0".as_ref())) {
        return None;
    }
    if !starts_guard(record)
        || std::env::var_os("CHIBURU_GUARDED_ARGUMENT_RESULT").as_deref() == Some("0".as_ref())
    {
        return None;
    }
    let record = record.clone();
    let flow = m.flow_for(&record);
    let setup = guard_setup(m, call, &record, &flow)?;
    // A fixed entry instruction gives this record one positional arity.
    let returns = flow.argument_returns.get_or_init(|| ArgumentReturns::decode(&record, &flow, call.args.len())).as_ref()?;
    let (next, _, _, _) = setup.argument_guard(m, &call.args, callback)?;
    let (_, index) = returns.0.iter().find(|(start, _)| *start == next)?;
    let value = m.resolve(&call.args[*index]);
    if !crate::decimal_integer::already_exact(&m.expressions.borrow(), &value) {
        return None;
    }
    m.profile_shortcut(call.rid, if callback {
        "argument returned after known Hash callback guard"
    } else {
        "argument returned after known guard"
    });
    Some(value)
}

pub(crate) fn applicable(m: &mut Machine, call: &Call, record: &Record, flow: &Flow) -> Option<Rc<Prefix>> {
    // Independent region analyses may install their own initial registers and stop PC.
    if m.stack.is_empty() || !call.keywords.is_empty() || call.args.len() > 62 { return None; }
    let block_call = matches!(call.closure, Value::Block { .. });
    if block_call {
        let [spec] = record.instructions.first()?.args.as_ref() else { return None };
        let positional = ((spec >> 18) & 31) + ((spec >> 13) & 31) + ((spec >> 12) & 1);
        // Non-strict blocks can unpack a single Array or normalize an argument.
        if positional > 1 && call.args.len() == 1 && matches!(call.closure, Value::Block { strict: false, .. }) {
            return None;
        }
    } else if call.entry.is_none() || call.closure != Value::Nil { return None; }
    let shape = (call.args.len(), call.block != Value::Nil);
    let prefix = flow.call_prefix.0.borrow_mut().entry(shape)
        .or_insert_with(|| Prefix::decode(record, flow, shape.0, shape.1).map(Rc::new)).clone()?;
    if !m.source_transfers_enabled && (block_call || prefix.rest_from.is_some()) { return None; }
    if prefix.checks_block_given && (block_call || !intrinsic_block_given(m, &call.receiver)) { return None; }
    Some(prefix)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn fixed_arguments_keep_their_identity_and_stop_before_an_unknown_test() {
        let record: Record = serde_json::from_value(json!({
            "id":3, "nregs":5, "ilen":13, "instructions":[
                {"pc":0,"op":"ENTER","args":[262144]}, {"pc":4,"op":"MOVE","args":[2,1]},
                {"pc":7,"op":"JMPIF","args":[2,1]}, {"pc":11,"op":"RETTRUE"}, {"pc":12,"op":"RETFALSE"}]
        })).unwrap();
        let p = Prefix::decode(&record, &Flow::decode(&record), 1, false).unwrap();

        assert_eq!(p.next, 2);
        let arg = Value::Local(42);
        let call = Call { rid: 3, receiver: Value::Local(6), args: vec![arg.clone()],
            block: Value::Nil, closure: Value::Nil, keywords: vec![], entry: Some("X#test".into()), destination: 1 };
        let mut registers = vec![Value::Nil; 5];
        registers[0] = call.receiver.clone();
        p.initialize(&mut registers, &call, &Value::Nil, &record);
        assert_eq!(registers, [call.receiver, arg.clone(), arg, Value::Nil, Value::Nil]);
    }

    #[test]
    fn rest_and_block_entry_match_the_interpreted_frame() {
        use crate::{machine::Step, world::World};

        let mut root = Machine::new(World::new(json!({
            "objects": [], "classes": {}, "methods": {}, "ireps": [
                {"id":1,"nregs":2,"ilen":1,"instructions":[{"pc":0,"op":"RETSELF"}]},
                {"id":2,"nregs":6,"ilen":3,"instructions":[{"pc":0,"op":"ENTER","args":[266241]},
                    {"pc":1,"op":"MOVE","args":[4,2]}, {"pc":2,"op":"RETURN","args":[4]}]},
                {"id":3,"nregs":5,"ilen":3,"instructions":[{"pc":0,"op":"ENTER","args":[262144]},
                    {"pc":1,"op":"MOVE","args":[3,1]}, {"pc":2,"op":"RETURN","args":[3]}]}
            ]
        })).unwrap()).unwrap();
        let mut call = Call { rid: 1, receiver: Value::Nil, args: vec![], block: Value::Nil,
            closure: Value::Nil, keywords: vec![], entry: Some("Example#outer".into()), destination: 0 };
        root.enter(call.clone()).unwrap();
        let closure = |rid| Value::Block { rid, receiver: Box::new(Value::Nil),
            frame: root.stack[0].frame.local().unwrap(), incoming: Box::new(Value::Nil), strict: false, copy: None };
        for (rid, is_block, args) in [(2, false, vec![Value::int(1)]),
            (2, false, vec![Value::int(1), Value::int(2), Value::int(3)]),
            (2, true, vec![Value::int(1), Value::int(2)]), (3, true, vec![Value::int(7)])]
        {
            call.rid = rid;
            call.entry = (!is_block).then(|| "Example#collect".into());
            call.closure = if is_block { closure(rid) } else { Value::Nil };
            call.args = args;
            call.block = closure(3);
            let mut fast = root.clone();
            let mut ordinary = root.clone();
            ordinary.source_transfers_enabled = false;
            ordinary.enter(call.clone()).unwrap();
            assert_eq!(ordinary.stack[1].pc, 0);
            fast.enter(call.clone()).unwrap();
            assert_eq!(fast.stack[1].pc, 2);
            for _ in 0..2 { assert!(matches!(ordinary.step().unwrap(), Step::Continue)); }
            assert_eq!(fast.stack[1].registers, ordinary.stack[1].registers);
            if rid == 2 {
                let rest = &fast.stack[1].registers[2];
                assert_eq!(rest, &fast.stack[1].registers[4]);
                assert_eq!(fast.state.object(rest).unwrap().data, call.args[1..]);
                assert_eq!(ordinary.state.object(rest).unwrap().data, call.args[1..]);
            }
        }
        call.rid = 2;
        call.entry = None;
        call.closure = closure(2);
        call.args = vec![Value::int(5)];
        let mut ambiguous = root.clone();
        ambiguous.enter(call.clone()).unwrap();
        assert_eq!(ambiguous.stack[1].pc, 0);
        call.closure = Value::Nil;
        call.entry = Some("Example#collect".into());
        call.args.clear();
        let mut missing = root;
        missing.enter(call).unwrap();
        assert_eq!(missing.stack[1].pc, 0);
        assert!(matches!(missing.step(), Err(crate::builtins::Failure::Ruby(_))));
    }

    #[test]
    fn fixed_prefix_leaves_the_operand_move_for_a_membership_test() {
        let record: Record = serde_json::from_value(json!({
            "id":3, "nregs":5, "ilen":17, "symbols":["String", "is_a?"], "instructions":[
                {"pc":0,"op":"ENTER","args":[262144]}, {"pc":4,"op":"MOVE","args":[2,1]},
                {"pc":7,"op":"GETCONST","args":[3,0]}, {"pc":10,"op":"SEND","args":[2,1,1]},
                {"pc":14,"op":"RETURN","args":[2]}]
        })).unwrap();
        let p = Prefix::decode(&record, &Flow::decode(&record), 1, false).unwrap();
        assert_eq!(p.next, 1);
        assert_eq!(p.assignments, [(1, Source::Argument(0))]);
    }

    #[test]
    fn omitted_arguments_take_the_default_path_and_preserve_false_registers() {
        let raw = json!({"id":7,"nregs":5,"ilen":21,"symbols":["block_given?"],"instructions":[
            {"pc":0,"op":"ENTER","args":[8193]}, {"pc":4,"op":"JMP","args":[3]},
            {"pc":7,"op":"JMP","args":[2]}, {"pc":10,"op":"LOADNIL","args":[1]},
            {"pc":12,"op":"SSEND0","args":[3,0]}, {"pc":15,"op":"JMPNOT","args":[3,1]},
            {"pc":19,"op":"RETTRUE"}, {"pc":20,"op":"RETFALSE"}]});
        let prefix = |raw: serde_json::Value, arity, block| {
            let record: Record = serde_json::from_value(raw).unwrap();
            Prefix::decode(&record, &Flow::decode(&record), arity, block)
        };
        let result = prefix(raw.clone(), 0, false).unwrap();
        assert_eq!(result.next, 7);
        assert_eq!(result.assignments, [(3, Source::Bool(false))]);
        assert!(result.checks_block_given);
        let supplied = prefix(raw.clone(), 1, true).unwrap();
        assert_eq!(supplied.next, 6);
        assert_eq!(supplied.assignments, [(1, Source::Argument(0)), (2, Source::Block), (3, Source::Bool(true))]);
        assert!(supplied.checks_block_given);
        assert!(prefix(raw.clone(), 2, false).is_none());
        for spec in [1 << 7, 2, 1 << 23] {
            let mut other = raw.clone();
            other["instructions"][0]["args"] = json!([spec]);
            assert!(prefix(other, 0, true).is_none());
        }
        let mut annotated = raw.clone();
        annotated["instructions"][4]["core_operation"] = json!("custom operation");
        assert_eq!(prefix(annotated, 0, false).unwrap().next, 4);
        let mut other = raw;
        other["instructions"][5]["args"] = json!([3,-7]);
        assert!(prefix(other, 0, false).is_none());
    }
}
