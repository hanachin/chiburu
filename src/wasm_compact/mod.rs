//! Size passes on a persistent numeric module. Stage selection uses exact
//! encoded lengths. Validate the resulting module at output boundaries.
mod binary;
mod calls;
mod dispatch;
mod entropy;
mod equal_arguments;
mod exits;
mod function_indices;
pub mod generated;
mod inline_calls;
mod integer_literals;
mod large_locals;
mod local_globals;
mod local_slots;
mod locals;
mod outline;
mod outline_globals;
mod packing;
mod predicates;
mod range_lz;
pub mod release_globals;
mod request_gc;
mod sequence;
mod typed_tails;
mod unwind_drops;
mod variants;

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

impl Report {
    fn new(size: usize) -> Self {
        Self {
            input_bytes: size,
            output_bytes: size,
            request_execution_used: false,
            stages: vec![],
            skipped: None,
        }
    }
}
type Pass = for<'a> fn(&Module<'a>) -> Result<(Module<'a>, Value)>;
type JoinPass = for<'a> fn(&Module<'a>) -> Result<(Option<Module<'a>>, Value)>;

type OptionalPass = JoinPass;

pub fn coalesce_large_locals(input: &[u8]) -> Result<(Vec<u8>, Value)> {
    large_locals::optimize(input)
}

pub fn compact_dispatch(input: &[u8]) -> Result<(Vec<u8>, Value)> {
    dispatch::compact(input)
}

/// Shrink the final static module after the dispatcher has pinned its table entries.
pub fn compact_joins(input: &[u8]) -> Result<(Vec<u8>, Report)> {
    validate(input)?;
    let mut report = Report {
        input_bytes: input.len(),
        output_bytes: input.len(),
        request_execution_used: false,
        stages: vec![],
        skipped: None,
    };
    let mut current = match Module::parse(input) {
        Ok(m) if m.section(0).is_none() && !m.bodies.is_empty() => m,
        other => {
            report.skipped = Some(match other {
                Err(e) => e,
                Ok(m) if m.section(0).is_some() => "custom metadata".into(),
                _ => "no defined functions".into(),
            });
            return Ok((input.to_vec(), report));
        }
    };
    joins(&mut current, &mut report)?;
    residuals(&mut current, &mut report)?;
    let output = current.encode();
    validate(&output)?;
    Ok((output, report))
}

fn joins(current: &mut Module<'_>, report: &mut Report) -> Result<()> {
    let passes: [(&str, JoinPass); 3] = [
        ("equal_arguments", equal_arguments::compact),
        ("typed_tails", typed_tails::compact),
        ("unwind_drops", unwind_drops::compact),
    ];
    loop {
        let start = current.size();
        for (name, pass) in passes {
            let (candidate, detail) = pass(&current)?;
            accept(current, report, name, candidate, detail)?;
        }
        // Preserve literal operands for argument and branch sharing first.
        if current.size() == start {
            let (candidate, detail) = integer_literals::compact(&current)?;
            accept(current, report, "integer_literals", candidate, detail)?;
            if current.size() == start {
                // Dispatch and dead join arguments expose common sequences with
                // fewer live outputs. Reconsider them after the table is pinned,
                // then give the new helpers short indices where profitable.
                let module = &*current;
                if !module.fixed_data_layout || module.section(9).is_none() {
                    break;
                }
                let (candidate, detail) = outline::projected(module)?;
                accept(current, report, "outline_after_dispatch", Some(candidate), detail)?;
                let (candidate, detail) = function_indices::compact(&current)?;
                accept(current, report, "function_indices", candidate, detail)?;
                if current.size() == start {
                    break;
                }
            }
        }
    }
    report.output_bytes = current.size();
    Ok(())
}

// Projected results can make distinct unwind paths identical. Simplify
// those exits before comparing whole bodies, then identify repeated regions on
// the smaller control graph. No new decoding or data section is needed.
fn residuals(current: &mut Module<'_>, report: &mut Report) -> Result<()> {
    let before = current.size();
    let (candidate, detail) = exits::compact(current)?;
    accept(current, report, "shared_exits", candidate, detail)?;
    let (candidate, detail) = variants::compact(current)?;
    accept(current, report, "shared_variants", candidate, detail)?;
    if current.size() < before && current.fixed_data_layout {
        let cleanup: [(&str, Pass); 5] = [
            ("moves_after_exit_sharing", locals::moves),
            ("outline_after_exit_sharing", outline::projected),
            ("outline_after_variant_sharing", outline::branching_blocks),
            ("liveness_after_sharing", locals::liveness),
            ("moves_after_sharing", locals::moves),
        ];
        for (name, pass) in cleanup {
            let (candidate, detail) = pass(current)?;
            accept(current, report, name, Some(candidate), detail)?;
        }
    }
    // A shared exit can expose a shorter equivalent guard. Resolve it
    // before comparing regions, keeping direct calls wherever possible.
    if current.size() < before {
        let (candidate, detail) = exits::compact(current)?;
        accept(current, report, "simplify_shared_exits", candidate, detail)?;
    }
    let start = current.size();
    // Each round can make a larger common region visible. Bound nesting
    // and stop as soon as a round no longer saves bytes.
    for _ in 0..4 {
        let size = current.size();
        let (candidate, detail) = outline::regions(current)?;
        accept(current, report, "shared_regions", Some(candidate), detail)?;
        if current.size() == size {
            break;
        }
    }
    if current.fixed_data_layout && current.size() < start {
        let (candidate, detail) = outline::referenced_regions(current)?;
        accept(current, report, "shared_region_references", Some(candidate), detail)?;
        let (candidate, detail) = function_indices::compact(current)?;
        accept(current, report, "region_function_indices", candidate, detail)?;
    }
    report.output_bytes = current.size();
    Ok(())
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

#[cfg(test)]
fn optimize_shared(input: &[u8], pack_initial_data: bool) -> Result<(Vec<u8>, Report)> {
    optimize_with(
        input,
        pack_initial_data.then_some(packing::pack_chunks as OptionalPass),
        Profile::Shared,
    )
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Profile {
    Release,
    Shared,
}

fn optimize_with(input: &[u8], packing: Option<OptionalPass>, profile: Profile) -> Result<(Vec<u8>, Report)> {
    validate(input)?;
    let mut report = Report {
        input_bytes: input.len(),
        output_bytes: input.len(),
        request_execution_used: false,
        stages: vec![],
        skipped: None,
    };
    let mut current = match Module::parse(input) {
        Err(reason) => {
            report.skipped = Some(reason);
            return Ok((input.to_vec(), report));
        }
        Ok(module) if module.bodies.is_empty() => {
            report.skipped = Some("no defined functions".into());
            return Ok((input.to_vec(), report));
        }
        Ok(module) => module,
    };
    run_passes(&mut current, &mut report, profile)?;
    if let Some(pack) = packing {
        let (candidate, detail) = pack(&current)?;
        accept(&mut current, &mut report, "initial_data", candidate, detail)?;
    }
    let output = current.encode();
    validate(&output)?;
    report.output_bytes = output.len();
    Ok((output, report))
}

fn run_passes(current: &mut Module<'_>, report: &mut Report, profile: Profile) -> Result<()> {
    let after_binaryen = profile == Profile::Release;
    let shared = profile == Profile::Shared;
    let fixed_data_layout = current.fixed_data_layout;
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
        (
            "unused_results",
            if shared { calls::results_shared } else { calls::results },
            false,
        ),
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
        (
            "outline_branch_references_after_outlining",
            outline::referenced_branches,
        ),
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

    let selected: Vec<(&str, Pass)> = if fixed_data_layout {
        indexed_data_passes.into()
    } else {
        passes
            .into_iter()
            .filter_map(|(name, pass, shared_only)| (!shared_only || shared).then_some((name, pass)))
            .collect()
    };
    for (name, pass) in selected {
        let (candidate, detail) = pass(current).map_err(|error| format!("{name}: {error}"))?;
        accept(current, report, name, Some(candidate), detail)?;
    }
    if after_binaryen {
        let (candidate, detail) = function_indices::compact(current)?;
        accept(current, report, "function_indices", candidate, detail)?;
    }
    report.output_bytes = current.size();
    Ok(())
}

fn accept<'a>(
    current: &mut Module<'a>,
    report: &mut Report,
    name: &'static str,
    candidate: Option<Module<'a>>,
    detail: Value,
) -> Result<()> {
    let input_bytes = current.size();
    let output_bytes = candidate.as_ref().map_or(input_bytes, Module::size);
    let accepted = output_bytes < input_bytes;
    if let Some(next) = candidate.filter(|_| accepted) {
        *current = next;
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
    fn local_tee_saves_one_indexed_instruction_at_either_width() {
        for (slot, saved) in [(0, 2), (128, 3)] {
            let locals = "i32 ".repeat(slot + 1);
            let input = wat::parse_str(format!(
                r#"(module (func (export "wit_call") (result i32) (local {locals})
                    i32.const 42 local.set {slot} local.get {slot}))"#
            ))
            .unwrap();
            let module = Module::parse(&input).unwrap();
            let (output, _) = locals::moves(&module).unwrap();
            let bytes = output.encode();
            validate(&bytes).unwrap();
            assert_eq!(input.len() - bytes.len(), saved);
            assert_eq!(module.bodies[0].ops.len() - output.bodies[0].ops.len(), 1);
            assert_eq!(output.bodies[0].ops[1].code, 0x22);
        }
    }

    #[test]
    fn predicate_key_width_is_paid_at_each_consumer() {
        // NativeBoxedPredicate. Eight one-byte thresholds become five-byte keys.
        let uses = "i32.const 0 call 0 i32.const 2 i32.gt_u drop ".repeat(8);
        let input = wat::parse_str(format!(
            r#"(module (memory 1)
                (func (param i32) (result i32)
                  i32.const 4 i32.const 0 local.get 0 i64.load i32.wrap_i64
                  i32.const 1073741824 i32.eq select)
                (func (export "wit_call") {uses}))"#
        ))
        .unwrap();
        let module = Module::parse(&input).unwrap();
        let (candidate, _) = predicates::compact(&module).unwrap();
        let candidate = candidate.unwrap();
        let bytes = candidate.encode();
        validate(&bytes).unwrap();
        assert_eq!(bytes.len(), input.len() + 20);
        assert_eq!(candidate.bodies.iter().map(|body| body.ops.len()).min(), Some(4));
    }

    #[test]
    fn localized_writes_preserve_multi_value_exits() {
        let input = wat::parse_str(
            r#"(module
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
              (global.get $slot)))"#,
        )
        .unwrap();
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
    fn trial_matches_separate_rounds_and_release_passes() {
        let input = wat::parse_str(
            r#"(module
          (global (export "__chiburu_global:heap") (mut i32) (i32.const 0))
          (global (export "__chiburu_global:used") (mut i32) (i32.const 0))
          (func $id (param i32) (result i32) local.get 0)
          (func (export "run") (param i32) (result i32) (local i32)
            local.get 0 local.set 1 local.get 1 call $id))"#,
        )
        .unwrap();
        let (mut trial, summary) = Trial::compact(&input).unwrap();
        let mut expected = input.clone();
        let mut rounds = vec![];
        loop {
            let next = optimize_for_static(&expected).unwrap().0;
            rounds.push(serde_json::json!({"input_bytes":expected.len(),"output_bytes":next.len()}));
            if next.len() >= expected.len() {
                break;
            }
            expected = next;
        }
        assert!(rounds.len() >= 2);
        assert_eq!(summary["rounds"], Value::Array(rounds));
        assert_eq!(trial.encode().unwrap(), expected);
        let inlined = inline_static_calls(&expected).unwrap().0;
        if inlined.len() <= expected.len() {
            expected = inlined;
        }
        trial.inline().unwrap();
        assert_eq!(trial.encode().unwrap(), expected);
        let locals = coalesce_large_locals(&expected).unwrap().0;
        let dispatch = compact_dispatch(&locals).unwrap().0;
        let joined = compact_joins(&dispatch).unwrap().0;
        let (sealed, roles) = release_globals::seal(&joined).unwrap();
        let release = trial.finish(true).unwrap();
        assert_eq!(release.wasm, sealed);
        assert_eq!(release.roles, roles);
    }

    #[test]
    fn static_compaction_keeps_initial_data_direct() {
        let first = "ab".repeat(12000);
        let input = wat::parse_str(format!(
            r#"(module
            (memory (export "memory") 1)
            (data (i32.const 4) "{first}")
            (func (export "wit_call") (result i32) (i32.load8_u (i32.const 4))))"#
        ))
        .unwrap();
        let (generated, _) = generated::optimize_for_static(input).unwrap();
        let (output, _) = optimize_for_static(&generated).unwrap();
        let module = Module::parse(&output).unwrap();
        assert!(module.section(8).is_none());
        let mut data =
            wasmparser::DataSectionReader::new(wasmparser::BinaryReader::new(module.section(11).unwrap(), 0))
                .unwrap()
                .into_iter();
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
        let input = wat::parse_str(format!(
            r#"(module
            (memory (export "memory") 4 4)
            (data (i32.const 0) "{repeated}")
            (data (i32.const 100) "ABC")
            (data (i32.const 196608) "{raw}")
            (func (export "read") (result i32) (i32.load8_u (i32.const 100))))"#
        ))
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
        let input = wat::parse_str(format!(
            r#"(module
            (memory (export "memory") 4 4)
            (data (i32.const 0) "{delta}")
            (data (i32.const 200000) "{transposed}")
            (func (export "read") (result i32) (i32.load8_u (i32.const 200002))))"#
        ))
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
        assert!(report
            .stages
            .iter()
            .any(|stage| stage.name == "liveness" && stage.accepted));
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
        assert_eq!(
            report.stages.last().unwrap().detail["skipped"],
            "existing data segment layout"
        );
        assert!(optimize(b"not a Wasm module").is_err());
    }

    #[test]
    fn compacts_code_without_reindexing_passive_data() {
        let input = wat::parse_str(
            r#"(module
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
              (data.drop $first)))"#,
        )
        .unwrap();
        let (output, report) = optimize(&input).unwrap();
        assert!(output.len() < input.len());
        assert!(report.skipped.is_none());
        assert_eq!(
            report.stages.last().unwrap().detail["skipped"],
            "existing data segment layout"
        );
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
        let mut source = String::from(
            r#"(module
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
                (local.get 3) (i32.add))"#,
        );
        for n in 0..4 {
            let body = "(i64.const 31) (i64.xor) (local.tee 2) (i64.const 19) (i64.add)".repeat(12);
            source.push_str(&format!(
                r#"
                (func (export "slice{n}") (param i64 i32) (result i64) (local i64)
                    (i64.add (local.get 0) (i64.extend_i32_u (local.get 1)))
                    (local.tee 2)
                    (i64.const {n}) (i64.add)
                    {body})"#
            ));
        }
        source.push(')');
        let input = wat::parse_str(&source).unwrap();
        let (forwarded, transport) = locals::forward_values(&Module::parse(&input).unwrap()).unwrap();
        assert_eq!(transport["forwarded"], 2);
        assert_eq!(transport["removed_writes"], 1);
        let forwarded = forwarded.encode();
        validate(&forwarded).unwrap();
        let (output, sharing) = outline::stack_inputs(&Module::parse(&forwarded).unwrap()).unwrap();
        let output = output.encode();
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

