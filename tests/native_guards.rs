use chiburu_analysis::{
    builtins::Failure,
    flow::{Instruction, Record},
    machine::{Call, Machine},
    value::Value,
    world::World,
};
use serde_json::json;
fn machine(op: &str, arg: Value, offset: i64) -> Machine {
    let w = World::new(json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
    let mut m = Machine::new(w).unwrap();
    m.insert(Record {
        id: 1,
        nregs: 3,
        nlocals: 3,
        ilen: 2,
        instructions: vec![
            Instruction {
                pc: 0,
                op: op.into(),
                args: vec![1, offset].into(),
                aot_jump_target: None,
                core_fixed: None,
                core_operation: None,
            },
            Instruction {
                pc: 1,
                op: "RETNIL".into(),
                args: vec![].into(),
                aot_jump_target: None,
                core_fixed: None,
                core_operation: None,
            },
        ],
        catch_handlers: vec![],
        symbols: vec![],
        children: vec![],
        pool: vec![],
    });
    m.enter(Call {
        rid: 1,
        receiver: Value::Nil,
        args: vec![arg],
        closure: Value::Nil,
        block: Value::Nil,
        entry: None,
        keywords: vec![],
        destination: 0,
    })
    .unwrap();
    m
}
#[test]
fn self_conditional_jump_is_not_fallthrough() {
    let mut m = machine("JMPIF", Value::Bool(true), 65535);
    m.node_budget = 20;
    assert!(matches!(m.run(),Err(Failure::Refusal(s))if s=="static analysis budget"));
}

#[test]
fn shared_flow_cache_keeps_replaced_records_separate() {
    let mut original = machine("JMPIF", Value::Bool(true), 0);
    let mut modified = original.clone();
    let mut record = (*modified.records[&1]).clone();
    record.instructions[0].args = vec![1, 65535].into();
    modified.insert(record);
    let call = Call {
        rid: 1,
        receiver: Value::Nil,
        args: vec![Value::Bool(true)],
        closure: Value::Nil,
        block: Value::Nil,
        entry: None,
        keywords: vec![],
        destination: 0,
    };
    modified.stack.clear();
    modified.enter(call.clone()).unwrap();
    original.stack.clear();
    original.enter(call).unwrap();
    modified.node_budget = 10;
    assert!(
        matches!(modified.run(), Err(Failure::Refusal(message)) if message == "static analysis budget")
    );
    assert!(matches!(
        original.run(),
        Ok(chiburu_analysis::machine::Completion::Return(Value::Nil))
    ));
}
#[test]
fn symbolic_truth_never_silently_becomes_true() {
    let mut m = machine(
        "JMPIF",
        Value::Pointer {
            id: Box::new(Value::int(0)),
            domain: None,
        },
        0,
    );
    assert!(matches!(m.run(),Err(Failure::Refusal(s))if s=="symbolic branch requires path split"));
}
#[test]
fn input_annotations_do_not_change_admitted_program() {
    use chiburu_analysis::input::program_input;
    let raw = json!({"classes":{},"methods":{},"objects":[],"ireps":[],"request_profiles":[{"x":"secret"}],"expected_output":"invented","source_loader":{"query_sites":[{"kind":"regexp","irep":1,"observed_matches":["injected"]}],"record_paths":{"1":"source.rb","2":"irrelevant.rb"}}});
    let p = program_input(raw).unwrap();
    assert!(p.get("expected_output").is_none());
    assert!(p.get("request_profiles").is_none());
    assert_eq!(p["source_query_sites"], json!([{"kind":"regexp","irep":1}]));
    assert_eq!(p["source_record_paths"], json!({"1":"source.rb"}));
}
#[test]
fn ordinary_predicates_work_for_integer_and_collections() {
    use chiburu_analysis::{builtins, state::State};
    for v in [Value::int(0), Value::int(1), Value::Bool(false), Value::Nil] {
        let (nil, _) = builtins::send(&v, "nil?", &[], &State::default()).unwrap();
        assert_eq!(nil, Value::Bool(v == Value::Nil));
        let (neg, _) = builtins::send(&v, "!", &[], &State::default()).unwrap();
        assert_eq!(
            neg,
            Value::Bool(matches!(v, Value::Nil | Value::Bool(false)))
        );
    }
}
#[test]
fn unknown_unused_opcode_does_not_reject_other_methods() {
    let mut m = machine("JMPIF", Value::Bool(false), 0);
    let mut unused = m.records[&1].as_ref().clone();
    unused.id = 2;
    unused.instructions[0].op = "FUTURE_OPCODE".into();
    m.insert(unused);
    assert!(m.run().is_ok());
}

#[test]
fn reused_loop_symbols_are_fresh_in_states_and_templates_stay_unchanged() {
    use chiburu_analysis::{
        ids::LoopId,
        plan::{Node, Plan},
        state::State,
    };
    use std::{collections::BTreeMap, rc::Rc};
    let symbol = |n| Value::Pointer {
        id: Box::new(Value::Record(
            "element".into(),
            Rc::new(vec![Value::int(n)]),
        )),
        domain: None,
    };
    let old = symbol(1);
    let mut state = State::default();
    state.env.insert(Value::text("captured"), old.clone());
    let mut plan = Plan::default();
    let body = plan.push(Node::LoopNext {
        id: LoopId(1),
        state: Rc::new(state),
        effects: vec![],
    });
    let root = plan.push(Node::Loop {
        id: LoopId(1),
        array: old.clone(),
        reverse: false,
        body,
        next: body,
    });
    plan.root = Some(root);
    let renamed = plan.renamed(&BTreeMap::from([(LoopId(1), LoopId(99))]));
    let Node::LoopNext {
        state: original, ..
    } = plan.get(body)
    else {
        panic!()
    };
    let Node::LoopNext { state: changed, .. } = renamed.get(body) else {
        panic!()
    };
    assert_eq!(original.env[&Value::text("captured")], old);
    assert_eq!(changed.env[&Value::text("captured")], symbol(99));
}
#[test]
fn missing_transitive_function_does_not_install_partial_result() {
    use chiburu_analysis::{
        ids::FunctionId,
        machine::Completion,
        plan::{Effect, Exit, Node, Plan},
        reuse::{Cache, Context, Dependencies, Facts, Function, Installed},
        state::State,
    };
    let mut p = Plan::default();
    let root = p.push(Node::Exit(std::rc::Rc::new(Exit {
        completion: Completion::Return(Value::Nil),
        state: State::default(),
        effects: vec![Effect::Call {
            function: FunctionId(2),
            receiver: Value::Nil,
            args: vec![],
        }],
    })));
    p.root = Some(root);
    let mut cache = Cache::default();
    let context = Context {
        scope: 1,
        source: [0; 32],
        options: [0; 32],
    };
    let facts = Facts::default();
    assert!(cache.publish(
        Function {
            id: FunctionId(1),
            plan: p
        },
        context.clone(),
        Dependencies::default(),
        &facts
    ));
    let mut out = Installed {
        next_loop: 123,
        ..Default::default()
    };
    assert!(!cache.restore(FunctionId(1), &context, &facts, &mut out));
    assert_eq!(out.next_loop, 123);
    assert!(out.functions.is_empty());
}
#[test]
fn unused_method_changes_are_allowed_but_used_intrinsics_are_checked() {
    use chiburu_analysis::admission::Contracts;
    let record = |id, n| json!({"id":id,"nlocals":2,"nregs":2,"rlen":0,"clen":0,"instructions":[{"pc":0,"op":"LOADI8","args":[1,n]},{"pc":1,"op":"RETURN","args":[1]}],"catch_handlers":[],"pool":[],"symbols":[],"children":[]});
    let baseline = json!({"objects":[],"classes":{"Integer":{"id":1}},"methods":{"Integer#+":1,"Integer#unused":2},"core_methods":{"Integer#+":1,"Integer#unused":2},"ireps":[record(1,1),record(2,2)]});
    let mut changed = baseline.clone();
    changed["ireps"][1] = record(2, 99);
    let mut contracts = Contracts::new(World::new(baseline.clone()).unwrap());
    let mut world = World::new(changed.clone()).unwrap();
    assert!(contracts
        .intrinsic(&mut world, "Integer", "+", false)
        .is_ok());
    changed["ireps"][0] = record(1, 99);
    let mut contracts = Contracts::new(World::new(baseline).unwrap());
    let mut world = World::new(changed).unwrap();
    assert!(contracts
        .intrinsic(&mut world, "Integer", "+", false)
        .is_err());
}
#[test]
fn basic_object_identity_requires_an_unmodified_binding() {
    use chiburu_analysis::admission::Contracts;
    let baseline = json!({"objects":[], "classes":{"Object":{"id":1}}, "methods":{}, "ireps":[]});
    let mut snapshot = baseline.clone();
    snapshot["classes"]["BasicObject"] = json!({"id":2, "super":null});
    snapshot["classes"]["Proxy"] = json!({"id":3, "super":2});
    let admitted = |snapshot, selector| {
        let mut contracts = Contracts::new(World::new(baseline.clone()).unwrap());
        let mut world = World::new(snapshot).unwrap();
        contracts.intrinsic(&mut world, "Proxy", selector, false).is_ok()
    };
    assert!(admitted(snapshot.clone(), "equal?"));
    assert!(!admitted(snapshot.clone(), "class"));
    let mut hidden = snapshot.clone();
    hidden["classes"]["Proxy"]["undefined_methods"] = json!(["equal?"]);
    assert!(!admitted(hidden, "equal?"));
    snapshot["ireps"] = json!([{"id":1, "children":[], "instructions":[]}]);
    snapshot["methods"]["BasicObject#equal?"] = json!(1);
    assert!(!admitted(snapshot, "equal?"));
}
#[test]
fn singleton_nil_type_is_known_before_dispatch() {
    let value = chiburu_analysis::value::Value::Dynamic {
        id: chiburu_analysis::ids::ExprId(0),
        types: chiburu_analysis::expr::Types::NIL,
    };
    assert_eq!(value.nil_known(), Some(true));
    assert_eq!(value.truth_known(), Some(false));
    assert_eq!(value.class(), "NilClass");
}

#[test]
fn nullable_decimal_presence_does_not_materialize_a_bigint() {
    use chiburu_analysis::{
        expr::{Expr, Expressions, PureOp, Types},
        value::Value,
    };
    let mut arena = Expressions::default();
    let text = arena.intern(Expr::Field(b"number".to_vec()), Types::BYTES);
    let present = arena.intern(Expr::Field(b"present".to_vec()), Types::BOOL);
    let parsed = arena.apply(PureOp::IntegerParse, vec![text], Types::INT);
    let choice = arena.select(present.clone(), parsed, Value::Nil).unwrap();
    let nil = arena.apply(PureOp::IsNil, vec![choice], Types::BOOL);
    let Value::Dynamic { id, .. } = nil else {
        panic!("selected presence should still depend on its test");
    };
    let Value::Dynamic { id: present, .. } = present else { unreachable!() };
    match &arena.nodes[id.0 as usize] {
        Expr::Apply { op: PureOp::Not, args } => {
            assert!(matches!(args.as_slice(), [Value::Dynamic { id, .. }] if *id == present));
        }
        other => panic!("unexpected nil test: {other:?}"),
    }
}
