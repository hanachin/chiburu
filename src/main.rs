use chiburu_analysis::{
    load_hints,
    analysis_log::{phase, Reporter},
    builtins::Failure,
    returning_boundary,
};
use sha2::{Digest, Sha256};
use std::{fs, path::PathBuf};
fn sha(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}
fn release_layout(release: &chiburu_analysis::wasm_compact::Release) -> serde_json::Value {
    let digest = sha(&release.wasm);
    if release.report["request_gc"] == true {
        serde_json::json!({"mutable_globals":[], "request_fields":release.roles,
                           "library_modules":release.report["library_modules"], "wasm_sha256":digest})
    } else {
        serde_json::json!({"mutable_globals":release.roles,"wasm_sha256":digest})
    }
}
fn write_release(
    dir: &std::path::Path,
    reporter: Option<Reporter>,
    plan: chiburu_analysis::wasm_compact::ReleasePlan,
    static_aot: bool,
    manifest: &mut serde_json::Value,
) -> Result<(), String> {
    let release = phase(reporter, "release_optimization", || plan.finish(static_aot))?;
    let layout = release_layout(&release);
    let mut artifacts = serde_json::Map::new();
    fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    for (name, bytes) in [
        ("app.checked.wasm", release.wasm),
        ("app.global-layout.json", layout.to_string().into_bytes()),
        ("app.compaction.json", release.report.to_string().into_bytes()),
    ] {
        artifacts.insert(name.into(), sha(&bytes).into());
        fs::write(dir.join(name), bytes).map_err(|e| e.to_string())?;
    }
    manifest["release_artifacts"] = artifacts.into();
    Ok(())
}
fn emit_returning(
    dir: &std::path::Path,
    reporter: Option<Reporter>,
    result: returning_boundary::Output,
    static_refusal: Option<&str>,
    release: bool,
) -> Result<(), String> {
    let mut manifest = result.proof;
    if release {
        write_release(dir, reporter, result.release_plan, false, &mut manifest)?;
    }
    if let Some(reason) = static_refusal {
        manifest["static_refusal"] = reason.into();
    }
    manifest["wasm_bytes"] = result.wasm.len().into();
    manifest["wasm_sha256"] = sha(&result.wasm).into();
    let json = serde_json::to_string_pretty(&manifest).map_err(|error| error.to_string())?;
    phase(reporter, "write_output", || {
        fs::create_dir_all(dir).map_err(|error| error.to_string())?;
        fs::write(dir.join("application.wasm"), result.wasm).map_err(|error| error.to_string())?;
        fs::write(dir.join("manifest.json"), &json).map_err(|error| error.to_string())?;
        fs::write(dir.join("app.mjs"), returning_boundary::BINDING).map_err(|error| error.to_string())?;
        println!("{json}");
        Ok(())
    })
}

/// Keep the decoded candidate through selection. EOF discards a losing trial.
fn optimizer_trial(source: &str) -> Result<(), String> {
    use std::io::{BufRead, Write};
    let input = fs::read(source).map_err(|e| e.to_string())?;
    let (mut trial, summary) = chiburu_analysis::wasm_compact::Trial::compact(&input)?;
    let mut summary = Some(summary);
    for line in std::io::stdin().lock().lines() {
        let (operation, target): (String, String) =
            serde_json::from_str(&line.map_err(|e| e.to_string())?).map_err(|e| e.to_string())?;
        let (bytes, report) = match operation.as_str() {
            "compact" => (trial.encode()?, summary.take().ok_or("already compacted")?),
            "inline" => {
                let report = trial.inline()?;
                (trial.encode()?, report)
            }
            "finish" | "seal" => {
                let release = trial.finish(operation == "finish")?;
                let layout = release_layout(&release);
                fs::write(target, release.wasm).map_err(|e| e.to_string())?;
                println!("{}", serde_json::json!({"layout":layout,"report":release.report}));
                return Ok(());
            }
            _ => return Err("unknown optimization step".into()),
        };
        fs::write(target, bytes).map_err(|e| e.to_string())?;
        println!("{report}");
        std::io::stdout().flush().map_err(|e| e.to_string())?;
    }
    Ok(())
}

