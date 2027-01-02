//! Source-admitted entry and response normalization for the native WIT backend.
use crate::{
    admission::Contracts,
    builtins::Failure,
    machine::{Call, Machine},
    plan::Plan,
    value::Value,
    world::World,
};
use serde_json::Value as J;
use std::{cell::Cell, rc::Rc};

pub(crate) fn lexical(world: &mut World, rid: u64, name: &str) -> Result<Value, String> {
    world.resolve_constant(rid, name, None)
}
/// Check every source definition and lexical binding consumed by the inlined ABI.
fn admit(world: &mut World, baseline: &World) -> Result<(), String> {
    for (k, v) in [
        ("builtin_semantics", "sealed-core-v1"),
        ("mrbc_format", "RITE0400"),
    ] {
        if world.snapshot[k] != v {
            return Err(format!("unsupported {k}"));
        }
    }
    for name in [
        "Object",
        "Kernel",
        "Array",
        "Hash",
        "String",
        "Integer",
        "Class",
        "Module",
        "Proc",
        "Method",
        "UnboundMethod",
        "NilClass",
        "TrueClass",
        "FalseClass",
    ] {
        let a = world.classes.get(name).ok_or("primitive class missing")?;
        let b = &baseline.classes[name];
        for key in ["builtin", "module", "native_base"] {
            if a[key] != b[key] {
                return Err(format!("primitive layout changed: {name}"));
            }
        }
        if !matches!(name, "Object" | "Kernel")
            && a["super"].as_u64().and_then(|id| world.names.get(&id))
                != b["super"].as_u64().and_then(|id| baseline.names.get(&id))
        {
            return Err("primitive superclass changed".into());
        }
    }
    Ok(())
}

fn admit_rack(world: &mut World, baseline: &World, contracts: &mut Contracts) -> Result<(), String> {
    for (owner, name, want) in [
        ("Object", "Host", "Host"),
        ("Host", "Rack", "Host::Rack"),
        ("Host::Rack", "Application", "Host::Rack::Application"),
        (
            "Host::Rack",
            "ApplicationCodec",
            "Host::Rack::ApplicationCodec",
        ),
        ("Host::Rack", "Input", "Host::Rack::Input"),
        ("Host::Rack", "Errors", "Host::Rack::Errors"),
        ("Object", "Array", "Array"),
        ("Object", "Hash", "Hash"),
        ("Object", "String", "String"),
        ("Object", "Integer", "Integer"),
        ("Object", "ArgumentError", "ArgumentError"),
        ("Object", "TypeError", "TypeError"),
        ("Object", "RangeError", "RangeError"),
    ] {
        let value = world
            .constant(owner, name, false)?
            .ok_or("adapter constant missing")?;
        if world.decode(&value)? != Value::Class(want.into()) {
            return Err(format!("adapter constant rebound: {owner}::{name}"));
        }
    }
    let prefixes = [
        "Host::Rack::Application#",
        "Host::Rack::Input#",
        "Host::Rack::Errors#",
        "SingletonClass:Host::Rack::ApplicationCodec#",
    ];
    let expected = baseline.snapshot["methods"]
        .as_object()
        .ok_or("baseline methods")?;
    let current = world.snapshot["methods"]
        .as_object()
        .ok_or("methods")?
        .clone();
    let keys = |m: &serde_json::Map<String, J>| {
        m.keys()
            .filter(|k| prefixes.iter().any(|p| k.starts_with(p)))
            .cloned()
            .collect::<std::collections::BTreeSet<_>>()
    };
    let required = keys(expected);
    let found = keys(&current);
    if !required.is_subset(&found) {
        return Err("required adapter method disappeared".into());
    }
    let close = "Host::Rack::Errors#close";
    for key in found.difference(&required) {
        if key != close {
            return Err(format!("adapter method set changed: {key}"));
        }
        crate::rack_error_close::validate(world, &current[key])?;
    }
    let mut reference = baseline.clone();
    for key in required {
        let rid = current[&key].as_u64().ok_or("adapter method id")?;
        let original = expected[&key].as_u64().ok_or("baseline method id")?;
        let (owner, name) = key.split_once('#').ok_or("adapter selector")?;
        let found = world
            .lookup(owner, name, true, false, false, None)?
            .ok_or("adapter dispatch missing")?;
        if found.0 != rid || found.2 != key || !found.1.is_null() {
            return Err("adapter dispatch changed".into());
        }
        let visibility = |w: &World| {
            w.snapshot["method_visibility"][&key]
                .as_str()
                .unwrap_or("public")
                .to_owned()
        };
        if visibility(world) != visibility(baseline) {
            return Err("adapter visibility changed".into());
        }
        contracts.body(world, rid, original)?;
        let mut pending = vec![(rid, original, rid, original)];
        while let Some((left, right, ls, rs)) = pending.pop() {
            let ls = if world.snapshot["irep_nesting"]
                .get(left.to_string())
                .is_some()
                && world.snapshot["irep_owners"].get(left.to_string()).is_some()
            {
                left
            } else {
                ls
            };
            let rs = if baseline.snapshot["irep_nesting"]
                .get(right.to_string())
                .is_some()
                && baseline.snapshot["irep_owners"].get(right.to_string()).is_some()
            {
                right
            } else {
                rs
            };
            let a = world.records[&left].clone();
            let b = baseline.records[&right].clone();
            for ins in a["instructions"].as_array().ok_or("adapter instructions")? {
                if ins["op"] == "GETCONST" {
                    let name = a["symbols"]
                        [ins["args"][1].as_u64().ok_or("constant index")? as usize]
                        .as_str()
                        .ok_or("constant symbol")?;
                    if lexical(world, ls, name)? != lexical(&mut reference, rs, name)? {
                        return Err(format!("adapter lexical constant changed: {name}"));
                    }
                }
            }
            for (x, y) in a["children"]
                .as_array()
                .unwrap()
                .iter()
                .zip(b["children"].as_array().unwrap())
            {
                pending.push((x.as_u64().unwrap(), y.as_u64().unwrap(), ls, rs))
            }
        }
    }
    for (owner, names) in [
        (
            "String",
            vec!["+", "bytesize", "start_with?", "hash", "eql?", "is_a?"],
        ),
        (
            "Array",
            vec![
                "each",
                "length",
                "[]",
                "to_ary",
                "is_a?",
                "respond_to?",
            ],
        ),
        ("Hash", vec!["[]=", "key?", "each", "is_a?"]),
        ("Integer", vec![">=", "<=", "is_a?"]),
    ] {
        for name in names {
            contracts.intrinsic(world, owner, name, false)?
        }
    }
    if world.repeated_header_fields {
        for (owner, name) in [("Array", "<<"), ("Integer", "<"), ("Integer", "+")] {
            contracts.intrinsic(world, owner, name, false)?;
        }
    } else {
        contracts.intrinsic(world, "Array", "join", false)?;
    }
    Ok(())
}
pub use crate::wit_values::{Response, ResponseBody, ResponseHeaders};

/// The admission contract at the root. Nested calls return ordinary Ruby values.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum EntryResult {
    Text,
    Rack(crate::rack_response::Mode),
}

#[derive(Clone)]
pub struct Application {
    /// Source records are released when symbolic analysis returns. The
    /// emitter receives only the closed graph and its response values.
    pub source_records: usize,
    pub nested_shared_arrays: bool,
    pub plan: Plan,
    pub responses: std::collections::BTreeMap<usize, Option<Response>>,
    pub regexp_definitions: Option<serde_json::Value>,
}
pub fn analyze(snapshot: J, baseline: J) -> Result<Application, Failure> {
    analyze_with_log(snapshot, baseline, None)
}

