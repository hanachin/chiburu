//! Reuse a checked path through positional argument validation. Run the normal
//! instruction semantics once on opaque inputs, without any caller heap facts.
use super::{Call, Machine, Prefix, Record, Value};
use crate::{
    expr::{self, Expr, Types},
    machine::Step,
    opcode::Opcode::*,
    projection_reads::dependencies::stable_dispatch,
};
use std::{cell::RefCell, collections::HashMap, rc::Rc};

#[derive(Clone, Debug, Eq, PartialEq)]
enum Input {
    String,
    Scalar(Value),
}

#[derive(Debug)]
enum Binding {
    Argument(usize),
    Constant(Value),
}

#[derive(Debug)]
struct Path {
    next: usize,
    registers: Vec<(usize, Binding)>,
}

#[derive(Debug)]
struct Entry {
    record: Rc<Record>,
    name: String,
    inputs: Vec<Input>,
    path: Option<Rc<Path>>,
}

// One admission pass, shared by its branches. Bound both unsuccessful and
// successful probes, even when callers pass many distinct integer literals.
#[derive(Clone, Debug, Default)]
pub(crate) struct Cache(Rc<RefCell<HashMap<u64, Vec<Entry>>>>);

const PROBE_LIMIT: u64 = 64;

pub(crate) fn apply(
    m: &mut Machine, call: &Call, record: &Rc<Record>, prefix: &Prefix, registers: &mut [Value],
) -> Option<usize> {
    if !prefix.multiple_guards || !m.source_transfers_enabled || !m.building_graph()
        || m.projection_capture.is_some() || m.contracts.is_none()
        || call.block != Value::Nil || call.closure != Value::Nil
        || !stable_dispatch(m)
    {
        return None;
    }
    let name = call.entry.as_ref()?;
    let inputs = call.args.iter().map(|v| match v {
        Value::Integer(n) if n.bits() <= 32 => Some(Input::Scalar(v.clone())),
        Value::Bool(_) | Value::Nil => Some(Input::Scalar(v.clone())),
        _ if expr::types(v) == Some(Types::BYTES) && m.resolve(v) == *v => Some(Input::String),
        _ => None,
    }).collect::<Option<Vec<_>>>()?;
    if !inputs.contains(&Input::String) { return None; }

    let cache = m.argument_prefixes.clone();
    let mut cache = cache.0.borrow_mut();
    let entries = cache.entry(record.id).or_default();
    let path = if let Some(entry) = entries.iter().find(|e|
        Rc::ptr_eq(&e.record, record) && &e.name == name && e.inputs == inputs)
    {
        entry.path.clone()?
    } else {
        if entries.len() >= 8 { return None; }
        let mut probe = m.summary_probe(PROBE_LIMIT);
        // Account for the work without adding a fictitious caller to the census.
        probe.profile_run.methods = None;
        probe.source_transfers_enabled = false;
        let path = probe_path(&mut probe, call.clone(), &inputs).map(Rc::new);
        m.nested_analysis_visits += probe.counts.instructions;
        entries.push(Entry { record: record.clone(), name: name.clone(), inputs, path: path.clone() });
        path?
    };
    for (slot, binding) in &path.registers {
        registers[*slot] = match binding {
            Binding::Argument(i) => call.args[*i].clone(),
            Binding::Constant(value) => value.clone(),
        };
    }
    m.profile_shortcut(record.id, "known argument prefix");
    Some(path.next)
}

fn probe_path(probe: &mut Machine, mut call: Call, inputs: &[Input]) -> Option<Path> {
    call.receiver = Value::Nil; // No instruction below may read self.
    call.args = inputs.iter().map(|input| match input {
        Input::String => probe.expressions.borrow_mut().fresh(
            Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false },
            Types::BYTES,
        ),
        Input::Scalar(v) => v.clone(),
    }).collect();
    probe.enter(call).ok()?;
    let mut guards = 0;
    for _ in 0..PROBE_LIMIT {
        if !allowed(probe) { break; }
        let frame = probe.stack.last()?;
        let pc = frame.pc;
        if matches!(frame.record.instructions[pc].op, JumpIf | JumpNot | JumpNil) { guards += 1; }
        if !matches!(probe.step(), Ok(Step::Continue)) || probe.stack.last()?.pc <= pc {
            return None;
        }
    }
    let frame = probe.stack.last()?;
    if guards < 2 || frame.pc >= frame.record.instructions.len() { return None; }
    let mut registers = Vec::new();
    for (slot, value) in frame.registers.iter().enumerate().skip(1) {
        let binding = match value {
            Value::Nil => continue,
            Value::Integer(_) | Value::Bool(_) | Value::Class(_) => Binding::Constant(value.clone()),
            // Never transfer a probe expression, allocation or saved object.
            _ => Binding::Argument(frame.args.iter().position(|arg| arg == value)?),
        };
        registers.push((slot, binding));
    }
    Some(Path { next: frame.pc, registers })
}