/// The selected static module, retained for size optimization without a
/// round trip through the intermediate application.wasm artifact.
#[derive(Clone)]
pub struct ReleasePlan(Module<'static>);

impl ReleasePlan {
    fn len(&self) -> usize {
        self.0.size()
    }
    pub(crate) fn encode(&self) -> Result<Vec<u8>> {
        let bytes = self.0.encode();
        validate(&bytes)?;
        Ok(bytes)
    }
    fn pack(&mut self, report: &mut Report) -> Result<()> {
        let (candidate, detail) = packing::pack_chunks(&self.0)?;
        accept(&mut self.0, report, "initial_data", candidate, detail)?;
        report.output_bytes = self.len();
        Ok(())
    }
}

pub struct Release {
    pub wasm: Vec<u8>,
    pub roles: Vec<&'static str>,
    pub report: Value,
}

/// A Binaryen candidate stays live while the caller compares profiles.
/// Unknown extensions remain opaque and go through the strict release verifier.
pub struct Trial<'a> {
    module: Option<Module<'a>>,
    input: &'a [u8],
}

fn compact_rounds(module: &mut Module<'_>, report: &mut Report) -> Result<Value> {
    let mut rounds = vec![];
    loop {
        let before = module.size();
        // Each pass already commits only strictly smaller candidates.
        run_passes(module, report, Profile::Release)?;
        let after = module.size();
        rounds.push(serde_json::json!({"input_bytes":before,"output_bytes":after}));
        if after >= before {
            break;
        }
    }
    report.output_bytes = module.size();
    Ok(rounds.into())
}