pub fn analyze_with_log(
    snapshot: J, baseline: J, reporter: Option<crate::analysis_log::Reporter>,
) -> Result<Application, Failure> {
    analyze_with_partitions(snapshot, baseline, reporter, false)
}

pub fn analyze_with_partitions(
    snapshot: J, baseline: J, reporter: Option<crate::analysis_log::Reporter>,
    skip_graph_partitions: bool,
) -> Result<Application, Failure> {
    let entry = prepare_entry(snapshot, baseline, reporter)?;
    analyze_admitted(&entry, reporter, skip_graph_partitions)
}

/// A single input image can serve static analysis and, on refusal, the
/// returning boundary. The latter needs the original baseline even if
/// admission selected a compatible header adapter.
pub struct Admitted {
    pub(crate) world: World,
    pub(crate) reference: World,
    pub(crate) contracts: Contracts,
    pub(crate) receiver: Value,
    pub(crate) rack_binary: bool,
}

pub fn prepare_entry(snapshot: J, baseline: J, reporter: Option<crate::analysis_log::Reporter>)
    -> Result<Admitted, Failure>
{
    crate::analysis_log::phase(reporter, "admission", || admit_entry(snapshot, baseline))
}

pub fn analyze_admitted(
    entry: &Admitted, reporter: Option<crate::analysis_log::Reporter>, skip_graph_partitions: bool,
) -> Result<Application, Failure> {
    analyze_with_diagnostics(entry, reporter, skip_graph_partitions, &mut String::new())
}

/// Keep file names out of the static refusal stored in a returning VM manifest.
pub fn analyze_with_diagnostics(
    entry: &Admitted, reporter: Option<crate::analysis_log::Reporter>, skip_graph_partitions: bool,
    diagnostics: &mut String,
) -> Result<Application, Failure> {
    diagnostics.clear();
    let _texts = crate::value::TextScope::new();
    // Fork the mutable regexp tables before analyzing any request paths.
    // Clones within this attempt intentionally share their definitions.
    let mut world = entry.world.clone();
    world.cursor_patterns = Default::default();
    world.literal_regexp = Default::default();
    let contracts = entry.contracts.clone();
    let receiver = &entry.receiver;
    let rack_binary = entry.rack_binary;
    let limit = match std::env::var("CHIBURU_HASH_MERGE_BUDGET") {
        Ok(value) => value.parse::<usize>().map_err(|_| "invalid Hash merge budget")?,
        Err(std::env::VarError::NotPresent) => 256,
        Err(_) => return Err("invalid Hash merge budget".into()),
    };
    let mut policy = crate::convergence::Policy::configured(&world)?;
    let total_work = crate::convergence::TotalWork::configured()?;
    policy.skip_graph_partitions = skip_graph_partitions;
    let profiles = crate::analysis_profile::Run::configured(&world, reporter.is_some());
    let result = crate::analysis_log::phase(reporter, "analysis", || {
        let analyze = |initial_string_retags, row_encodings| with_representation_retry(|extended| {
            with_reference_join_retry(
                |trial| {
                    let (result, attempts, replayed) = with_representation_retry(|counter| {
                        with_callback_recursion_hints(|callback_hints| {
                            analyze_passes(
                                &world, contracts.clone(), receiver.clone(), rack_binary, reporter, policy, &total_work, &profiles,
                                trial.clone(), extended.clone(), counter.clone().map(|count| (limit, count)), callback_hints,
                                initial_string_retags, row_encodings,
                            )
                        })
                    });
                    let mut app = result?;
                    if attempts > 0 {
                        if let Some(report) = &mut app.plan.native_admission {
                            report["hash_merge_widening"] = serde_json::json!({
                                "comparison_budget": limit, "attempts": attempts, "replayed_exact": replayed,
                            });
                        }
                    }
                    Ok(app)
                },
                |attempts, reason| {
                    if let Some(reporter) = reporter {
                        reporter.event("mixed_reference_join_replay", serde_json::json!({
                            "attempted_joins": attempts, "reason": reason,
                        }));
                    }
                },
            )
        });
        // Check the lifetime assumption on the complete graph, after
        // specialization. A retag before a Host reply cannot affect it.
        let projected = std::env::var_os("CHIBURU_ROW_CONTRACTS").is_some();
        // Text exports have a UTF-8 entry contract. A write that could
        // change a shared header requests a fresh analysis with mutable tags.
        let mutable_tags = world.snapshot.get("string_export").is_none();
        let mut first = analyze(mutable_tags, projected);
        if projected && first.0.as_ref().is_ok_and(|(app, _, _)| !crate::row_map::stable_encodings(&app.plan)) {
            if let Some(error) = total_work.exhausted() { return Err(error); }
            if let Some(reporter) = reporter {
                reporter.event("row_encoding_retry", serde_json::json!({}));
            }
            *world.literal_regexp.borrow_mut() = Default::default();
            first = analyze(mutable_tags, false);
        }
        let (result, extended_joins, extended_replayed) = if let (Err(Failure::Refusal(reason)), ..) = &first {
            // Retry the other header policy with fresh state and the same
            // cumulative visit budget.
            if let Some(error) = total_work.exhausted() { return Err(error); }
            if let Some(reporter) = reporter {
                reporter.event("string_encoding_admission_retry", serde_json::json!({ "reason": reason }));
            }
            *world.literal_regexp.borrow_mut() = Default::default();
            analyze(!mutable_tags, false)
        } else {
            first
        };
        let (mut app, attempts, replayed) = result?;
        if let Some(report) = &mut app.plan.native_admission {
            report["extended_continuation_join"] = serde_json::json!({
                "committed_joins": extended_joins, "replayed_separate_paths": extended_replayed,
            });
            report["mixed_reference_join"] = serde_json::json!({
                "attempted_joins": attempts, "replayed_separate_paths": replayed,
            });
        }
        total_work.finish(app.plan.native_admission.as_mut().ok_or("missing admission report")?);
        if let Some(report) = &mut app.plan.pure_summaries {
            report["initialized_program_sha256"] = world.initialized_program_sha256()?.into();
        }
        Ok(app)
    });
    let history = total_work.refusals.borrow();
    profiles.finish_refusals(&history);
    result.map_err(|error| {
        *diagnostics = history.explain(&error);
        total_work.explain_failure(error)
    })
}

fn with_representation_retry<T>(
    mut run: impl FnMut(Option<Rc<Cell<usize>>>) -> Result<T, Failure>,
) -> (Result<T, Failure>, usize, bool) {
    let trial = Rc::new(Cell::new(0));
    let first = run(Some(trial.clone()));
    let joins = trial.get();
    if joins > 0 && matches!(&first, Err(Failure::Refusal(_) | Failure::Budget(_))) {
        return (run(None), joins, true);
    }
    (first, joins, false)
}

#[derive(Default)]
struct BoundaryHints {
    callbacks: Cell<usize>,
    callback_inputs: Rc<Cell<usize>>,
    producer_sites: Rc<Cell<usize>>,
    resumed: Cell<usize>,
    load_hints: Cell<bool>,
}

