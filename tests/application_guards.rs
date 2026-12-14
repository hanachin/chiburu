//! Source mutations and independent semantic checks for the complete native path.
use chiburu_analysis::{application, expr::Expressions, wasm};
use serde_json::{json, Value};
fn inputs() -> (Value, Value) {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let s: Value = serde_json::from_slice(
        &std::fs::read(root.join("validation/fixtures/compiler/app-365.json")).unwrap(),
    )
    .unwrap();
    let b = serde_json::from_slice(
        &std::fs::read(root.join("compiler/ruby/build/native-core-baseline.json")).unwrap(),
    )
    .unwrap();
    (s["snapshot"].clone(), b)
}
#[test]
fn annotated_inputs_and_unrelated_methods_do_not_change_wasm() {
    let (mut s, b) = inputs();
    let a = wasm::emit(&application::analyze(s.clone(), b.clone()).unwrap())
        .unwrap()
        .wasm;
    s["expected_output"] = json!(["injected"]);
    s["request_profiles"] = json!([{"A":"a"}]);
    s["methods"]["Unused#future"] = json!(9999999);
    let c = wasm::emit(&application::analyze(s, b).unwrap())
        .unwrap()
        .wasm;
    assert_eq!(a, c);
}
#[test]
fn changed_used_intrinsic_is_rejected() {
    let (mut s, b) = inputs();
    let rid = s["core_methods"]["String#bytesize"].as_u64().unwrap();
    let r = s["ireps"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|r| r["id"] == rid)
        .unwrap();
    r["instructions"][0]["args"] = json!([1]);
    assert!(application::analyze(s, b).is_err());
}
#[test]
fn adapter_constant_rebinding_is_rejected() {
    let (mut s, b) = inputs();
    s["classes"]["Host::Rack"]["constants"]["Input"] =
        s["classes"]["Object"]["constants"]["String"].clone();
    assert!(application::analyze(s, b).is_err());
}
#[test]
fn root_wrapper_changes_are_rejected() {
    let (mut s, b) = inputs();
    let id = s["root_app_id"].clone();
    let o = s["objects"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|o| o["id"] == id)
        .unwrap();
    o["class"] = json!("Object");
    assert!(application::analyze(s, b).is_err());
}
fn string_program(mode: &str) -> (Value, Value) {
    let (mut s, b) = inputs();
    let mut ops = vec![("ENTER", vec![262144]), ("STRING", vec![3, 0])];
    match mode {
        "distinct" => ops.push(("STRING", vec![4, 0])),
        "alias" => ops.push(("MOVE", vec![4, 3])),
        "to_s" => {
            ops.push(("MOVE", vec![4, 3]));
            ops.push(("SEND0", vec![4, 2]));
        }
        "dup" => {
            ops.push(("MOVE", vec![4, 3]));
            ops.push(("SEND0", vec![4, 3]));
        }
        _ => unreachable!(),
    };
    ops.extend([
        ("MOVE", vec![5, 3]),
        ("SEND0", vec![5, 0]),
        ("LOADI16", vec![6, 200]),
        ("HASH", vec![7, 0]),
        ("MOVE", vec![8, 3]),
        ("SEND0", vec![8, 1]),
        ("SEND0", vec![8, 2]),
        ("STRING", vec![9, 1]),
        ("MOVE", vec![10, 4]),
        ("SEND0", vec![10, 1]),
        ("SEND0", vec![10, 2]),
        ("ARRAY", vec![8, 3]),
        ("ARRAY", vec![6, 3]),
        ("RETURN", vec![6]),
    ]);
    let r = s["ireps"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|r| r["id"] == 4)
        .unwrap();
    r["nregs"] = json!(12);
    r["nlocals"] = json!(3);
    r["ilen"] = json!(ops.len());
    r["instructions"] = Value::Array(
        ops.into_iter()
            .enumerate()
            .map(|(pc, (op, args))| json!({"pc":pc,"op":op,"args":args}))
            .collect(),
    );
    r["pool"] = json!([{"type":0,"bytes":"73616d65"},{"type":0,"bytes":"3a"}]);
    r["symbols"] = json!(["freeze", "frozen?", "to_s", "dup"]);
    (s, b)
}
fn text(e: &Expressions, v: &chiburu_analysis::value::Value) -> Vec<u8> {
    e.literal_bytes(v).unwrap()
}
#[test]
fn string_identity_survives_scalar_replacement() {
    for (mode, want) in [
        ("distinct", "true:false"),
        ("alias", "true:true"),
        ("to_s", "true:true"),
        ("dup", "true:false"),
    ] {
        let (s, b) = string_program(mode);
        let app = application::analyze(s, b).unwrap();
        let responses = app.responses.values().flatten().collect::<Vec<_>>();
        assert_eq!(responses.len(), 1);
        let e = app.plan.expressions.borrow();
        let application::ResponseBody::Chunks(chunks) = &responses[0].body else {
            panic!("expected source-known response chunks");
        };
        let got = chunks.iter().flat_map(|v| text(&e, v))
            .collect::<Vec<_>>();
        assert_eq!(got, want.as_bytes(), "{mode}");
        wasm::emit(&app).unwrap();
    }
}
fn clock_inputs() -> (Value, Value) {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let s: Value = serde_json::from_slice(
        &std::fs::read(root.join("validation/fixtures/compiler/clock-twice.json"))
            .unwrap(),
    )
    .unwrap();
    let (_, b) = inputs();
    (s["snapshot"].clone(), b)
}
#[test]
fn rack_boundary_and_input_source_changes_are_rejected() {
    for key in ["Host::Rack::Boundary#call", "Host::Rack::Input#read"] {
        let (mut s, b) = clock_inputs();
        let id = s["methods"][key].clone();
        let r = s["ireps"]
            .as_array_mut()
            .unwrap()
            .iter_mut()
            .find(|r| r["id"] == id)
            .unwrap();
        r["instructions"][0]["args"] = json!([1]);
        assert!(application::analyze(s, b).is_err(), "{key}");
    }
}
#[test]
fn rack_boundary_constant_rebinding_is_rejected() {
    let (mut s, b) = clock_inputs();
    s["classes"]["Host::Rack"]["constants"]["Input"] =
        s["classes"]["Object"]["constants"]["String"].clone();
    assert!(application::analyze(s, b).is_err());
}
#[test]
fn host_effects_are_distinct_and_all_exits_are_explicit() {
    let (s, b) = clock_inputs();
    let app = application::analyze(s, b).unwrap();
    let calls = app
        .plan
        .nodes
        .iter()
        .filter_map(|n| {
            if let chiburu_analysis::plan::Node::Host {
                call,
                success,
                error,
                range,
            } = n
            {
                assert_ne!(success, error);
                assert_ne!(success, range);
                Some(call)
            } else {
                None
            }
        })
        .collect::<Vec<_>>();
    assert_eq!(calls.len(), 2);
    assert_ne!(calls[0].event, calls[1].event);
    assert!(calls.iter().all(|c| c.name == "now"));
    let out = wasm::emit(&app).unwrap();
    let imports = wasmparser::Parser::new(0).parse_all(&out.wasm).filter_map(|payload| match payload.unwrap() {
        wasmparser::Payload::ImportSection(section) => Some(section.count()),
        _ => None,
    }).sum::<u32>();
    assert_eq!(imports, 1);
}

#[test]
fn placed_expressions_preserve_the_request_interface_without_a_text_artifact() {
    let (snapshot, baseline) = inputs();
    let app = application::analyze(snapshot, baseline).unwrap();
    let reference = wasm::emit(&app).unwrap();
    let symbols = wasm::Symbols::default();
    let lowered = wasm::lower(&app, None, &symbols).unwrap();
    drop(app);
    let placed = lowered.assemble(None).unwrap();
    assert_eq!(placed.wasm, reference.wasm);
    assert_eq!(placed.host_imports, reference.host_imports);
    assert_eq!(placed.live_expressions, reference.live_expressions);
    assert_eq!(placed.emission_optimization["backend"], "wast-ast");
    assert!(placed.emission_optimization["recorded_functions"].as_u64().unwrap() > 0);
    let locals = serde_json::to_value(&placed.function_locals).unwrap();
    assert!(locals["expression_placement"]["candidates"].as_u64().unwrap() > 0);
    wasmparser::Validator::new().validate_all(&placed.wasm).unwrap();
}