fn inline(module: &mut Module<'_>) -> Result<Value> {
    if module.section(0).is_some() {
        return Ok(serde_json::json!({"skipped":"custom sections","accepted":false}));
    }
    let (candidate, mut details) = inline_calls::run(module.clone())?;
    let accepted = candidate.size() <= module.size();
    if accepted {
        *module = candidate;
    }
    details["accepted"] = accepted.into();
    Ok(details)
}

impl<'a> Trial<'a> {
    pub fn compact(input: &'a [u8]) -> Result<(Self, Value)> {
        validate(input)?;
        let mut report = Report::new(input.len());
        let mut module = match Module::optimizer_output(input) {
            Ok(m) => Some(m),
            Err(e) => {
                report.skipped = Some(e);
                None
            }
        };
        let rounds = match &mut module {
            Some(m) => compact_rounds(m, &mut report)?,
            None => serde_json::json!([]),
        };
        let mut details = serde_json::to_value(report).map_err(|e| e.to_string())?;
        details["rounds"] = rounds;
        details["termination"] = "no_size_reduction".into();
        Ok((Self { module, input }, details))
    }

    pub fn encode(&self) -> Result<Vec<u8>> {
        let bytes = self.module.as_ref().map_or_else(|| self.input.to_vec(), Module::encode);
        validate(&bytes)?;
        Ok(bytes)
    }

