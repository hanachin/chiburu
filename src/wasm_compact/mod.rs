//! Static Wasm size passes run after Binaryen. Each accepted stage is smaller
//! and passes Wasm validation before it is used as input to another stage.
mod binary;
mod equal_arguments;
mod typed_tails;
mod unwind_drops;
mod integer_literals;
mod entropy;
mod calls;
mod dispatch;
mod function_indices;
mod inline_calls;
mod local_globals;
pub mod generated;
mod local_slots;
mod large_locals;
mod locals;
mod outline;
mod outline_globals;
mod packing;
mod range_lz;
pub mod release_globals;

use binary::{Module, Result};
use serde::Serialize;
use serde_json::Value;
use wasmparser::Validator;

#[derive(Serialize)]
pub struct Report {
    pub input_bytes: usize,
    pub output_bytes: usize,
    pub request_execution_used: bool,
    pub stages: Vec<Stage>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub skipped: Option<String>,
}

#[derive(Serialize)]
pub struct Stage {
    pub name: &'static str,
    pub input_bytes: usize,
    pub output_bytes: usize,
    pub accepted: bool,
    pub detail: Value,
}

fn validate(input: &[u8]) -> Result<()> {
    Validator::new()
        .validate_all(input)
        .map(|_| ())
        .map_err(|e| e.to_string())
}