/// Validate the entire graph before accepting speculative boundaries. A retry owns
/// fresh analysis state and shares the caller's cumulative instruction budget.
fn with_callback_recursion_hints(
    mut analyze: impl FnMut(Option<Rc<BoundaryHints>>) -> Result<Application, Failure>,
) -> Result<Application, Failure> {
    let mut validate = |hints| -> Result<Application, Failure> {
        let mut app = analyze(hints)?;
        crate::hash_promotion::share(&mut app.plan)?;
        if !app.plan.hash_promotion_guards.is_empty() {
            app.plan.ordered_hash_iterations = crate::hash_iteration::validate(&app.plan)?;
        }
        Ok(app)
    };
    let hints = Rc::new(BoundaryHints::default());
    let first = validate(Some(hints.clone()));
    let candidates = hints.callbacks.get();
    let replayed = first.is_err() && (hints.load_hints.get() || crate::recursive_methods::restart::restored() || candidates > 0 || hints.resumed.get() > 0
        || hints.callback_inputs.get() > 0 || hints.producer_sites.get() > 0);
    let mut app = if replayed { validate(None)? } else { first? };
    if let Some(report) = &mut app.plan.native_admission {
        if hints.producer_sites.get() > 0 {
            report["recursive_producer_inputs"] = serde_json::json!({
                "sites": hints.producer_sites.get(), "retried_on_demand": replayed,
            });
        }
        if hints.callback_inputs.get() > 0 {
            report["callback_inputs"] = serde_json::json!({
                "discoveries": hints.callback_inputs.get(), "retried_on_demand": replayed,
            });
        }
        if hints.resumed.get() > 0 {
            report["method_resume"] = serde_json::json!({
                "discoveries": hints.resumed.get(), "retried_on_demand": replayed,
            });
        }
        report["callback_recursion"] = serde_json::json!({
            "extra_candidates": candidates, "retried_on_demand": replayed,
        });
    }
    Ok(app)
}

fn with_reference_join_retry<T>(
    mut run: impl FnMut(Option<Rc<Cell<usize>>>) -> Result<T, Failure>,
    on_retry: impl FnOnce(usize, &str),
) -> Result<(T, usize, bool), Failure> {
    let trial = Rc::new(Cell::new(0));
    let first = run(Some(trial.clone()));
    let attempts = trial.get();
    if let Err(Failure::Refusal(reason)) = &first {
        if attempts != 0 {
            on_retry(attempts, reason);
            // The second analysis owns a fresh CFG, arena and native body
            // cache. No state discovered on the speculative path is reused.
            return run(None).map(|app| (app, attempts, true));
        }
    }
    first.map(|app| (app, attempts, false))
}

#[cfg(test)]
mod reference_join_tests {
    use super::*;
    use crate::{
        effect_join::Boundary,
        expr::{Expr, Types},
        heap_regions::Regions,
        plan::Node,
    };
    use serde_json::json;

    #[test]
    fn an_unsupported_extended_join_retries_without_speculation() {
        let mut runs = Vec::new();
        let (output, joins, replayed) = super::with_representation_retry(|trial| {
            runs.push(trial.is_some());
            if let Some(count) = trial {
                count.set(1);
                return Err(Failure::Refusal("unsupported joined value".into()));
            }
            Ok(42)
        });
        assert_eq!(runs, [true, false]);
        assert_eq!(output.unwrap(), 42);
        assert_eq!(joins, 1);
        assert!(replayed);
    }

    #[test]
    fn a_refused_mixed_join_retries_the_original_continuations() {
        let world = World::new(json!({
            "classes": {"Array": {"id": 1}, "Hash": {"id": 2}},
            "methods": {}, "objects": [],
            "ireps": [{"id": 1, "nregs": 3, "ilen": 3, "symbols": ["class"], "instructions": [
                {"pc": 0, "op": "SEND0", "args": [1, 0]},
                {"pc": 1, "op": "SEND0", "args": [1, 0]},
                {"pc": 2, "op": "RETURN", "args": [1]}
            ]}]
        })).unwrap();
        let (mut result, attempted, replayed) = with_reference_join_retry(|trial| {
            let mixed = trial.is_some();
            let mut entry = Machine::new(world.clone())?;
            entry.native_admission.borrow_mut().mixed_reference_attempts = trial;
            entry.enter(Call {
                rid: 1, receiver: Value::Nil, args: vec![], closure: Value::Nil, block: Value::Nil,
                keywords: vec![], entry: None, destination: 0,
            })?;
            let mut plan = Plan::default();
            plan.expressions = entry.expressions.clone();
            let mut join = Boundary::dispatch(&entry, &plan, None).expect("forward send boundary");
            for types in [Types::ARRAY, Types::HASH] {
                let mut arm = entry.clone();
                let mut arena = entry.expressions.borrow_mut();
                let event = arena.nodes.len() as u32;
                let reference = arena.fresh(Expr::CollectionSlot { event, values: Some(Types::INT) }, types);
                arena.set_heap_regions(&reference, Regions::shared(Types::INT, Types::INT));
                drop(arena);
                arm.stack[0].registers[1] = reference;
                arm.stack[0].pc = 1;
                join.suspend(plan.push(Node::Response), arm);
            }
            let mut work = Vec::new();
            join.resume(&mut plan, &mut work, &mut None);
            assert_eq!(work.len(), if mixed { 1 } else { 2 });
            assert_eq!(matches!(plan.nodes[0], Node::IteratorHash { .. }), mixed);
            work.into_iter().map(|(_, mut machine)| {
                let receiver = machine.stack[0].registers[1].clone();
                crate::dynamic::send(&mut machine, &receiver, "class", &[], false)
                    .map(|value| value.expect("class query"))
            }).collect::<Result<Vec<_>, Failure>>()
        }, |_, _| {}).unwrap();
        assert_eq!(attempted, 1);
        assert!(replayed);
        result.reverse();
        assert_eq!(result, [Value::Class("Array".into()), Value::Class("Hash".into())]);
    }

    #[test]
    fn a_budget_stop_or_unrelated_refusal_does_not_repeat_analysis() {
        for (attempts, failure) in [
            (1, Failure::Budget("limit".into())),
            (0, Failure::Refusal("unrelated".into())),
        ] {
            let result = with_reference_join_retry::<()>(|trial| {
                trial.expect("one attempt").set(attempts);
                Err(failure.clone())
            }, |_, _| panic!("unexpected replay"));
            assert_eq!(result.unwrap_err(), failure);
        }
    }
}

fn admit_entry(snapshot: J, baseline: J) -> Result<Admitted, Failure> {
    let mut world = World::new(snapshot)?;
    let reference = World::new(baseline)?;
    let mut baseline = reference.clone();
    admit(&mut world, &baseline)?;
    if let Some(name) = world.snapshot.get("string_export") {
        let name = name.as_str().ok_or("invalid export name")?;
        if name.is_empty() || name == "then" || !name.bytes().enumerate().all(|(i, c)| {
            c == b'_' || c.is_ascii_alphabetic() || i != 0 && c.is_ascii_digit()
        }) {
            return Err("invalid export name".into());
        }
        let id = world.snapshot["root_app_id"].as_u64().ok_or("missing export block")?;
        let receiver = Value::Saved(id);
        let contracts = Contracts::new(baseline);
        return Ok(Admitted { world, reference, contracts, receiver, rack_binary: false });
    }
    // The historical snapshot pins the LF-joining adapter. Current captures
    // replace only its header iteration block. Admit both exact source bodies.
    let header_block = |world: &World| {
        let root = world.snapshot["methods"]["Host::Rack::Application#call"].as_u64()?;
        world.records.get(&root)?["children"].get(1)?.as_u64()
    };
    if let Some(record) = header_block(&world).and_then(|id| world.records.get(&id)) {
        if record["symbols"].as_array().is_some_and(|symbols| !symbols.iter().any(|v| v == "join")) {
            let id = header_block(&baseline).ok_or("baseline Rack header block missing")?;
            let mut pinned: J = serde_json::from_str(include_str!("contracts/rack_header_fields.json"))
                .expect("pinned Rack header block");
            pinned["id"] = id.into();
            baseline.records.insert(id, std::rc::Rc::new(pinned));
            world.repeated_header_fields = true;
        }
    }
    let mut contracts = Contracts::new(baseline.clone());
    admit_rack(&mut world, &baseline, &mut contracts)?;
    let root = world.snapshot["root_app_id"]
        .as_u64()
        .ok_or("root application missing")?;
    let wrapper = world
        .objects
        .get(&root)
        .ok_or("root application object missing")?;
    if wrapper["kind"] != "Instance"
        || wrapper["class"] != "Host::Rack::Application"
        || wrapper.get("singleton_class").is_some_and(|v| !v.is_null())
        || wrapper["ivars"].as_object().map(|v| v.len()) != Some(1)
    {
        return Err("root application wrapper changed".into());
    }
    let receiver = world.decode(&wrapper["ivars"]["@app"])?;
    let (receiver, rack_binary) = crate::boundary::unwrap(&mut world, &mut contracts, receiver)?;

    Ok(Admitted { world, reference, contracts, receiver, rack_binary })
}

