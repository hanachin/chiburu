use super::{binary::Module, compact_joins};

fn compile(text: &str) -> Vec<u8> {
    let raw = wat::parse_str(text).unwrap();
    crate::wasm_prune::strip_debug_names(raw).unwrap().0
}

fn optimize(text: &str) -> Vec<u8> {
    let source = compile(text);
    let (result, report) = compact_joins(&source).unwrap();
    assert!(report.output_bytes < source.len());
    assert_eq!(compact_joins(&result).unwrap().0, result);
    result
}

#[test]
fn private_equal_arguments_intersect_all_sites_and_remap_nonparameter_locals() {
    let result = optimize(r#"(module
        (func $sum (param i32 i32 i32) (result i32) (local i32)
          local.get 0 local.get 1 i32.add local.set 3 local.get 3 local.get 2 i32.add)
        (func (export "run") (param i32 i32) (result i32)
          local.get 0 local.get 0 local.get 0 call $sum
          local.get 1 local.get 1 local.get 0 call $sum i32.add))"#);
    let m = Module::parse(&result).unwrap();
    assert_eq!(m.signature(0).0.len(), 2);
    assert_eq!(m.bodies[0].ops.iter().filter_map(|op| op.local()).collect::<Vec<_>>(), [0,0,2,2,1]);
    assert_eq!(m.bodies[1].ops.iter().filter_map(|op| op.local()).collect::<Vec<_>>(), [0,0,1,0]);
}

#[test]
fn writes_effects_external_signatures_and_inconsistent_callers_preserve_parameters() {
    let input = compile(r#"(module
        (table 1 funcref) (elem (i32.const 0) $listed)
        (func $listed (param i32 i32)) (func $public (export "api") (param i32 i32))
        (func $written (param i32 i32) i32.const 4 local.tee 0 drop)
        (func $different (param i32 i32)) (func $effect (param i32 i32))
        (func (export "run") (param i32 i32)
          local.get 0 local.get 0 call $listed
          local.get 0 local.get 0 call $public
          local.get 0 local.get 0 call $written
          local.get 0 local.get 0 call $different
          local.get 1 local.get 0 call $different
          local.get 0 i32.const 3 local.set 0 local.get 0 call $effect))"#);
    assert_eq!(compact_joins(&input).unwrap().0, input);
}

#[test]
fn typed_suffix_preserves_block_inputs_and_emits_select_after_the_choice() {
    let result = optimize(r#"(module
        (type $old (func (param i32) (result i32))) (type $new (func (param i32) (result i32 i32 i32)))
        (func (export "run") (param i32) (result i32)
          i32.const 12 local.get 0
          if (type $old) i32.const 21 i32.const 1 select
          else i32.const 32 i32.const 0 select end))"#);
    let m = Module::parse(&result).unwrap();
    let ops = &m.bodies[0].ops;
    let pos = ops.iter().position(|op| op.code == 0x04).unwrap();
    assert_eq!(m.types[ops[pos].arg as usize], (vec![0x7f], vec![0x7f; 3]));
    assert_eq!(ops[ops.len()-3..].iter().map(|op| op.code).collect::<Vec<_>>(), [0x0b,0x1b,0x0b]);
}

#[test]
fn branches_to_join_bypass_the_suffix_including_nested_branch_table_targets() {
    let input = compile(r#"(module (memory 1)
        (type (func (result i32 i32)))
        (func (export "run") (param i32)
          local.get 0
          if block local.get 0 br_table 0 1 end
             i32.const 0 i32.const 5 i32.store
          else i32.const 0 i32.const 6 i32.store end))"#);
    assert_eq!(compact_joins(&input).unwrap().0, input);
}

#[test]
fn unknown_reference_block_and_indirect_table_initializer_are_conservative() {
    let input = compile(r#"(module
        (func $target (param i32 i32) i32.const 0 drop)
        (table 1 (ref func) (ref.func $target))
        (func (export "run") (param i32)
          local.get 0 local.get 0 call $target
          local.get 0 if (result funcref) unreachable else unreachable end drop))"#);
    assert_eq!(compact_joins(&input).unwrap().0, input);
}

#[test]
fn nested_calls_and_three_equal_arguments_preserve_the_callers_own_local_mapping() {
    let output = optimize(r#"(module
        (func $sum (param i32 i32 i32) (result i32)
          local.get 0 local.get 1 i32.add local.get 2 i32.add)
        (func $forward (param i32 i32) (result i32)
          local.get 1 local.get 1 local.get 0 call $sum)
        (func (export "run") (param i32) (result i32)
          local.get 0 local.get 0 call $forward))"#);
    let m = Module::parse(&output).unwrap();
    assert_eq!(m.signature(0).0.len(), 1);
    assert_eq!(m.signature(1).0.len(), 1);
    assert_eq!(m.bodies[0].ops.iter().filter_map(|op| op.local()).collect::<Vec<_>>(), [0,0,0]);
}