    pub fn inline(&mut self) -> Result<Value> {
        match &mut self.module {
            Some(m) => inline(m),
            None => Ok(serde_json::json!({"skipped":"opaque input","accepted":false})),
        }
    }

    pub fn finish(self, static_aot: bool) -> Result<Release> {
        match self.module {
            Some(m) => {
                let report = Report::new(m.size());
                finish_module(m, static_aot, report)
            }
            None => {
                if static_aot && request_gc_enabled() {
                    return Err("request GC needs a fully decoded static application".into());
                }
                let (wasm, roles) = release_globals::seal(self.input)?;
                Ok(Release {
                    wasm,
                    roles,
                    report: serde_json::json!({"skipped":"opaque input"}),
                })
            }
        }
    }
}

pub(crate) fn editing() -> bool {
    request_gc_enabled() && std::env::var_os("CHIBURU_EDIT_SESSION").is_some()
}

impl ReleasePlan {
    pub fn finish(self, static_aot: bool) -> Result<Release> {
        let mut module = self.0;
        let mut report = Report::new(module.size());
        // The editor needs a runnable module immediately. Skip the fixed
        // point of size passes, but retain sealing, GC and validation.
        if static_aot && editing() {
            return finish_module(module, true, report);
        }
        let (rounds, inlining) = if static_aot {
            (compact_rounds(&mut module, &mut report)?, inline(&mut module)?)
        } else {
            (serde_json::json!([]), Value::Null)
        };
        let mut release = finish_module(module, static_aot, report)?;
        release.report["rounds"] = rounds;
        release.report["termination"] = "no_size_reduction".into();
        release.report["selected_profile"] = "native".into();
        release.report["final_inlining"] = inlining;
        Ok(release)
    }
}