/// A plain assignment over the send result leaves only possible callback
/// side effects. Let ordinary cycle discovery handle that use.
fn overwrites_callback_result(next: Option<&J>, result: u64) -> bool {
    use crate::opcode::Opcode;
    let Some(row) = next else { return false };
    let op = Opcode::from(row["op"].as_str().unwrap_or_default());
    row["args"][0].as_u64() == Some(result) && crate::register_spans::pure(&op)
        && op != Opcode::Nop && (op != Opcode::Move || row["args"][1].as_u64().is_some_and(|src| src != result))
}

/// A straight-line Ruby body that only arranges registers and returns a
/// literal cannot invoke or return its incoming block.
fn returns_literal_without_yield(record: &J) -> bool {
    use crate::opcode::Opcode::{self, *};
    let Some([enter, body @ .., ret]) = record["instructions"].as_array().map(Vec::as_slice) else { return false };
    let op = |row: &J| Opcode::from(row["op"].as_str().unwrap_or_default());
    if record["catch_handlers"].as_array().is_some_and(|handlers| !handlers.is_empty())
        || std::iter::once(enter).chain(body).chain(std::iter::once(ret)).any(|row|
            ["aot_jump_target", "core_operation", "core_fixed"].iter().any(|key| !row[*key].is_null()))
        || op(enter) != Enter || !body.iter().all(|row| crate::register_spans::pure(&op(row))) {
        return false;
    }
    match op(ret) {
        ReturnNil | ReturnTrue | ReturnFalse => true,
        Return => body.last().is_some_and(|row| {
            !matches!(op(row), Nop | Move | LoadSelf) && row["args"][0].as_u64()
                .is_some_and(|dst| ret["args"][0].as_u64() == Some(dst))
        }),
        _ => false,
    }
}

/// Recognize a call through a bound Method, or its use as a block. Argument
/// setup can use higher temporaries. Stop at a branch or an unknown consumer.
fn uses_bound_callback(rows: &[J], symbols: &J, bound: u64, ignores_block: impl Fn(&str) -> bool) -> bool {
    use crate::opcode::Opcode::{self, *};
    for (index, row) in rows.iter().enumerate() {
        let Some(base) = row["args"][0].as_u64() else { return false };
        let op = Opcode::from(row["op"].as_str().unwrap_or_default());
        if matches!(op, Send | SendZero) && base == bound {
            return row["args"][1].as_u64().and_then(|id| symbols.get(id as usize))
                .and_then(J::as_str) == Some("call")
                && !overwrites_callback_result(rows.get(index + 1), base);
        }
        if matches!(op, SendBlock | SendSelfBlock) {
            if op == SendSelfBlock && row["args"][1].as_u64().and_then(|id| symbols.get(id as usize))
                .and_then(J::as_str).is_some_and(&ignores_block) {
                return false;
            }
            // Ordinary positional arguments occupy the slots between receiver and block.
            return row["args"][2].as_u64().filter(|argc| *argc < 15)
                .and_then(|argc| base.checked_add(1 + argc)) == Some(bound)
                && !overwrites_callback_result(rows.get(index + 1), base);
        }
        if base <= bound || !(crate::register_spans::pure(&op) || matches!(op, Send | SendZero)) {
            return false;
        }
    }
    false
}

/// Source hints schedule regular native admission. A callback may call a different
/// implementation at runtime, so all receiver and native-body checks still apply.
fn callback_recursion_hints(world: &World) -> std::collections::BTreeSet<u64> {
    let mut hints = std::collections::BTreeSet::new();
    let Some(methods) = world.snapshot["methods"].as_object() else { return hints };
    for (entry, rid) in methods {
        let Some((owner, name)) = entry.rsplit_once('#') else { continue };
        let Some(id) = rid.as_u64() else { continue };
        if world.snapshot["core_methods"].get(entry) == Some(rid) { continue; }
        let Some(record) = world.records.get(&id) else { continue };
        let Some(rows) = record["instructions"].as_array() else { continue };
        let symbol = |row: &J| row["args"].get(1)?.as_u64().and_then(|i| record["symbols"].get(i as usize))?.as_str();
        let bound_method = rows.windows(2).enumerate().any(|(index, pair)| {
            let (load, send) = (&pair[0], &pair[1]);
            load["op"] == "LOADSYM" && symbol(load) == Some(name)
                && send["op"] == "SSEND" && symbol(send) == Some("method")
                && send["args"].get(2).and_then(J::as_u64) == Some(1)
                && send["args"][0].as_u64().is_some_and(|bound| {
                    bound.checked_add(1).is_some_and(|arg| load["args"][0].as_u64() == Some(arg))
                        && uses_bound_callback(&rows[index + 2..], &record["symbols"], bound, |selector| {
                            methods.get(&format!("{owner}#{selector}")).and_then(J::as_u64)
                                .and_then(|id| world.records.get(&id))
                                .is_some_and(|body| returns_literal_without_yield(body))
                        })
                })
        });
        let nested_send = rows.iter().filter(|row| row["op"] == "BLOCK").any(|row| {
            let child = row["args"].get(1).and_then(J::as_u64)
                .and_then(|i| record["children"].get(i as usize)).and_then(J::as_u64)
                .and_then(|id| world.records.get(&id));
            child.is_some_and(|child| child["instructions"].as_array().is_some_and(|rows|
                rows.iter().any(|row| matches!(row["op"].as_str(), Some("SSEND" | "SSEND0"))
                    && row["args"].get(1).and_then(J::as_u64)
                        .and_then(|i| child["symbols"].get(i as usize)).and_then(J::as_str) == Some(name))))
        });
        if bound_method || nested_send { hints.insert(id); }
    }
    hints
}