fn run() -> Result<(), String> {
    let mut args = std::env::args().skip(1).collect::<Vec<_>>();
    if let [operation, source] = args.as_slice() {
        if operation == "--optimizer-trial" {
            return optimizer_trial(source);
        }
    }
    if let [operation, source, target] = args.as_slice() {
        if matches!(
            operation.as_str(),
            "--coalesce-wasm-locals" | "--compact-wasm-dispatch" | "--compact-wasm-joins"
        ) {
            let input = fs::read(source).map_err(|error| error.to_string())?;
            let (output, report) = if operation == "--compact-wasm-joins" {
                let (output, report) = chiburu_analysis::wasm_compact::compact_joins(&input)?;
                (output, serde_json::to_value(report).map_err(|error| error.to_string())?)
            } else if operation == "--compact-wasm-dispatch" {
                chiburu_analysis::wasm_compact::compact_dispatch(&input)?
            } else {
                chiburu_analysis::wasm_compact::coalesce_large_locals(&input)?
            };
            fs::write(target, output).map_err(|error| error.to_string())?;
            println!("{report}");
            return Ok(());
        }
        if operation == "--inline-wasm-calls" {
            let input = fs::read(source).map_err(|error| error.to_string())?;
            let (output, report) = chiburu_analysis::wasm_compact::inline_static_calls(&input)?;
            fs::write(target, output).map_err(|error| error.to_string())?;
            println!(
                "{}",
                serde_json::to_string_pretty(&report).map_err(|error| error.to_string())?
            );
            return Ok(());
        }
        if matches!(
            operation.as_str(),
            "--localize-wasm-globals" | "--localize-release-globals"
        ) {
            let input = fs::read(source).map_err(|error| error.to_string())?;
            let (output, report) = if operation == "--localize-release-globals" {
                chiburu_analysis::wasm_compact::localize_release_globals(&input)?
            } else {
                chiburu_analysis::wasm_compact::localize_static_globals(&input)?
            };
            fs::write(target, output).map_err(|error| error.to_string())?;
            println!(
                "{}",
                serde_json::to_string_pretty(&report).map_err(|error| error.to_string())?
            );
            return Ok(());
        }
        if operation == "--seal-release-globals" {
            let input = fs::read(source).map_err(|error| error.to_string())?;
            let (output, roles) = chiburu_analysis::wasm_compact::release_globals::seal(&input)?;
            let report = serde_json::json!({"mutable_globals": roles, "wasm_sha256": sha(&output)});
            fs::write(target, output).map_err(|error| error.to_string())?;
            println!("{report}");
            return Ok(());
        }
        if operation == "--compact-wasm" {
            let input = fs::read(source).map_err(|error| error.to_string())?;
            let (output, report) = chiburu_analysis::wasm_compact::optimize_for_static(&input)?;
            fs::write(target, output).map_err(|error| error.to_string())?;
            println!(
                "{}",
                serde_json::to_string_pretty(&report).map_err(|error| error.to_string())?
            );
            return Ok(());
        }
        if operation == "--compact-generated-wasm" {
            let input = fs::read(source).map_err(|error| error.to_string())?;
            let (output, report) = chiburu_analysis::wasm_compact::generated::optimize_for_static(input)?;
            fs::write(target, output).map_err(|error| error.to_string())?;
            println!(
                "{}",
                serde_json::to_string_pretty(&report).map_err(|error| error.to_string())?
            );
            return Ok(());
        }
        let codec: Option<fn(serde_json::Value) -> Result<serde_json::Value, String>> = match operation.as_str() {
            "--review-pack" => Some(chiburu_analysis::review_plan::pack),
            "--review-expand" => Some(chiburu_analysis::review_plan::expand),
            _ => None,
        };
        if let Some(codec) = codec {
            let source_path = fs::canonicalize(source).map_err(|error| error.to_string())?;
            if fs::canonicalize(target).is_ok_and(|path| path == source_path) {
                return Err("review source and target must differ".into());
            }
            let bytes = fs::read(source).map_err(|error| error.to_string())?;
            let mut plan: serde_json::Value = serde_json::from_slice(&bytes).map_err(|error| error.to_string())?;
            if operation == "--review-expand" && plan.get("ir").is_some() && plan.get("plan").is_some() {
                plan = plan["plan"].take();
            }
            let mut output = serde_json::to_vec(&codec(plan)?).map_err(|error| error.to_string())?;
            output.push(b'\n');
            return fs::write(target, output).map_err(|error| error.to_string());
        }
    }
    let mut skip_graph_partitions = false;
    let mut capture = false;
    let mut returning = false;
    let mut auto = false;
    let mut release_global_markers = false;
    let mut release = false;
    let mut verbose = None;
    let mut seconds = None;
    let mut positional = Vec::new();
    let mut options = args.drain(..);
    while let Some(arg) = options.next() {
        match arg.as_str() {
            "--capture" => capture = true,
            "--no-graph-partitions" => skip_graph_partitions = true,
            "--returning" => returning = true,
            "--auto" => auto = true,
            "--static-release" => {
                release = true;
                release_global_markers = true;
            }
            "--release-global-markers" => release_global_markers = true,
            "--verbose" => verbose = Some(true),
            "--log-interval" => seconds = Some(options.next().ok_or("missing log interval")?),
            _ => positional.push(arg),
        }
    }
    let [source, baseline, output] = positional.as_slice() else {
        return Err(
            "usage: chiburu-analysis [--release-global-markers|--static-release] [--capture] [--auto|--returning] [--no-graph-partitions] [--verbose] [--log-interval SECONDS] SNAPSHOT.json BASELINE.json OUTPUT_DIRECTORY\n       chiburu-analysis --review-pack|--review-expand SOURCE.json TARGET.json\n       chiburu-analysis --compact-wasm|--compact-generated-wasm|--inline-wasm-calls|--coalesce-wasm-locals|--compact-wasm-dispatch|--compact-wasm-joins|--localize-wasm-globals|--localize-release-globals|--seal-release-globals INPUT.wasm OUTPUT.wasm"
                .into(),
        );
    };
    if returning && auto {
        return Err("choose either --auto or --returning".into());
    }
    let reporter = Reporter::configured(verbose, seconds.as_deref())?;
    let (input, baseline_bytes, input_hash, baseline_hash) = phase(reporter, "load_and_check_inputs", || {
        let input = fs::read(source).map_err(|e| e.to_string())?;
        let baseline = fs::read(baseline).map_err(|e| e.to_string())?;
        let (input_hash, baseline_hash) = (sha(&input), sha(&baseline));
        if baseline_hash != "15575ff2ca046ffc1cd2812767b7d579941aae77f80c1091179160f28ed2b1e3" {
            return Err("unrecognized core semantic baseline".into());
        }
        Ok::<_, String>((input, baseline, input_hash, baseline_hash))
    })?;
    let (snapshot, baseline) = phase(reporter, "program_input", || {
        let input_json = serde_json::from_slice(&input).map_err(|e| e.to_string())?;
        let baseline = serde_json::from_slice(&baseline_bytes).map_err(|e| e.to_string())?;
        let snapshot = if capture {
            chiburu_analysis::input::captured_program(input_json)?
        } else {
            input_json
        };
        Ok::<_, String>((snapshot, baseline))
    })?;
    drop((input, baseline_bytes));
    let dir = PathBuf::from(output);
    if returning {
        let result = phase(reporter, "returning_boundary", || {
            returning_boundary::select_boundary(
                snapshot,
                baseline,
                &input_hash,
                true,
                release_global_markers,
                returning_boundary::VmPolicy::Experiments,
            )
        })
        .map_err(|error| format!("returning boundary refused: {error}"))?;
        return emit_returning(&dir, reporter, result, None, release);
    }
    if auto && std::env::var_os("CHIBURU_RESUME_CAPTURE").is_some() {
        chiburu_analysis::world::LOAD_REQUEST.get_or_init(|| load_hints::suspend);
    }
    let string_export = snapshot.get("snapshot").unwrap_or(&snapshot).get("string_export").is_some();
    let entry = chiburu_analysis::application::prepare_entry(snapshot, baseline, reporter);
    let mut diagnostics = String::new();
    let result = entry.as_ref().map_err(Clone::clone).and_then(|entry| {
        chiburu_analysis::application::analyze_with_diagnostics(entry, reporter, skip_graph_partitions, &mut diagnostics)
    });
    // A speculative path may have caught the lookup failure. In no case
    // publish a plan or select a fallback while initialization is pending.
    if load_hints::pending() { return Ok(()); }
    load_hints::finish(reporter);
    let app = match result {
        Ok(app) => app,
        Err(Failure::Refusal(reason) | Failure::Budget(reason)) if auto && !string_export => {
            let result = match phase(reporter, "returning_boundary", || {
                returning_boundary::select_admitted(
                    entry.map_err(|e| format!("{e:?}"))?,
                    &input_hash,
                    false,
                    release_global_markers,
                    returning_boundary::VmPolicy::configured(),
                )
            }) {
                Ok(result) => result,
                Err(error @ returning_boundary::BoundaryFailure::EntryVmRequired) => {
                    eprintln!("static AOT: {reason}; returning VM boundary: {error}{diagnostics}");
                    // The packager can select the complete VM before running the Rack entry.
                    std::process::exit(3);
                }
                Err(error) => return Err(format!("static AOT: {reason}; returning VM boundary: {error}{diagnostics}")),
            };
            return emit_returning(&dir, reporter, result, Some(&reason), release);
        }
        Err(error) => return Err(format!("analysis refused: {error:?}{diagnostics}")),
    };
    drop(entry);
    let worker = std::env::var_os("CHIBURU_EDIT_WORKER").is_some() && std::env::var_os("CHIBURU_EDIT_SESSION").is_some();
    let permanent = chiburu_analysis::wasm::Symbols::default();
    let session = worker.then(|| chiburu_analysis::wasm::EditSession::new(&permanent));
    let emit = |app: chiburu_analysis::application::Application, input_hash: String, dir: &std::path::Path| -> Result<(), String> {
        let baseline_hash = baseline_hash.clone();
        let (out, mut manifest) = phase(reporter, "lowering", || {
            let symbols = chiburu_analysis::wasm::Symbols::default();
            let module = match &session {
                Some(session) => session.lower(&app, reporter, &symbols)?,
                None => chiburu_analysis::wasm::lower(&app, reporter, &symbols)?,
            };
            let manifest = phase(reporter, "release_analysis_storage", || {
                let mut manifest = application_manifest(app, auto, input_hash, baseline_hash)?;
                let inputs = chiburu_analysis::machine::edit_inputs::snapshot();
                if !inputs.is_empty() {
                    manifest["edit_integer_inputs"] = serde_json::json!(inputs);
                }
                manifest["graph_partitions_enabled"] = (!skip_graph_partitions).into();
                Ok::<_, String>(manifest)
            })?;
            #[cfg(all(target_os = "linux", target_env = "gnu"))]
            phase(reporter, "release_allocator_pages", || {
                unsafe extern "C" {
                    fn malloc_trim(pad: usize) -> std::ffi::c_int;
                }
                // The symbolic graph is gone. Discard free pages in the system
                // allocator before optimizing the emitted Wasm.
                // malloc_trim takes a byte count and needs no caller-owned memory.
                unsafe {
                    malloc_trim(0);
                }
                Ok::<_, String>(())
            })?;
            let out = module.assemble_with_globals(reporter, release_global_markers)?;
            Ok::<_, String>((out, manifest))
        })?;
        if release {
            write_release(&dir, reporter, out.release_plan, true, &mut manifest)?;
        }
        manifest["wasm_sha256"] = sha(&out.wasm).into();
        manifest["wasm_bytes"] = out.wasm.len().into();
        manifest["emitted_control_nodes"] = out.emitted_control_nodes.into();
        manifest["live_expression_nodes"] = out.live_expressions.into();
        manifest["literal_bytes"] = out.literal_bytes.into();
        manifest["host_imports"] = serde_json::to_value(&out.host_imports).map_err(|error| error.to_string())?;
        manifest["static_regexp_patterns"] =
            serde_json::to_value(out.static_regexp_patterns).map_err(|error| error.to_string())?;
        manifest["function_locals"] = serde_json::to_value(out.function_locals).map_err(|error| error.to_string())?;
        manifest["emission_optimization"] = out.emission_optimization;
        manifest["lower_presence"] = serde_json::to_value(&out.lower_presence).map_err(|error| error.to_string())?;
        manifest["control_layout"] = serde_json::to_value(&out.control_layout).map_err(|error| error.to_string())?;
        manifest["structured_control"] =
            serde_json::to_value(&out.structured_control).map_err(|error| error.to_string())?;
        manifest["wit_outputs"] = serde_json::to_value(&out.wit_outputs).map_err(|error| error.to_string())?;
        manifest["host_frames"] = serde_json::to_value(&out.host_frames).map_err(|error| error.to_string())?;
        if out
            .host_imports
            .iter()
            .any(|(module, name)| chiburu_analysis::uri_host::is_uri_decode(module, name))
        {
            manifest["uri_host_sources"] = serde_json::to_value(chiburu_analysis::uri_host::source_contract()?)
                .map_err(|error| error.to_string())?;
        }
        if let Some(operation) = chiburu_analysis::returning_host::string_contract(&out.host_imports) {
            manifest["returning_string"] = operation.clone();
        }
        if let Some(operation) = chiburu_analysis::time_vm_format::contract(&out.host_imports) {
            manifest["vm_time_format"] = operation.clone();
        }
        let timestamp_sources = chiburu_analysis::timestamp_host::source_contract(&out.host_imports)?;
        if !timestamp_sources.is_empty() {
            manifest["timestamp_host_sources"] =
                serde_json::to_value(timestamp_sources).map_err(|error| error.to_string())?;
        }
        let json = serde_json::to_string_pretty(&manifest).unwrap();
        phase(reporter, "write_output", || {
            fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
            fs::write(dir.join("application.wasm"), &out.wasm).map_err(|e| e.to_string())?;
            fs::write(dir.join("manifest.json"), &json).map_err(|e| e.to_string())
        })?;
        if !worker { println!("{json}"); }
        Ok(())
    };
    if !worker { return emit(app, input_hash, &dir); }
    emit(app.clone(), input_hash, &dir)?;
    use std::io::Write;
    let mut outcome = "ready".to_owned();
    loop {
        println!("[chiburu.edit] {outcome}");
        std::io::stdout().flush().map_err(|e| e.to_string())?;
        let mut line = String::new();
        if std::io::stdin().read_line(&mut line).map_err(|e| e.to_string())? == 0 { break; }
        let command: serde_json::Value = serde_json::from_str(&line).map_err(|e| e.to_string())?;
        let output = command["output"].as_str().map(std::path::Path::new).unwrap_or(&dir);
        use chiburu_analysis::machine::edits::Revision;
        let status = if command["records"].as_array().is_some_and(Vec::is_empty) {
            Ok(Revision::Changed(app.clone()))
        } else {
            chiburu_analysis::machine::edits::resume(&app, &command)
        };
        let status = match status {
            Ok(Revision::Changed(next)) => emit(next, command["sha256"].as_str().ok_or("missing digest")?.into(), output),
            Ok(Revision::Original { visits, program }) => {
                let proof = serde_json::json!({
                    "visits": visits, "program": program,
                    "inputs": chiburu_analysis::machine::edit_inputs::snapshot(),
                });
                outcome = format!("original {proof}");
                continue;
            }
            Err(error) => Err(error),
        };
        outcome = match status {
            Ok(()) => "ready".into(),
            Err(error) => format!("invalid {}", error.lines().next().unwrap_or("unknown")),
        };
    }
    Ok(())
}
fn application_manifest(
    app: chiburu_analysis::application::Application,
    auto: bool,
    input_hash: String,
    baseline_hash: String,
) -> Result<serde_json::Value, String> {
    let mut manifest = serde_json::json!({"schema":"native-application-v1","wasm_sha256":null,"wasm_bytes":null,"analysis_instruction_visits":app.plan.instruction_visits,"source_transfer_instructions":app.plan.source_transfer_instructions,"source_transfer_batches":app.plan.source_transfer_batches,"merged_literal_branches":app.plan.merged_branches,"merged_forward_regions":app.plan.merged_forward_regions,"handler_arrivals":app.plan.handler_arrivals,"merged_handler_arrivals":app.plan.merged_handler_arrivals,"implied_branches":app.plan.implied_branches,"merged_returns":app.plan.merged_returns,"joined_source_returns":app.plan.joined_source_returns,"join_probe_visits":app.plan.join_probe_visits,"inlined_getters":app.plan.inlined_getters,"control_nodes":app.plan.nodes.len(),"emitted_control_nodes":null,"expression_nodes":app.plan.expressions.borrow().nodes.len(),"live_expression_nodes":null,"literal_bytes":null,"host_imports":null,"static_regexp_patterns":null,"function_locals":null,"analysis_limits":app.plan.analysis_limits,"analysis_function_branches":app.plan.analysis_function_branches,"continuation_boundary_diagnostics":app.plan.continuation_boundary_diagnostics,"host_call_sites":app.plan.host_call_sites()});
    if let Some(name) = app.plan.string_export.as_ref() {
        manifest["string_export"] = name.clone().into();
    }
    if let Some(definitions) = app.regexp_definitions {
        manifest["regexp_definitions"] = definitions;
    }
    manifest["emission_optimization"] = serde_json::Value::Null;
    manifest["lower_presence"] = serde_json::Value::Null;
    manifest["control_layout"] = serde_json::Value::Null;
    if let Some(report) = &app.plan.pure_summaries {
        let mut report = report.clone();
        let program = report
            .as_object_mut()
            .and_then(|report| report.remove("initialized_program_sha256"));
        report["dependencies"] = serde_json::json!({
            "initialized_program_sha256": program, "baseline_sha256": baseline_hash,
        });
        manifest["pure_summaries"] = report;
    }
    if auto {
        manifest["execution_backend"] = "static-aot".into();
        manifest["prepared_sha256"] = input_hash.clone().into();
        manifest["request_replay"] = false.into();
        manifest["entry_fallback"] = false.into();
        manifest["request_execution_used"] = false.into();
        manifest["runtime_dynamic_imports"] = 0.into();
        manifest["dynamic_sites"] = serde_json::json!([]);
    }
    let request_fields = &app.plan.expressions.borrow().optional_request_fields;
    if !request_fields.is_empty() {
        manifest["optional_request_fields"] = serde_json::json!(request_fields);
    }
    if let Some(names) = &app.plan.expressions.borrow().request_field_names {
        let names = names
            .iter()
            .map(|name| std::str::from_utf8(name).expect("validated CGI field"))
            .collect::<Vec<_>>();
        manifest["request_field_names"] = serde_json::json!(names);
    }
    let arena = app.plan.expressions.borrow();
    if !arena.required_request_fields.is_empty() {
        let names = arena
            .required_request_fields
            .iter()
            .map(|name| std::str::from_utf8(name).expect("validated CGI field"))
            .collect::<Vec<_>>();
        manifest["required_request_fields"] = serde_json::json!(names);
    }
    if arena.request_fields_utf8 {
        manifest["request_fields_utf8"] = true.into();
    }
    drop(arena);
    manifest["input_sha256"] = input_hash.into();
    manifest["ordered_hash_iterations"] = app.plan.ordered_hash_iteration_report();
    if !app.plan.hash_promotion_guards.is_empty() {
        manifest["shared_hash_promotions"] = app.plan.hash_promotion_guards.len().into();
    }
    manifest["native_admission"] = app.plan.native_admission.clone().unwrap_or_default();
    manifest["native_recursive_functions"] = app.plan.native_function_report();
    manifest["native_body_reuse"] = app.plan.native_body_reuse.clone().unwrap_or_default();
    manifest["native_byte_arguments"] =
        serde_json::to_value(app.plan.native_byte_argument_report()).map_err(|error| error.to_string())?;
    manifest["baseline_sha256"] = baseline_hash.into();
    manifest["released_source_records"] = app.source_records.into();
    manifest["nested_shared_array_analysis"] = app.nested_shared_arrays.into();
    manifest["structured_control"] = serde_json::Value::Null;
    manifest["wit_outputs"] = serde_json::Value::Null;
    manifest["host_frames"] = serde_json::Value::Null;
    if let Some(details) = &app.plan.analysis_diagnostics {
        manifest["analysis_diagnostics"] = serde_json::to_value(details).map_err(|error| error.to_string())?;
    }
    Ok(manifest)
}