// Only admit side-effect-free instructions. The ordinary step checks linked
// core calls, evaluates the operations and rejects undecidable branches.
fn allowed(probe: &mut Machine) -> bool {
    let Some(frame) = probe.stack.last() else { return false };
    let Some(ins) = frame.record.instructions.get(frame.pc) else { return false };
    if ins.aot_jump_target.is_some() || ins.core_fixed.is_some() { return false; }
    let args = ins.args.as_ref();
    let reg = |i: i64| frame.registers.get(i as usize);
    let int = |i| reg(i).and_then(expr::types) == Some(Types::INT);
    match (&ins.op, args) {
        (Enter, [_]) => frame.pc == 0,
        (Nop, []) | (Jump, [_]) => true,
        (_, [0, ..]) => false,
        (Move, [_, src]) => *src != 0,
        (LoadNil | LoadTrue | LoadFalse | LoadIM1 | LoadI0 | LoadI1 | LoadI2 | LoadI3
            | LoadI4 | LoadI5 | LoadI6 | LoadI7, [_]) => true,
        (JumpIf | JumpNot | JumpNil, [_, _]) => true,
        // A saved object could have been mutated since initialization.
        (GetConstant, [_, index]) => frame.record.symbols.get(*index as usize).is_some_and(|name|
            matches!(probe.world.resolve_constant(frame.record.id, name, None), Ok(Value::Class(_)))),
        (Less | LessEqual | Greater | GreaterEqual, [dst]) => {
            let selector = match ins.op {
                Less => "<", LessEqual => "<=", Greater => ">", GreaterEqual => ">=", _ => unreachable!(),
            };
            int(*dst) && int(*dst + 1) && probe.contracts.as_mut().is_some_and(|c|
                c.intrinsic(&mut probe.world, "Integer", selector, false).is_ok())
        }
        (Send | SendZero, [dst, index, ..]) => {
            let Some(name) = frame.record.symbols.get(*index as usize) else { return false };
            let arity = if ins.op == SendZero { 0 } else if let [_, _, n] = args { *n } else { return false };
            let receiver = reg(*dst).and_then(expr::types);
            let pure = match (ins.core_operation.as_deref(), name.as_str(), arity) {
                (None | Some("__core_nil"), "nil?", 0) => receiver.is_some(),
                (None | Some("__core_type"), "is_a?" | "kind_of?", 1) =>
                    receiver.is_some() && matches!(reg(*dst + 1), Some(Value::Class(_))),
                (None, "length" | "size" | "bytesize" | "empty?", 0) => receiver == Some(Types::BYTES),
                (None, "[]" | "slice", 2) => receiver == Some(Types::BYTES) && int(*dst + 1) && int(*dst + 2),
                _ => false,
            };
            if !pure { return false; }
            // Even a Ruby override that can be inlined may change caller state.
            let Ok(owner) = probe.world.owner(&frame.registers[*dst as usize], &probe.state) else { return false };
            probe.contracts.as_mut().is_some_and(|c|
                c.intrinsic(&mut probe.world, &owner, name, ins.core_operation.is_some()).is_ok())
        }
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::World;
    use serde_json::json;

    fn example(override_nil: bool) -> (Machine, Call) {
        let mut snapshot = json!({
            "classes":{"Object":{"id":1,"constants":{"Token":{"ref":10}}},
                "Class":{"id":2,"super":1}, "String":{"id":3,"super":1}, "Integer":{"id":4,"super":1}},
            "objects":[{"id":10,"kind":"ClassRef","name":"String"}],
            "methods":{"Object#accept":2}, "irep_owners":{"2":"Object"}, "irep_nesting":{"2":["Object"]},
            "ireps":[{"id":1,"nregs":2,"ilen":1,"instructions":[{"pc":0,"op":"RETNIL"}]},
                {"id":2,"nregs":7,"ilen":42,"symbols":["nil?", "Token", "is_a?", "@saved"],
                "instructions":[
                    {"pc":0,"op":"ENTER","args":[270336]},
                    {"pc":4,"op":"JMP","args":[3]}, {"pc":7,"op":"JMP","args":[2]},
                    {"pc":10,"op":"LOADI_1","args":[2]},
                    {"pc":12,"op":"MOVE","args":[4,1]},
                    {"pc":15,"op":"SEND0","args":[4,0]},
                    {"pc":18,"op":"JMPNOT","args":[4,1]}, {"pc":22,"op":"RETNIL"},
                    {"pc":23,"op":"MOVE","args":[5,1]}, {"pc":26,"op":"GETCONST","args":[6,1]},
                    {"pc":29,"op":"SEND","args":[5,2,1]},
                    {"pc":33,"op":"JMPIF","args":[5,1]}, {"pc":37,"op":"RETFALSE"},
                    {"pc":38,"op":"SETIV","args":[1,3]}, {"pc":41,"op":"RETURN","args":[2]}]},
                {"id":3,"nregs":2,"ilen":1,"instructions":[{"pc":0,"op":"RETTRUE"}]}]
        });
        let baseline = World::new(snapshot.clone()).unwrap();
        if override_nil { snapshot["methods"]["String#nil?"] = json!(3); }
        let mut m = Machine::with_baseline(World::new(snapshot).unwrap(), baseline).unwrap();
        m.world.cache_analysis();
        m.begin_graph();
        let mut call = Call { rid: 1, receiver: Value::Nil, args: vec![], block: Value::Nil,
            closure: Value::Nil, keywords: vec![], entry: None, destination: 0 };
        m.enter(call.clone()).unwrap();
        call.rid = 2;
        call.entry = Some("Object#accept".into());
        call.args.push(Value::text("first"));
        (m, call)
    }

    #[test]
    fn restores_current_arguments_and_default_values_before_a_write() {
        let (root, mut call) = example(false);
        for (text, supplied, cached) in [("first", false, false), ("second", false, true), ("third", true, false)] {
            call.args = vec![Value::text(text)];
            if supplied { call.args.push(Value::int(4)); }
            let mut fast = root.clone();
            let mut ordinary = root.clone();
            ordinary.source_transfers_enabled = false;
            fast.enter(call.clone()).unwrap();
            ordinary.enter(call.clone()).unwrap();
            assert_eq!(fast.stack[1].pc, 13);
            assert_eq!(fast.nested_analysis_visits == 0, cached);
            while ordinary.stack[1].pc < 13 {
                assert!(matches!(ordinary.step().unwrap(), Step::Continue));
            }
            assert_eq!(fast.stack[1].registers, ordinary.stack[1].registers);
            assert!(fast.expressions.borrow().nodes.is_empty());
        }
    }

    #[test]
    fn a_branch_on_string_contents_needs_the_real_input() {
        let (mut m, call) = example(false);
        let mut record = (*m.records[&call.rid]).clone();
        record.symbols[0] = "empty?".into();
        m.insert(record);
        m.world.cache_analysis();
        m.enter(call).unwrap();
        assert!(m.nested_analysis_visits > 0);
        assert!(m.stack[1].pc <= 5);
        assert!(m.expressions.borrow().nodes.is_empty());
    }

    #[test]
    fn overrides_and_changed_worlds_cannot_reuse_a_guard_path() {
        let (mut overridden, call) = example(true);
        overridden.enter(call.clone()).unwrap();
        assert_ne!(overridden.stack[1].pc, 13);
        let (root, call) = example(false);
        let mut warm = root.clone();
        warm.enter(call.clone()).unwrap();
        assert_eq!(warm.stack[1].pc, 13);
        for constants in [true, false] {
            let mut changed = root.clone();
            changed.world.request_constants_changed = constants;
            changed.world.request_dispatch_changed = !constants;
            changed.enter(call.clone()).unwrap();
            assert_ne!(changed.stack[1].pc, 13);
        }
    }
}