#[cfg(test)]
mod callback_recursion_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn an_unresolved_demand_replays_only_when_extra_candidates_were_added() {
        for (callbacks, resumed, inputs, producers) in [
            (0, 0, 0, 0), (1, 0, 0, 0), (0, 1, 0, 0), (0, 0, 1, 0), (0, 0, 0, 1), (1, 1, 1, 1),
        ] {
            let mut calls = 0;
            let result = with_callback_recursion_hints(|hints| {
                calls += 1;
                if let Some(hints) = hints {
                    hints.callbacks.set(callbacks);
                    hints.resumed.set(resumed);
                    hints.callback_inputs.set(inputs);
                    hints.producer_sites.set(producers);
                }
                Err(Failure::NeedHashPromotion(3, None))
            });
            assert!(matches!(result, Err(Failure::NeedHashPromotion(3, None))));
            assert_eq!(calls, 1 + usize::from(callbacks + resumed + inputs + producers > 0));
        }
    }

    #[test]
    fn scheduling_recognizes_only_straight_line_literal_block_consumers() {
        let literal = json!({"instructions": [
            {"op":"ENTER","args":[1]}, {"op":"MOVE","args":[2,1]},
            {"op":"STRING","args":[3,0]}, {"op":"RETURN","args":[3]}]});
        assert!(returns_literal_without_yield(&literal));
        for op in ["MOVE", "SEND", "JMP", "GETUPVAR"] {
            let mut body = literal.clone();
            body["instructions"][2]["op"] = json!(op);
            assert!(!returns_literal_without_yield(&body));
        }
        let mut body = literal.clone();
        body["instructions"][3]["args"] = json!([2]);
        assert!(!returns_literal_without_yield(&body));
        let mut body = literal;
        body["instructions"][2]["core_fixed"] = json!(true);
        assert!(!returns_literal_without_yield(&body));
        let rows = json!([{"op":"SSENDB","args":[1,0,1]}]);
        let symbols = json!(["label"]);
        assert!(!uses_bound_callback(rows.as_array().unwrap(), &symbols, 3, |s| s == "label"));
        let rows = json!([{"op":"SENDB","args":[1,0,1]}]);
        assert!(uses_bound_callback(rows.as_array().unwrap(), &symbols, 3, |_| true));
    }

    #[test]
    fn bound_method_must_be_called_or_passed_as_the_block() {
        let symbols = json!(["call", "arity"]);
        let uses = |instructions: J| uses_bound_callback(instructions.as_array().unwrap(), &symbols, 3, |_| false);
        assert!(uses(json!([{"op":"MOVE","args":[4,1]}, {"op":"SEND","args":[3,0,1]}])));
        assert!(uses(json!([{"op":"SSENDB","args":[1,0,1]}])));
        assert!(!uses(json!([{"op":"SEND0","args":[3,1]}])));
        assert!(!uses(json!([{"op":"SENDB","args":[1,0,2]}])));
        assert!(!uses(json!([{"op":"LOADNIL","args":[3]}, {"op":"SEND0","args":[3,0]}])));
        assert!(!uses(json!([{"op":"SENDB","args":[2,0,0]}, {"op":"LOADSYM","args":[2,1]}])));
        assert!(uses(json!([{"op":"SEND0","args":[3,0]}, {"op":"MOVE","args":[3,3]}])));
        assert!(!uses(json!([{"op":"JMP","args":[8]}, {"op":"SEND0","args":[3,0]}])));
    }

    #[test]
    fn recursive_callbacks_are_hints_only_for_the_matching_method() {
        let body = json!([
            {"op":"LOADSYM","args":[4,0]}, {"op":"SSEND","args":[3,1,1]},
            {"op":"SENDB","args":[2,2,0]}
        ]);
        let world = World::new(json!({
            "classes": {}, "objects": [],
            "methods": {"App#walk":1, "App#alias":1, "App#fold":2, "App#native":4, "App#other":5},
            "core_methods":{"App#native":4},
            "ireps": [
                {"id":1, "symbols":["walk","method","map"], "instructions":body},
                {"id":2, "children":[3], "instructions":[{"op":"BLOCK","args":[1,0]}]},
                {"id":3, "symbols":["fold"], "instructions":[{"op":"SSEND0","args":[0,0]}]},
                {"id":4, "symbols":["native","method","map"], "instructions":body},
                {"id":5, "symbols":["other","method"], "instructions":[
                    {"op":"LOADSYM","args":[2,0]}, {"op":"SSEND","args":[3,1,1]}
                ]}
            ]
        })).unwrap();
        assert_eq!(callback_recursion_hints(&world), [1, 2].into_iter().collect());
    }
}

struct AdmissionState(crate::native_admission::Pass);

impl PartialEq for AdmissionState {
    fn eq(&self, other: &Self) -> bool { self.0.same_inputs(&other.0) }
}