#[test]
fn repeated_integers_share_only_immutable_globals_of_the_same_type() {
    let literals = "i32.const -2147483648 drop i64.const -2147483648 drop ".repeat(12);
    let output = optimize(&format!(r#"(module
        (global (export "mutable") (mut i32) (i32.const -2147483648))
        (global i64 (i64.const -2147483648))
        (func (export "run") {literals} i32.const 1 drop))"#));
    let module = Module::parse(&output).unwrap();
    assert_eq!(module.globals, [0x7f, 0x7e, 0x7f]);
    let gets = module.bodies[0].ops.iter().filter(|op| op.code == 0x23)
        .map(|op| op.arg).collect::<Vec<_>>();
    assert_eq!(gets, [2, 1].repeat(12));
}

#[test]
fn literal_declaration_cost_and_global_index_width_limit_pool_growth() {
    let existing = "(global i32 (i32.const 0))".repeat(127);
    let frequent = "i64.const 9223372036854775807 drop ".repeat(10);
    let less_frequent = "i32.const 2147483647 drop ".repeat(4);
    let output = optimize(&format!("(module {existing}
        (func (export \"run\") {frequent} {less_frequent}))"));
    let m = Module::parse(&output).unwrap();
    assert_eq!(m.globals.len(), 128);
    assert_eq!(m.globals[127], 0x7e);
    let small = compile("(module (func (export \"run\") i32.const 65536 drop))");
    assert_eq!(compact_joins(&small).unwrap().0, small);
}

#[test]
fn uniform_constants_require_unwritten_parameters_and_immutable_inputs_at_every_call() {
    let calls = "i32.const 9 global.get $constant global.get $counter local.get 0 call $choose ".repeat(5);
    let output = optimize(&format!(r#"(module
        (global $constant i32 (i32.const 5)) (global $counter (mut i32) (i32.const 7))
        (func $choose (param i32 i32 i32 i32)
          local.get 0 drop local.get 1 drop local.get 2 drop local.get 3 drop)
        (func (export "run") (param i32) {calls}
          i32.const 9 global.get $constant global.get $counter i32.const 6 call $choose))"#));
    let m = Module::parse(&output).unwrap();
    assert_eq!(m.signature(0).0.len(), 2);
    assert_eq!(m.bodies[0].ops.iter().filter(|op| matches!(op.code, 0x20 | 0x23 | 0x41))
        .map(|op| (op.code, op.arg)).collect::<Vec<_>>(), [(0x41,9),(0x23,0),(0x20,0),(0x20,1)]);

    let differing = compile(r#"(module
        (func $f (param f32) local.get 0 drop)
        (func (export "entry") f32.const -0x0p+0 call $f f32.const 0x0p+0 call $f))"#);
    assert_eq!(compact_joins(&differing).unwrap().0, differing);
}

#[test]
fn dispatch_outlining_keeps_table_entries_and_passive_data() {
    let repeated = "local.get 0 i32.const 4 i32.add local.set 0 ".repeat(36);
    let source = compile(&format!(r#"(module
        (memory 1) (data "payload")
        (table 2 funcref) (elem (i32.const 0) $a $b)
        (func $a (param i32) (result i32) {repeated} local.get 0)
        (func $b (param i32) (result i32) {repeated} local.get 0 i32.const 1 i32.add)
        (func (export "run") (param i32 i32) (result i32)
           local.get 0 local.get 1 call_indirect (param i32) (result i32)))"#));
    let (output, report) = compact_joins(&source).unwrap();
    assert!(report.stages.iter().any(|stage| stage.name == "outline_after_dispatch" && stage.accepted));
    let module = Module::parse(&output).unwrap();
    assert_eq!(module.section(11), Module::parse(&source).unwrap().section(11));
    assert_eq!(module.pinned_signatures().unwrap().unwrap().iter().filter(|&&p| p).count(), 3);
    assert_eq!(compact_joins(&output).unwrap().0, output);
}

#[test]
fn equality_predicates_share_a_load_without_changing_its_trap_boundary() {
    let source = compile(r#"(module (memory 1)
        (func $a (param i32) (result i32)
          i32.const 24 i32.const 8 local.get 0 i64.load offset=8 i32.wrap_i64
          i32.const 3 i32.eq select)
        (func $b (param i32) (result i32)
          i32.const 24 i32.const 8 local.get 0 i64.load offset=8 i32.wrap_i64
          i32.const -5 i32.eq select)
        (func (export "run") (param i32) (result i32 i32)
          local.get 0 call $a i32.const 8 i32.gt_u
          local.get 0 call $b i32.const 23 i32.le_u
          local.get 0 call $b drop))"#);
    let m = Module::parse(&source).unwrap();
    let (candidate, _) = super::predicates::compact(&m).unwrap();
    let result = candidate.unwrap();
    super::validate(&result.encode()).unwrap();
    assert!(result.size() < m.size());
    assert_eq!(result.bodies.len(), 2);
    let load = &result.bodies[0];
    assert_eq!(load.bytes.as_ref(), &[0, 0x20, 0, 0x29, 3, 8, 0xa7, 0x0b]);
    let ops = &result.bodies[1].ops;
    assert_eq!((ops[2].arg, ops[3].code), (3, 0x46));
    assert_eq!((ops[6].arg, ops[7].code), (-5, 0x47));
    assert_eq!((ops[9].code, ops[10].code), (0x10, 0x1a));
}

#[test]
fn equality_predicates_keep_observable_boxes() {
    for (pin, usage) in [
        ("", "local.get 0 call $a"),
        ("", "local.get 0 call $a i32.const 24 i32.gt_u"),
        ("", "local.get 0 call $a i32.const 7 i32.le_u"),
        (r#"(export "a" (func $a))"#, "i32.const 0"),
        ("(table 1 funcref) (elem (i32.const 0) $a)", "i32.const 0"),
    ] {
        let source = compile(&format!(r#"(module (memory 1)
            (func $a (param i32) (result i32)
              i32.const 24 i32.const 8 local.get 0 i64.load offset=8 i32.wrap_i64
              i32.const 3 i32.eq select)
            {pin}
            (func (export "run") (param i32) (result i32)
              local.get 0 call $a i32.const 8 i32.gt_u drop {usage}))"#));
        let m = Module::parse(&source).unwrap();
        assert!(super::predicates::compact(&m).unwrap().0.is_none());
    }
}