fn compile() -> Result<(), String> {
    use std::io::{self, Write};
    loop {
        run()?;
        let Some(request) = load_hints::take_request() else { return Ok(()) };
        println!("[chiburu.load] {request}");
        io::stdout().flush().map_err(|e| e.to_string())?;
        let mut response = String::new();
        io::stdin().read_line(&mut response).map_err(|e| e.to_string())?;
        match response.trim() {
            "resume" => (),
            "restart" => std::process::exit(4),
            _ => return Err("capture extension failed".into()),
        }
    }
}

// Nested loop and callback analyses keep their parent plans live. Debug
// builds reserve much larger stack frames than the optimized compiler.
// Use an explicit stack for the debug CLI instead of relying on the shell's
// main-thread limit. This does not change the generated Wasm stack.
#[cfg(debug_assertions)]
fn run_compiler() -> Result<(), String> {
    std::thread::Builder::new()
        .name("compiler".into())
        .stack_size(32 * 1024 * 1024)
        .spawn(compile)
        .map_err(|error| error.to_string())?
        .join()
        .unwrap_or_else(|error| std::panic::resume_unwind(error))
}

fn main() {
    #[cfg(debug_assertions)]
    let result = run_compiler();
    #[cfg(not(debug_assertions))]
    let result = compile();
    if let Err(e) = result {
        eprintln!("{e}");
        std::process::exit(2)
    }
}