fn analyze_passes(
    world: &World, mut contracts: Contracts, receiver: Value, rack_binary: bool,
    reporter: Option<crate::analysis_log::Reporter>,
    policy: crate::convergence::Policy, total_work: &crate::convergence::TotalWork, profiles: &crate::analysis_profile::Run,
    mixed_reference_attempts: Option<Rc<Cell<usize>>>,
    extended_continuation_joins: Option<Rc<Cell<usize>>>,
    hash_merge_budget: Option<(usize, Rc<Cell<usize>>)>,
    callback_hints: Option<Rc<BoundaryHints>>,
    initial_string_retags: bool, row_encodings: bool,
) -> Result<Application, Failure> {
    if crate::load_hints::pending() { return Err("capture interrupted".into()); }
    contracts.cache_analysis(world);
    let prepared_source = crate::machine::capture::prepare(world.clone(), reporter)?;
    if std::env::var("CHIBURU_STATIC_MEMO_SUMMARIES").as_deref() != Ok("0") {
        prepared_source.pure_summaries.borrow_mut().memos = Some(Default::default());
    }
    // A later iteration may see an Array stored by an earlier iteration.
    // If a write expands the item domain, discard the narrow analysis.
    // Measure how much the Array-domain restart costs when discovery already
    // knows the wider domain. This setting is only for the comparison.
    let mut nested_shared_arrays =
        std::env::var("CHIBURU_TRIAL_ARRAY_DOMAIN_DEPENDENCIES").as_deref() == Ok("preseed");
    let mut shared_string_writes = false;
    // Allow shared Strings to carry their runtime encoding from the first
    // pass. Otherwise the first encoding demand restarts the whole entry.
    let mut shared_string_retags = initial_string_retags;
    let mut pin_string_copies = false;
    let mut shared_collection_freeze = false;
    let mut value_producers = true;
    let mut environment_projections = true;
    let mut native_methods = std::collections::BTreeSet::new();
    let admission = std::rc::Rc::new(std::cell::RefCell::new(crate::native_admission::Pass::default()));
    // Apply the existing inline representation from the first admission pass.
    admission.borrow_mut().shared_saved_arrays_disabled =
        std::env::var("CHIBURU_STATIC_INLINE_INITIAL_ARRAYS").as_deref() == Ok("1");
    admission.borrow_mut().producer_site_hints = callback_hints.as_ref().map(|h| h.producer_sites.clone());
    admission.borrow_mut().callback_input_hints = callback_hints.as_ref().map(|h| h.callback_inputs.clone());
    // An outer replay resets the pass number. Record the actual
    // starting policy, even when its first pass ends in discovery.
    let mut replay_policy = profiles.saving().then(|| serde_json::json!({
        "callback_hints": callback_hints.is_some(),
        "hash_merge_widening": hash_merge_budget.is_some(),
        "mixed_reference_join": mixed_reference_attempts.is_some(),
        "extended_continuation_join": extended_continuation_joins.is_some(),
        "string_retags": initial_string_retags, "row_encodings": row_encodings,
    }));
    admission.borrow_mut().hash_merge_budget = hash_merge_budget;
    admission.borrow_mut().skip_graph_partitions = policy.skip_graph_partitions;
    admission.borrow_mut().mixed_reference_attempts = mixed_reference_attempts;
    admission.borrow_mut().extended_continuation_joins = extended_continuation_joins;
    let reuse = std::rc::Rc::new(std::cell::RefCell::new(crate::recursive_methods::RestartCache::default()));
    let resume_enabled = callback_hints.is_some()
        && std::env::var_os("CHIBURU_STATIC_METHOD_RESUME")
            .or_else(|| std::env::var_os("CHIBURU_TRIAL_METHOD_RESUME"))
            .is_none_or(|setting| setting == "1");
    // An unsuccessful trial gets the normal clean retry without any hints.
    if callback_hints.is_none() { crate::load_hints::reset(); }
    if let Some(hints) = &callback_hints {
        if crate::load_hints::restore(&mut admission.borrow_mut(), &mut native_methods, &mut nested_shared_arrays) {
            hints.load_hints.set(true);
            if !native_methods.is_empty() {
                native_methods.extend(callback_recursion_hints(world));
            }
            if let Some(reporter) = reporter {
                let pass = admission.borrow();
                reporter.event("capture_resume", serde_json::json!({
                    "boundaries": native_methods.len(), "arrays": pass.shared_saved_arrays.len(),
                    "fields": pass.fields.report(), "environment": pass.environment.len(), "error_shapes": pass.binding_error_shapes.len(),
                }));
            }
        }
    }
    if callback_hints.is_some() && crate::world::LOAD_REQUEST.get().is_some() {
        crate::load_hints::observe(&admission);
    }
    let mut retried_with_completed_bodies = false;
    let mut completed_visits = 0;
    let facts = |methods: &std::collections::BTreeSet<u64>, app: Option<&Application>| {
        let mut fields = admission.borrow().fields.report();
        // Counts identify growth without serializing exception payloads or
        // comparing pass-local tag numbers.
        let shapes = admission.borrow().environment.iter().filter_map(|(record, keys)| {
            let entries = keys.iter().filter_map(|(key, (_, domain))| {
                let count = domain.as_ref()?.exception_shapes();
                (count > 0).then(|| serde_json::json!({"key": key, "count": count}))
            }).collect::<Vec<_>>();
            (!entries.is_empty()).then(|| (record.to_string(), entries.into()))
        }).collect::<serde_json::Map<_, _>>();
        fields["environment_exception_shapes"] = shapes.into();
        fields["native_boundaries"] = serde_json::json!(methods);
        fields["shared_saved_arrays"] = serde_json::json!(admission.borrow().shared_saved_arrays);
        fields["shared_saved_arrays_disabled"] = admission.borrow().shared_saved_arrays_disabled.into();
        if let Some(app) = app {
            let signatures = app.plan.native_function_report().as_array().into_iter().flatten()
                .filter_map(|row| Some((row["id"].as_u64()?.to_string(), row["arguments"].clone())))
                .collect::<serde_json::Map<_, _>>();
            fields["native_signatures"] = signatures.into();
        }
        fields
    };
    let mut rounds = crate::convergence::Rounds::new(policy.slots);
    for pass in 1u32.. {
        let pass_policy = total_work.constrain_pass(policy)?;
        let pass_profile = profiles.for_pass(pass, "admission");
        let trace = pass_profile.refusal.clone();
        reuse.borrow_mut().advance_pass(&pass_profile);
        admission.borrow_mut().begin();
        if crate::world::LOAD_REQUEST.get().is_some() {
            crate::recursive_methods::restart::begin_pass(callback_hints.is_some(), &prepared_source.world);
        }
        let mut log = reporter.map(|reporter| reporter.begin_pass(pass, completed_visits, facts(&native_methods, None)));
        let heap_strings = std::rc::Rc::new(std::cell::RefCell::new(crate::heap_strings::Facts::default()));
        let resume = (resume_enabled && !nested_shared_arrays)
            .then(crate::method_resume::Discovery::default);
        total_work.begin("admission");
        let mut result = analyze_entry(
            pass_policy, total_work, pass_profile, &prepared_source, contracts.clone(), receiver.clone(), rack_binary, nested_shared_arrays, shared_string_writes, shared_string_retags, pin_string_copies, row_encodings, shared_collection_freeze,
            std::rc::Rc::new(native_methods.clone()), admission.clone(), heap_strings.clone(), reuse.clone(), value_producers, environment_projections, resume.clone(), &mut log,
        );
        if crate::load_hints::pending() { return Err("capture interrupted".into()); }
        // A mixed-domain suffix only suggests source boundaries and field inputs.
        // Its graph and native proofs must be discarded even on success.
        let new_boundary = matches!(&result, Err(Failure::NeedNativeBoundary(rid))
            if world.records.contains_key(rid) && !native_methods.contains(rid));
        if resume.as_ref().is_some_and(|resume| resume.rollback(&admission, new_boundary)) {
            *reuse.borrow_mut() = Default::default();
            callback_hints.as_ref().unwrap().resumed.update(|count| count + 1);
            if new_boundary {
                nested_shared_arrays = true;
            } else {
                // Process the original demand through the ordinary restart path.
                result = Err(Failure::SharedArrayDomain);
            }
        }
        // The complete entry uses compact method boundaries. If discovery
        // happened to finish without a deferred branch, verify it once too.
        let verify_boundaries = result.is_ok() && {
            let pass = admission.borrow();
            !pass.compact_request_methods && pass.used_discovery_inlining
        };
        if verify_boundaries {
            admission.borrow_mut().compact_request_methods = true;
        }
        let refusal_id = match &result {
            Err(Failure::Refusal(reason)) => Some(total_work.remember_refusal(reason, &trace)),
            _ => None,
        };
        let mut retry_change = None;
        let source_restart = match &result {
            Ok(_) => verify_boundaries || admission.borrow().dirty,
            Err(Failure::DiscoveryBranches(count)) if *count > 0 && admission.borrow().dirty => {
                admission.borrow_mut().inline_observed_producers();
                true
            }
            Err(error) if admission.borrow().budget(error) => true,
            Err(Failure::NeedHashCopyDomain(_)) => true,
            Err(Failure::SharedArrayDomain) if !nested_shared_arrays => {
                nested_shared_arrays = true;
                true
            }
            Err(Failure::NeedSharedStringWrites) if !shared_string_writes => {
                shared_string_writes = true;
                true
            }
            Err(Failure::NeedSharedStringRetags) if !pin_string_copies => {
                shared_string_retags = true;
                pin_string_copies = true;
                true
            }
            Err(Failure::NeedSharedCollectionFreeze) if !shared_collection_freeze => {
                shared_collection_freeze = true;
                true
            }
            Err(Failure::NeedTreePromotion(crate::value::Value::Dynamic { .. }, schema)) => {
                // No outlined region owned every producer. Recheck the
                // entry with the widened fields, including earlier reads.
                let proposal = (**schema).clone().into_contract()?;
                let mut pass = admission.borrow_mut();
                if pass.instance_contracts.contains(&proposal) { false } else {
                    std::rc::Rc::make_mut(&mut pass.instance_contracts).push(proposal);
                    pass.revision += 1;
                    *reuse.borrow_mut() = Default::default();
                    true
                }
            }
            Err(Failure::NeedSharedSavedHash(id, layout)) => {
                let mut pass = admission.borrow_mut();
                if pass.shared_saved_hashes.get(id) == Some(layout.as_ref()) { false } else {
                    pass.shared_saved_hashes.insert(*id, (**layout).clone());
                    pass.revision += 1;
                    true
                }
            }
            Err(Failure::NeedSharedSavedArray(id)) => admission.borrow_mut().shared_saved_arrays.insert(*id),
            Err(Failure::NeedSharedSavedCollections(headers)) => headers.install(&mut admission.borrow_mut()),
            Err(Failure::NeedNativeBoundary(rid)) => {
                let first = native_methods.is_empty();
                let changed = world.records.contains_key(rid) && native_methods.insert(*rid);
                if first && changed {
                    if let Some(count) = &callback_hints {
                        // Seed only after observing a real cycle. A failed analysis
                        // can then be replayed with on-demand boundaries.
                        native_methods.extend(callback_recursion_hints(world));
                        // A later representation restart may clear the boundary set.
                        count.callbacks.set(count.callbacks.get().max(native_methods.len() - 1));
                    }
                }
                changed
            }
            // A shared result may be too broad for an operation the inline
            // caller could prove separately on each source path.
            Err(error @ Failure::Refusal(_)) => {
                let mut state = admission.borrow_mut();
                retry_change = state.retry_without_grouping(error);
                if retry_change.is_none() {
                    if value_producers && state.value_producers_used {
                        value_producers = false;
                        retry_change = Some("disable_value_producers");
                    } else if environment_projections && state.environment_projections_used {
                        environment_projections = false;
                        retry_change = Some("disable_environment_projections");
                    }
                }
                retry_change.is_some()
            }
            Err(_) => false,
        };
        let inline_saved_array_on_refusal = !source_restart
            && matches!(&result, Err(Failure::Refusal(_)))
            && !admission.borrow().shared_saved_arrays.is_empty();
        // A budget stop can close and publish expensive callees before
        // exhausting the caller's pass. Give those reusable bodies one pass
        // at the same source facts and budgets.
        let reuse_restart = !source_restart
            && !retried_with_completed_bodies
            && matches!(&result, Err(Failure::Budget(_)))
            && reuse.borrow().has_completed_groups();
        // Give the shared signatures the same completed-body retry as the
        // exact signatures before discarding their results on a limit.
        let sharing_restart = !source_restart && !reuse_restart && !inline_saved_array_on_refusal
            && result.as_ref().is_err_and(|error| {
                let mut state = admission.borrow_mut();
                retry_change = state.retry_without_grouping(error).or_else(|| {
                    if state.retry_without_recursive_saved_sharing(error) {
                        Some("disable_recursive_saved_sharing")
                    } else if state.retry_without_recursive_byte_sharing(error) {
                        Some("disable_recursive_byte_sharing")
                    } else {
                        None
                    }
                });
                retry_change.is_some()
            });
        let inline_saved_array_restart = (inline_saved_array_on_refusal
            || (!source_restart && !reuse_restart && !sharing_restart
                && matches!(&result, Err(Failure::Budget(_)))))
            && admission.borrow_mut().disable_shared_saved_arrays();
        if inline_saved_array_restart {
            retry_change = Some("inline_saved_arrays");
            // Shared headers can widen value domains and multiply branches.
            // Rebuild the analysis from the initialization image so every
            // alias is materialized consistently in the inline analysis.
            // The array domain depends on the chosen headers. String write,
            // encoding and freeze capabilities are monotone obligations of
            // the program, even if an earlier discovery used other headers.
            nested_shared_arrays = false;
            value_producers = true;
            environment_projections = true;
            // Keep independently verified groups, never the old heap or
            // the entry proof. Each replay checks its actual read set.
            reuse.borrow_mut().change_headers();
        }
        let mut restart = source_restart || reuse_restart || sharing_restart || inline_saved_array_restart;
        if restart || matches!(&result, Err(Failure::Budget(_))) {
            if let Some(error) = total_work.exhausted() {
                result = Err(error);
                restart = false;
            }
        }
        if restart {
            // Learn from work already done in this pass. Exception sharing
            // alone never requests another pass over the application.
            let observed = std::mem::take(&mut reuse.borrow_mut().observed_exception_arguments);
            let mut state = admission.borrow_mut();
            if !state.early_exception_sharing_disabled {
                crate::recursive_methods::remember_exception_arguments(&mut state.early_exception_arguments, observed);
            }
            drop(state);
            crate::load_hints::remember(&admission.borrow(), &native_methods, nested_shared_arrays);
            let next = rounds.next(pass as usize, false, || (
                AdmissionState(admission.borrow().clone()), native_methods.clone(),
                [nested_shared_arrays, shared_string_writes, shared_string_retags, pin_string_copies, shared_collection_freeze,
                 value_producers, environment_projections, reuse_restart],
            ));
            if let Err(reason) = next {
                result = Err(Failure::Budget(format!("admission inference round {pass}: {reason}")));
                restart = false;
            }
        }
        retried_with_completed_bodies = reuse_restart;
        if log.is_some() || profiles.saving() {
            let (outcome, reason) = match (restart, &result) {
                (true, Ok(_)) if verify_boundaries => ("restart", Some("verify compact native call boundaries".into())),
                (true, Ok(_)) => ("restart", Some("source dependencies changed".into())),
                (true, Err(error)) if reuse_restart => (
                    "restart", Some(format!("retry with completed native bodies after {error:?}")),
                ),
                (true, Err(error)) if sharing_restart => (
                    "restart", Some(format!("retry with narrower native call contracts after {error:?}")),
                ),
                (true, Err(error)) if inline_saved_array_restart => (
                    "restart", Some(format!("retry with inline initialized arrays after {error:?}")),
                ),
                (true, Err(error)) => ("restart", Some(format!("{error:?}"))),
                (false, Ok(_)) => ("fixed_point", None),
                (false, Err(error)) => ("failed", Some(format!("{error:?}"))),
            };
            profiles.finish_admission(pass, outcome, reason.as_deref(), retry_change.filter(|_| restart), refusal_id, replay_policy.take());
            if let Some(log) = log {
                completed_visits += log.visits;
                log.finish(outcome, reason, facts(&native_methods, result.as_ref().ok()));
            }
        }
        if !restart {
            let mut application = result?;
            let mut report = admission.borrow().report(pass);
            // Reuse an encoding replay when possible. A completed entry
            // remains available if the proposed grouping cannot be proved.
            let bounds = heap_strings.borrow().replay();
            let graphs = admission.borrow_mut().graph_replay.take();
            if bounds.is_some() || graphs.is_some() {
                if let Ok(replay_policy) = total_work.constrain_pass(policy) {
                    let encoding = bounds.is_some();
                    let grouping = graphs.is_some();
                    let phase = if encoding { "heap_encoding_replay" } else { "graph_partition_replay" };
                    let narrowed = Rc::new(std::cell::RefCell::new(bounds.unwrap_or_default()));
                    let replay = Rc::new(std::cell::RefCell::new(admission.borrow().clone()));
                    if let Some(graphs) = graphs { replay.borrow_mut().input_sets = graphs; }
                    total_work.begin(phase);
                    let candidate = crate::analysis_log::phase(reporter, phase, || analyze_entry(
                        replay_policy, total_work, profiles.for_pass(pass, phase),
                        &prepared_source, contracts.clone(), receiver.clone(), rack_binary, nested_shared_arrays,
                        shared_string_writes, shared_string_retags, pin_string_copies, row_encodings, shared_collection_freeze,
                        Rc::new(native_methods.clone()), replay.clone(), narrowed.clone(), reuse.clone(),
                        value_producers, environment_projections, None, &mut None,
                    ));
                    if let Ok(candidate) = candidate {
                        if !replay.borrow().dirty && (!encoding || narrowed.borrow().respects_bounds())
                            && (!grouping || (candidate.plan.native_functions.len() < application.plan.native_functions.len()
                                && candidate.plan.instruction_visits <= application.plan.instruction_visits))
                        {
                            if encoding { report["heap_encoding_replay"] = true.into(); }
                            if grouping {
                                report["graph_partition_replay"] = serde_json::json!({
                                    "before_visits": application.plan.instruction_visits,
                                    "after_visits": candidate.plan.instruction_visits,
                                });
                                report["graph_partitions"] = crate::recursive_methods::input_sets::report(&replay.borrow().input_sets);
                            }
                            application = candidate;
                        }
                    }
                }
            }
            application.plan.native_admission = Some(report);
            return Ok(application);
        }
    }
    Err("native boundary selection did not stabilize".into())
}