type Pass = fn(&Module<'_>) -> Result<(Vec<u8>, Value)>;

type OptionalPass = fn(&Module<'_>) -> Result<(Option<Vec<u8>>, Value)>;

pub fn coalesce_large_locals(input: &[u8]) -> Result<(Vec<u8>, Value)> {
    large_locals::optimize(input)
}

pub fn compact_dispatch(input: &[u8]) -> Result<(Vec<u8>, Value)> {
    dispatch::compact(input)
}

/// Shrink the final static module after the dispatcher has pinned its table entries.
pub fn compact_joins(input: &[u8]) -> Result<(Vec<u8>, Report)> {
    validate(input)?;
    let mut current = input.to_vec();
    let mut report = Report {
        input_bytes: input.len(), output_bytes: input.len(), request_execution_used: false,
        stages: vec![], skipped: None,
    };
    match Module::parse(input) {
        Err(reason) => report.skipped = Some(reason),
        Ok(m) if m.section(0).is_some() => report.skipped = Some("custom metadata".into()),
        Ok(m) if m.bodies.is_empty() => report.skipped = Some("no defined functions".into()),
        Ok(_) => (),
    }
    if report.skipped.is_some() { return Ok((current, report)); }
    let passes: [(&str, OptionalPass); 3] = [
        ("equal_arguments", equal_arguments::compact), ("typed_tails", typed_tails::compact),
        ("unwind_drops", unwind_drops::compact),
    ];
    loop {
        let start = current.len();
        for (name, pass) in passes {
            let (candidate, detail) = pass(&Module::parse(&current)?)?;
            accept(&mut current, &mut report, name, candidate, detail)?;
        }
        // Preserve literal operands for argument and branch sharing first.
        if current.len() == start {
            let (candidate, detail) = integer_literals::compact(&Module::parse(&current)?)?;
            accept(&mut current, &mut report, "integer_literals", candidate, detail)?;
            if current.len() == start { break; }
        }
    }
    report.output_bytes = current.len();
    Ok((current, report))
}

pub fn inline_static_calls(input: &[u8]) -> Result<(Vec<u8>, Value)> {
    inline_calls::optimize(input)
}

pub fn localize_static_globals(input: &[u8]) -> Result<(Vec<u8>, Value)> {
    local_globals::optimize(input, false)
}

/// Localize an intermediate module whose temporary exports will be stripped by the release verifier.
pub fn localize_release_globals(input: &[u8]) -> Result<(Vec<u8>, Value)> {
    local_globals::optimize(input, true)
}

pub fn optimize(input: &[u8]) -> Result<(Vec<u8>, Report)> {
    optimize_with(input, Some(packing::pack), Profile::Release)
}

pub fn optimize_for_static(input: &[u8]) -> Result<(Vec<u8>, Report)> {
    // Static releases must be ready at instantiation without a restore function.
    optimize_with(input, None, Profile::Release)
}

fn optimize_shared(input: &[u8], pack_initial_data: bool) -> Result<(Vec<u8>, Report)> {
    optimize_with(input, pack_initial_data.then_some(packing::pack_chunks as OptionalPass), Profile::Shared)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Profile {
    Release,
    Shared,
}

fn optimize_with(input: &[u8], packing: Option<OptionalPass>, profile: Profile) -> Result<(Vec<u8>, Report)> {
    let after_binaryen = profile == Profile::Release;
    let shared = profile == Profile::Shared;
    validate(input)?;
    let mut report = Report {
        input_bytes: input.len(),
        output_bytes: input.len(),
        request_execution_used: false,
        stages: vec![],
        skipped: None,
    };
    let fixed_data_layout = match Module::parse(input) {
        Err(reason) => {
            report.skipped = Some(reason);
            return Ok((input.to_vec(), report));
        }
        Ok(module) if module.bodies.is_empty() => {
            report.skipped = Some("no defined functions".into());
            return Ok((input.to_vec(), report));
        }
        Ok(module) => module.fixed_data_layout,
    };
    // The production path can arrive here with data produced by the
    // generated-module sharing pass. Keep its segment layout and apply the
    // same typed outlining passes to the code transformed by Binaryen.
    let shared = shared || fixed_data_layout;
    let passes: [(&str, Pass, bool); 12] = [
        ("local_moves", locals::moves, false),
        ("outline", outline::straight, false),
        ("outline_with_parameters", outline::parameterized, true),
        ("constant_arguments", calls::constants, false),
        ("liveness", locals::liveness, false),
        ("local_moves_after_liveness", locals::moves, false),
        ("unused_results", if shared { calls::results_shared } else { calls::results }, false),
        ("liveness_after_results", locals::liveness, false),
        ("local_moves_after_results", locals::moves, false),
        ("closed_blocks", outline::blocks, false),
        ("closed_blocks_with_parameters", outline::parameterized_blocks, true),
        ("liveness_after_blocks", locals::liveness, false),
    ];
    let indexed_data_passes: [(&str, Pass); 31] = [
        ("local_moves", locals::moves),
        ("early_liveness", locals::liveness),
        ("early_local_moves", locals::moves),
        ("forward_stack_values", locals::forward_values),
        ("outline_branch_exits", outline::branching_blocks),
        ("outline_branch_references", outline::referenced_branches),
        ("outline_live_results", outline::projected),
        ("outline_stack_inputs", outline::stack_inputs),
        ("constant_arguments", calls::constants),
        ("closed_blocks", outline::blocks),
        ("closed_blocks_with_parameters", outline::parameterized_blocks),
        ("liveness_after_blocks", locals::liveness),
        ("local_moves_after_blocks", locals::moves),
        ("unused_results", calls::results_shared),
        ("forward_stack_values_after_results", locals::forward_values),
        ("outline_live_results_after_forwarding", outline::projected),
        ("outline_stack_inputs_after_forwarding", outline::stack_inputs),
        ("liveness_after_outlining", locals::liveness),
        ("local_moves_after_outlining", locals::moves),
        ("unused_results_after_outlining", calls::results_shared),
        ("outline_branch_exits_after_outlining", outline::branching_blocks),
        ("outline_branch_references_after_outlining", outline::referenced_branches),
        ("liveness_after_branch_exits", locals::liveness),
        ("local_moves_after_branch_exits", locals::moves),
        ("local_slot_reuse", local_slots::compact),
        ("outline_linear_references", outline::referenced_linear),
        ("outline_stack_references", outline::referenced_stack),
        ("outline_closed_references", outline::referenced_blocks),
        ("liveness_after_references", locals::liveness),
        ("local_moves_after_references", locals::moves),
        ("local_slot_reuse_after_references", local_slots::compact),
    ];
    let mut current = input.to_vec();
    let selected: Vec<(&str, Pass)> = if fixed_data_layout {
        indexed_data_passes.into()
    } else {
        passes.into_iter().filter_map(|(name, pass, shared_only)| {
            (!shared_only || shared).then_some((name, pass))
        }).collect()
    };
    for (name, pass) in selected {
        let (candidate, detail) =
            pass(&Module::parse(&current)?).map_err(|error| format!("{name}: {error}"))?;
        accept(&mut current, &mut report, name, Some(candidate), detail)?;
    }
    if after_binaryen {
        let (candidate, detail) = function_indices::compact(&Module::parse(&current)?)?;
        accept(&mut current, &mut report, "function_indices", candidate, detail)?;
    }
    if let Some(pack) = packing {
        let (candidate, detail) = pack(&Module::parse(&current)?)?;
        accept(&mut current, &mut report, "initial_data", candidate, detail)?;
    }
    report.output_bytes = current.len();
    Ok((current, report))
}

fn accept(
    current: &mut Vec<u8>,
    report: &mut Report,
    name: &'static str,
    candidate: Option<Vec<u8>>,
    detail: Value,
) -> Result<()> {
    let input_bytes = current.len();
    let output_bytes = candidate.as_ref().map_or(input_bytes, Vec::len);
    let accepted = output_bytes < input_bytes;
    if let Some(bytes) = candidate.filter(|_| accepted) {
        validate(&bytes).map_err(|error| format!("invalid output of {name}: {error}"))?;
        *current = bytes;
    }
    report.stages.push(Stage {
        name,
        input_bytes,
        output_bytes,
        accepted,
        detail,
    });
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn localized_writes_preserve_multi_value_exits() {
        let input = wat::parse_str(r#"(module
            (global $used (export "__chiburu_global:used") (mut i32) (i32.const 0))
            (global $slot (mut i32) (i32.const 0))
            (func $write (param $x i32) (result i32 i32)
              (global.set $slot (i32.add (local.get $x) (i32.const 10)))
              (if (i32.eqz (local.get $x)) (then (return (i32.const 1) (i32.const 2))))
              (if (i32.eq (local.get $x) (i32.const 2))
                (then (br 1 (i32.const 3) (i32.const 4))))
              (i32.const 5) (i32.const 6))
            (func $seed (param i32) (global.set $slot (local.get 0)))
            (func (export "wit_call") (param $x i32) (result i32 i32 i32)
              (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
              (global.set $used (i32.const 1))
              (call $seed (local.get $x))
              (call $write (local.get $x))
              (global.get $slot)))"#).unwrap();
        let input = crate::wasm_prune::strip_debug_names(input).unwrap().0;
        let (output, report) = localize_release_globals(&input).unwrap();
        assert_eq!(report["request_slots_localized"], 1);
        let module = Module::parse(&output).unwrap();
        let writer = &module.bodies[0];
        assert_eq!(module.signature(0).1.len(), 3);
        assert!(!writer.ops.iter().any(|op| op.code == 0x0f));
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let dir = std::path::PathBuf::from(directory);
            std::fs::write(dir.join("multi-exit-input.wasm"), input).unwrap();
            std::fs::write(dir.join("multi-exit-output.wasm"), output).unwrap();
        }
    }

    #[test]
    fn static_compaction_keeps_initial_data_direct() {
        let first = "ab".repeat(12000);
        let input = wat::parse_str(format!(r#"(module
            (memory (export "memory") 1)
            (data (i32.const 4) "{first}")
            (func (export "wit_call") (result i32) (i32.load8_u (i32.const 4))))"#)).unwrap();
        let (generated, _) = generated::optimize_for_static(input).unwrap();
        let (output, _) = optimize_for_static(&generated).unwrap();
        let module = Module::parse(&output).unwrap();
        assert!(module.section(8).is_none());
        let mut data = wasmparser::DataSectionReader::new(wasmparser::BinaryReader::new(
            module.section(11).unwrap(), 0)).unwrap().into_iter();
        let bytes = data.next().unwrap().unwrap();
        assert!(matches!(bytes.kind, wasmparser::DataKind::Active { .. }));
        assert_eq!(bytes.data, first.as_bytes());
        assert!(data.next().is_none());
    }

    #[test]
    fn packs_sparse_initializers_without_growing_memory() {
        let repeated = "x".repeat(100_000);
        let mut random = 7u32;
        let mut raw = String::new();
        for _ in 0..65_536 {
            random ^= random << 13;
            random ^= random >> 17;
            random ^= random << 5;
            use std::fmt::Write as _;
            write!(raw, "\\{:02x}", random as u8).unwrap();
        }
        let input = wat::parse_str(format!(r#"(module
            (memory (export "memory") 4 4)
            (data (i32.const 0) "{repeated}")
            (data (i32.const 100) "ABC")
            (data (i32.const 196608) "{raw}")
            (func (export "read") (result i32) (i32.load8_u (i32.const 100))))"#))
            .unwrap();
        let (output, report) = optimize_shared(&input, true).unwrap();
        let packing = report.stages.last().unwrap();
        assert!(packing.accepted);
        assert_eq!(packing.detail["memory_pages"], 4);
        assert_eq!(packing.detail["compressed_chunks"], 2);
        assert_eq!(packing.detail["raw_bytes"], 65_536);
        assert_eq!(packing.detail["scratch_offset"], 100_000);
        assert!(output.len() < (input.len() * 3 / 4));
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("chunked-packing-input.wasm"), input).unwrap();
            std::fs::write(directory.join("chunked-packing-output.wasm"), output).unwrap();
        }
    }

    #[test]
    fn packs_strided_data_and_restores_partial_rows() {
        use std::fmt::Write as _;

        let mut delta = String::new();
        for i in 0..12_289 {
            let lane = i % 12;
            let row = i / 12;
            let byte = (37 * lane + (lane + 1) * row) as u8;
            write!(delta, "\\{byte:02x}").unwrap();
        }
        let mut random = 11u32;
        let mut transposed = String::new();
        for i in 0..17_003 {
            random ^= random << 13;
            random ^= random >> 17;
            random ^= random << 5;
            let byte = if i % 2 == 0 { random as u8 } else { 42 };
            write!(transposed, "\\{byte:02x}").unwrap();
        }
        let input = wat::parse_str(format!(r#"(module
            (memory (export "memory") 4 4)
            (data (i32.const 0) "{delta}")
            (data (i32.const 200000) "{transposed}")
            (func (export "read") (result i32) (i32.load8_u (i32.const 200002))))"#))
            .unwrap();
        let (output, report) = optimize_shared(&input, true).unwrap();
        let packing = report.stages.last().unwrap();
        assert!(packing.accepted);
        assert_eq!(packing.detail["delta_chunks"], 1);
        assert_eq!(packing.detail["transposed_chunks"], 1);
        assert_eq!(packing.detail["memory_pages"], 4);
        assert!(output.len() < input.len() / 2);
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("filtered-data-input.wasm"), input).unwrap();
            std::fs::write(directory.join("filtered-data-output.wasm"), output).unwrap();
        }
    }

    #[test]
    fn compacts_locals_and_restores_overlapping_active_data() {
        let input = wat::parse_str(format!(
            r#"(module
            (memory (export "memory") 2)
            (data (i32.const 4) "{}")
            (data (i32.const 8) "ABC")
            (func (export "read") (result i32) (local $unused i32)
              (i32.const 3) (local.set $unused) (i32.const 8) (i32.load8_u)))"#,
            "x".repeat(4600)
        ))
        .unwrap();
        let (output, report) = optimize(&input).unwrap();
        assert!(report
            .stages
            .iter()
            .any(|stage| stage.name == "liveness" && stage.accepted));
        assert!(report
            .stages
            .iter()
            .any(|stage| stage.name == "initial_data" && stage.accepted));
        assert!(output.len() < input.len());
        let (unpacked, report) = optimize_for_static(&input).unwrap();
        assert!(report.stages.iter().any(|stage| stage.name == "liveness" && stage.accepted));
        assert!(report.stages.iter().all(|stage| stage.name != "initial_data"));
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("packing-input.wasm"), input).unwrap();
            std::fs::write(directory.join("packing-output.wasm"), output).unwrap();
            std::fs::write(directory.join("packing-disabled-output.wasm"), unpacked).unwrap();
        }
    }

    #[test]
    fn retains_existing_start_and_leaves_passive_data_unchanged() {
        let with_start = wat::parse_str(format!(
            r#"(module (memory 1)
            (func $start) (start $start) (data (i32.const 0) "{}"))"#,
            "a".repeat(2048)
        ))
        .unwrap();
        let (output, report) = optimize(&with_start).unwrap();
        assert_eq!(with_start, output);
        assert_eq!(
            report.stages.last().unwrap().detail["skipped"],
            "existing start function"
        );
        let passive = wat::parse_str(r#"(module (memory 1) (data "a") (func (export "keep")))"#).unwrap();
        let (output, report) = optimize(&passive).unwrap();
        assert_eq!(passive, output);
        assert_eq!(report.stages.last().unwrap().detail["skipped"], "existing data segment layout");
        assert!(optimize(b"not a Wasm module").is_err());
    }

    #[test]
    fn compacts_code_without_reindexing_passive_data() {
        let input = wat::parse_str(r#"(module
            (memory (export "memory") 1)
            (data (i32.const 8) "abc")
            (data $first "WXYZ")
            (data $second "tuvw")
            (func $start
              (memory.init $second (i32.const 8) (i32.const 1) (i32.const 2))
              (data.drop $second))
            (start $start)
            (func (export "copy") (local $unused i32)
              (local.set $unused (i32.const 17))
              (memory.init $first (i32.const 32) (i32.const 1) (i32.const 2))
              (data.drop $first)))"#).unwrap();
        let (output, report) = optimize(&input).unwrap();
        assert!(output.len() < input.len());
        assert!(report.skipped.is_none());
        assert_eq!(report.stages.last().unwrap().detail["skipped"], "existing data segment layout");
        let old = Module::parse(&input).unwrap();
        let new = Module::parse(&output).unwrap();
        for section in [8, 11, 12] {
            assert!(old.section(section).is_some());
            assert_eq!(old.section(section), new.section(section));
        }
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("passive-data-input.wasm"), input).unwrap();
            std::fs::write(directory.join("passive-data-output.wasm"), output).unwrap();
        }
    }

    #[test]
    fn preserves_stack_order_and_projects_dead_temporary_results() {
        let mut source = String::from(r#"(module
            (import "host" "tick" (func $tick (param i32)))
            (func (export "forward") (param i32) (result i32) (local i32 i32 i32)
                (local.set 1 (i32.add (local.get 0) (i32.const 5)))
                (call $tick (i32.const 10))
                (i32.sub (local.get 1) (i32.const 2))
                (local.get 1) (i32.add)
                (local.set 2 (i32.const 17))
                (call $tick (i32.const 20))
                (local.get 2) (i32.sub)
                (local.set 3 (i32.const 23))
                (i32.const 5) (i32.sub)
                (local.get 3) (i32.add))"#);
        for n in 0..4 {
            let body = "(i64.const 31) (i64.xor) (local.tee 2) (i64.const 19) (i64.add)".repeat(12);
            source.push_str(&format!(r#"
                (func (export "slice{n}") (param i64 i32) (result i64) (local i64)
                    (i64.add (local.get 0) (i64.extend_i32_u (local.get 1)))
                    (local.tee 2)
                    (i64.const {n}) (i64.add)
                    {body})"#));
        }
        source.push(')');
        let input = wat::parse_str(&source).unwrap();
        let (forwarded, transport) = locals::forward_values(&Module::parse(&input).unwrap()).unwrap();
        assert_eq!(transport["forwarded"], 2);
        assert_eq!(transport["removed_writes"], 1);
        validate(&forwarded).unwrap();
        let (output, sharing) = outline::stack_inputs(&Module::parse(&forwarded).unwrap()).unwrap();
        assert!(sharing["stack_parameters"].as_u64().unwrap() > 0);
        assert!(sharing["projected_writes"].as_u64().unwrap() > 0);
        assert!(output.len() < forwarded.len());
        validate(&output).unwrap();
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("stack-sharing-input.wasm"), input).unwrap();
            std::fs::write(directory.join("stack-sharing-output.wasm"), output).unwrap();
        }
    }
}

#[cfg(test)]
mod join_tests;