pub(crate) fn request_gc_enabled() -> bool {
    std::env::var("CHIBURU_REQUEST_GC").as_deref() == Ok("1")
}

fn finish_module(module: Module<'_>, static_aot: bool, mut report: Report) -> Result<Release> {
    let (mut module, coalescing) = large_locals::run(module)?;
    let mut dispatch = Value::Null;
    if static_aot && !editing() && module.section(0).is_none() {
        (module, dispatch) = dispatch::run(module)?;
        joins(&mut module, &mut report)?;
        let (candidate, detail) = predicates::compact(&module)?;
        accept(&mut module, &mut report, "predicates", candidate, detail)?;
        residuals(&mut module, &mut report)?;
    }
    let before_sealing = module.size();

    // Returning-operation modules still use the VM's linear-memory ABI.
    let request_gc = static_aot && request_gc_enabled();
    let heap = if request_gc { release_globals::heap_start(&module)? } else { None };
    let roles = release_globals::seal_plan(&mut module)?;
    let (wasm, libraries, frame_report) = if request_gc {
        let lowered = request_gc::lower(&module, heap)?;
        (lowered.wasm, Some(lowered.library_modules), lowered.frame_report)
    } else {
        (module.encode(), None, None)
    };
    validate(&wasm)?;
    report.output_bytes = wasm.len();
    let mut report = serde_json::to_value(report).map_err(|e| e.to_string())?;
    report["local_coalescing"] = coalescing;
    report["dispatch"] = dispatch;
    report["before_sealing_bytes"] = before_sealing.into();
    if let Some(frames) = frame_report {
        report["call_frames"] = frames;
    }
    if let Some(libraries) = libraries {
        report["request_gc"] = true.into();
        report["library_modules"] = serde_json::json!(libraries);
    }
    Ok(Release { wasm, roles, report })
}