fn analyze_entry(
    policy: crate::convergence::Policy, total_work: &crate::convergence::TotalWork, profiles: crate::analysis_profile::Run,
    prepared_source: &Machine,
    contracts: Contracts,
    receiver: Value,
    rack_binary: bool,
    nested_shared_arrays: bool,
    shared_string_writes: bool,
    shared_string_retags: bool, pin_string_copies: bool, row_encodings: bool,
    shared_collection_freeze: bool,
    native_methods: std::rc::Rc<std::collections::BTreeSet<u64>>,
    admission: std::rc::Rc<std::cell::RefCell<crate::native_admission::Pass>>,
    heap_strings: std::rc::Rc<std::cell::RefCell<crate::heap_strings::Facts>>,
    restart_reuse: std::rc::Rc<std::cell::RefCell<crate::recursive_methods::RestartCache>>,
    value_producers: bool,
    environment_projections: bool,
    method_resume: Option<crate::method_resume::Discovery>,
    log: &mut Option<crate::analysis_log::Pass>,
) -> Result<Application, Failure> {
    let mut m = prepared_source.fresh_analysis_pass();
    m.trace_log = log.as_ref().map(crate::analysis_log::Pass::trace_log);
    m.nested_shared_arrays = nested_shared_arrays;
    m.method_resume = method_resume;
    m.expressions.borrow_mut().shared_string_writes = shared_string_writes;
    m.expressions.borrow_mut().shared_string_retags = shared_string_retags;
    m.expressions.borrow_mut().pin_string_copies = pin_string_copies;
    m.expressions.borrow_mut().row_encodings = row_encodings;
    m.expressions.borrow_mut().shared_collection_freeze = shared_collection_freeze;
    m.discovered_native_methods = native_methods;
    m.expressions.borrow_mut().binding_error_shapes = admission.borrow().binding_error_shapes.clone();
    m.native_admission = admission.clone();
    m.heap_strings = heap_strings.clone();
    crate::saved::bind_shared_collections(&mut m, &admission.borrow().shared_saved_arrays)?;
    m.restart_reuse = Some(restart_reuse.clone());
    m.value_producers = value_producers;
    m.environment_projections = environment_projections;
    m.node_budget = policy.ceiling;
    m.block_versions = policy.block_versions;
    m.request_work = policy.window.map(|window| Rc::new(std::cell::RefCell::new(crate::convergence::Work::new(window))));
    m.profile_run = profiles;
    if let Some(limit) = std::env::var_os("CHIBURU_NATIVE_BRANCH_BUDGET") {
        m.branch_budget = limit
            .to_str()
            .and_then(|value| value.parse::<usize>().ok())
            .filter(|value| *value != 0)
            .ok_or("invalid native branch budget")?;
    }
    m.contracts = Some(contracts);
    let export = m.world.snapshot["string_export"].as_str().map(str::to_owned);
    if export.is_some() {
        enter_export(&mut m, receiver)?;
    } else {
        enter_rack(&mut m, receiver, rack_binary)?;
    }
    let source_records = m.world.records.len();
    m.world.cache_analysis();
    let regexp_engine = m.world.literal_regexp.clone();
    let native = m.recursive_methods.clone();
    let mut visits = 0;
    let result = crate::symbolic::analyze_with_log(m, log, &mut visits);
    {
        let registry = native.borrow();
        total_work.charge(visits, registry.branch_forks, registry.body_analyses);
        total_work.record_retries(&registry.reuse.retry);
    }
    if !admission.borrow().input_sets_disabled {
        let mut pass = admission.borrow_mut();
        if pass.dirty || result.is_ok() && !pass.compact_request_methods && pass.used_discovery_inlining {
            crate::recursive_methods::input_sets::observe(&mut pass.input_sets, &native.borrow(), false);
        } else if result.is_ok() {
            let mut table = pass.input_sets.clone();
            if crate::recursive_methods::input_sets::observe(&mut table, &native.borrow(), true) {
                pass.graph_replay = Some(table);
            }
        }
    }
    if (result.is_err() || admission.borrow().dirty) && !admission.borrow().early_exception_sharing_disabled {
        let direct = std::env::var("CHIBURU_STATIC_SHARE_EXCEPTION_ARGUMENTS").as_deref() != Ok("0");
        crate::recursive_methods::partitions::observe(&mut admission.borrow_mut().partitions, &native.borrow(), direct);
        if direct && shared_string_retags {
            restart_reuse.borrow_mut().observed_exception_arguments =
                crate::recursive_methods::observed_exception_arguments(&native.borrow());
        }
    }
    let mut plan = result?;
    plan.string_export = export;
    heap_strings.borrow().validate()?;
    if !admission.borrow().dirty {
        plan.ordered_hash_iterations = crate::hash_iteration::validate(&plan)?;
    }
    let responses = std::mem::take(&mut plan.rack_responses);
    let regexp_definitions = regexp_engine.borrow().definitions();
    Ok(Application {
        source_records,
        nested_shared_arrays,
        plan,
        responses,
        regexp_definitions,
    })
}

fn enter_export(m: &mut Machine, entry: Value) -> Result<(), Failure> {
    m.entry_result = Some(EntryResult::Text);
    let Value::Saved(id) = entry else { return Err("missing export block".into()) };
    let rid = m.world.objects.get(&id).and_then(|o| o["irep"].as_u64())
        .ok_or("export needs a captured Ruby block")?;
    let closure = m.saved_closure(&serde_json::json!({"ref": id}), rid, &Value::Nil, false)?;
    let Value::Block { receiver, .. } = &closure else { return Err("invalid export block".into()) };
    let receiver = receiver.as_ref().clone();
    let input = m.expressions.borrow_mut().intern(crate::expr::Expr::TextInput, crate::expr::Types::BYTES);
    m.enter(Call {
        rid, receiver, args: vec![input], closure, block: Value::Nil,
        entry: None, keywords: vec![], destination: 0,
    })
}

fn enter_rack(m: &mut Machine, receiver: Value, rack_binary: bool) -> Result<(), Failure> {
    m.entry_result = Some(EntryResult::Rack(crate::rack_response::Mode::Direct));
    m.rack_binary = rack_binary;
    let body = crate::request_resources::body(&mut m.expressions.borrow_mut(), rack_binary);
    crate::request_resources::seed(&mut m.state, body)?;
    let (v, state) = m.state.allocate(
        "Array",
        "Array",
        Default::default(),
        vec![Value::int(1), Value::int(3)],
    );
    m.state = state;
    for (k, v) in [
        ("rack.version", v),
        ("rack.multithread", Value::Bool(false)),
        ("rack.multiprocess", Value::Bool(false)),
        ("rack.run_once", Value::Bool(true)),
        ("CHIBURU_URL_SCHEME", Value::Nil),
    ] {
        let key = Value::text(k);
        m.state.bind_env(key, v, k != "CHIBURU_URL_SCHEME");
    }
    let scheme = m.expressions.borrow_mut().intern(
        crate::expr::Expr::Field(b"CHIBURU_URL_SCHEME".to_vec()),
        crate::expr::Types::OPTIONAL_BYTES,
    );
    let nil = m.expressions.borrow_mut().apply(
        crate::expr::PureOp::IsNil,
        vec![scheme.clone()],
        crate::expr::Types::BOOL,
    );
    let scheme = m.expressions.borrow_mut().intern(
        crate::expr::Expr::Select {
            test: nil.into(),
            yes: Value::text("http"),
            no: scheme,
        },
        crate::expr::Types::BYTES,
    );
    m.state.bind_env(Value::text("rack.url_scheme"), scheme, true);
    crate::request_environment::seed_input_contract(m)?;
    let owner = m.world.owner(&receiver, &m.state)?;
    let (rid, closure, key) = m
        .world
        .lookup(&owner, "call", false, false, false, None)?
        .ok_or("application call missing")?;
    if !closure.is_null() {
        return Err("application method closure not migrated".into());
    }
    m.enter_with(Call {
        rid,
        receiver,
        args: vec![Value::Environment],
        closure: Value::Nil,
        block: Value::Nil,
        entry: Some(key),
        keywords: vec![],
        destination: 0,
    }, crate::machine::ReturnTo::RackResponse)
}
