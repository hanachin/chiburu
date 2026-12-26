//! Compile an admitted Rack entry with returning String and Array operations.
mod emit;
mod string_methods;

use crate::{admission::Contracts, flow::{Flow, Record}, opcode::Opcode::*, value::{unhex, Value}, world::World};
use serde_json::{json, Value as J};
use sha2::{Digest, Sha256};
use std::{collections::{BTreeMap, BTreeSet, HashSet}, rc::Rc};

pub const BINDING: &str = include_str!("returning_boundary/app.mjs");
const LIMIT: usize = 1 << 20;
const ADAPTERS: &[&str] = &[
    "Host", "Host::Rack", "Host::Rack::Application", "Host::Rack::ApplicationCodec",
    "Host::Rack::Input", "Host::Rack::Errors", "Host::Stdio", "SingletonClass:Host::Stdio",
];

pub struct Output {
    pub release_plan: crate::wasm_compact::ReleasePlan,
    pub wasm: Vec<u8>,
    pub proof: J,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum VmPolicy {
    RuntimeDispatch,
    Experiments,
}

impl VmPolicy {
    pub fn configured() -> Self {
        if std::env::var_os("CHIBURU_VM_EXPERIMENTS").as_deref() == Some("1".as_ref()) {
            Self::Experiments
        } else {
            Self::RuntimeDispatch
        }
    }
}

pub enum BoundaryFailure {
    Refusal(String),
    EntryVmRequired,
}

impl From<String> for BoundaryFailure {
    fn from(reason: String) -> Self {
        Self::Refusal(reason)
    }
}

impl From<&str> for BoundaryFailure {
    fn from(reason: &str) -> Self {
        Self::Refusal(reason.into())
    }
}

impl std::fmt::Display for BoundaryFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Refusal(reason) => f.write_str(reason),
            Self::EntryVmRequired => f.write_str(
                "returning open String dispatch needs a verified effect on captured class bindings",
            ),
        }
    }
}

pub fn compile(snapshot: J, baseline: J, prepared_sha256: &str) -> Result<Output, String> {
    compile_boundary(snapshot, baseline, prepared_sha256, true, false)
}

pub fn compile_selected(snapshot: J, baseline: J, prepared_sha256: &str) -> Result<Output, String> {
    compile_boundary(snapshot, baseline, prepared_sha256, false, false)
}

pub fn compile_boundary(
    snapshot: J, baseline: J, prepared_sha256: &str, require_binary: bool, release_global_markers: bool,
) -> Result<Output, String> {
    select_boundary(snapshot, baseline, prepared_sha256, require_binary, release_global_markers, VmPolicy::Experiments)
        .map_err(|error| error.to_string())
}

pub fn select_boundary(
    snapshot: J, baseline: J, prepared_sha256: &str, require_binary: bool, release_global_markers: bool,
    policy: VmPolicy,
) -> Result<Output, BoundaryFailure> {
    let entry = crate::application::prepare_entry(snapshot, baseline, None).map_err(|e| format!("{e:?}"))?;
    select_admitted(entry, prepared_sha256, require_binary, release_global_markers, policy)
}

pub fn select_admitted(
    entry: crate::application::Admitted, prepared_sha256: &str, require_binary: bool,
    release_global_markers: bool, policy: VmPolicy,
) -> Result<Output, BoundaryFailure> {
    let crate::application::Admitted { mut world, reference, mut contracts, receiver, rack_binary: binary } = entry;
    if ["request_field_names", "required_request_fields", "request_fields_utf8"].iter().any(|key| world.snapshot.get(key).is_some()) {
        return Err("the request field contract requires the static AOT request entry".into());
    }
    let (app, app_key, app_value) = match receiver {
        Value::Saved(id) => (Atom::Saved(id), "app_object", json!(id)),
        Value::Class(name) => (Atom::Class(name.clone()), "app_class", json!(name)),
        _ => return Err("returning app is not a fixed instance or class".into()),
    };
    if !binary && require_binary {
        return Err("returning binary Rack boundary required".into());
    }
    let mut boundary_contracts = admit_boundary(&mut world, &reference, binary)?;
    let provider_ruby_bodies = world.records.len();
    let mut analyzer = Analyzer::new(world, false);
    let response = analyzer.send(app.clone(), "call", &[Atom::Env])?;
    let (prefix, parts) = analyzer.response(response)?;
    let mut dynamic_sites = analyzer.check_uses(&parts)?;
    let mut array_sites = BTreeMap::new();
    let mut array_origins = BTreeMap::new();
    collect_arrays(&analyzer.steps, 0, 0, &mut array_sites, &mut array_origins);
    let mut rescued = None;
    if let Some(guard) = analyzer.guard {
        // Analyze the two continuations of the same call without executing a request.
        // The emitter emits their common prefix once and selects a tail from the VM status.
        let mut handler = Analyzer::new(analyzer.world.clone(), true);
        let result = handler.send(app, "call", &[Atom::Env])?;
        let (prefix, parts) = handler.response(result)?;
        let handler_sites = handler.check_uses(&parts)?;
        let class = handler.caught_class.as_deref().ok_or("returning handler did not test exception class")?;
        if handler.raised.is_some() || handler.guard != Some(guard) ||
            analyzer.steps.get(..=guard) != handler.steps.get(..=guard) {
            return Err("returning rescue continuation diverges before its VM call".into());
        }
        same_ancestry(&handler.world, &reference, class)?;
        same_ancestry(&handler.world, &reference, "Exception")?;
        contracts.intrinsic(&mut handler.world, "Module", "===", false)?;
        let classes: Vec<_> = handler.world.classes.keys().filter(|name| !name.starts_with("SingletonClass:")).cloned().collect();
        for name in classes {
            if handler.world.ancestors(&name)?.iter().any(|ancestor| ancestor == class) {
                contracts.intrinsic(&mut handler.world, &name, "message", false)?;
            }
        }
        analyzer.fields.extend(handler.fields);
        analyzer.scoped_constants |= handler.scoped_constants;
        analyzer.used.extend(handler.used);
        analyzer.calls.extend(handler.calls.into_iter().filter(|call| !analyzer.calls.contains(call)).collect::<Vec<_>>());
        let site_offset = analyzer.steps.len();
        let first = guard + 1;
        dynamic_sites.extend(handler_sites.into_iter().filter(|site| *site >= first).map(|site| site_offset + site));
        collect_arrays(&handler.steps, first, site_offset, &mut array_sites, &mut array_origins);
        rescued = Some(emit::RescueArm { guard, class: class.to_owned(), steps: handler.steps, prefix, parts });
    }
    let extra_steps = rescued.iter().flat_map(|arm| arm.steps[arm.guard+1..].iter());
    let all_steps = || analyzer.steps.iter().chain(extra_steps.clone());
    let string_import = all_steps().any(|step| matches!(step, Step::Send(..)));
    let request_dependent_dispatch = string_import && request_selected_dispatches(&analyzer.steps)
        && rescued.as_ref().is_none_or(|arm| request_selected_dispatches(&arm.steps));
    if policy == VmPolicy::RuntimeDispatch && (string_import || !array_sites.is_empty()) && !request_dependent_dispatch {
        return Err("VM operations require a request-dependent method selector".into());
    }
    if string_import {
        if analyzer.scoped_constants {
            return Err(BoundaryFailure::EntryVmRequired);
        }
        admit_open_dispatch(&mut analyzer.world, &reference, &mut contracts, &mut boundary_contracts)?;
    }
    let aot_string_methods = if binary && string_import {
        string_methods::select(&mut analyzer.world, &mut contracts)
    } else {
        Vec::new()
    };
    let dependencies = operation_dependencies(
        all_steps(),
        analyzer.calls.iter().any(|call| call.get("closure_object").is_some()),
    );
    for &(owner, selector) in &dependencies {
        if (owner, selector) == ("SingletonClass:Host::Stdio", "write") {
            crate::admission::validate_singleton(&analyzer.world, owner)?;
            if visibility(&analyzer.world, "SingletonClass:Host::Stdio#write") != "public" {
                return Err("returning Host::Stdio.write visibility changed".into());
            }
            contracts.source_method(&mut analyzer.world, owner, selector)?;
        } else {
            let implicit = matches!(selector, "__wit_write" | "raise");
            contracts.intrinsic(&mut analyzer.world, owner, selector, implicit)?;
        }
    }
    let saved_writes_for = |steps: &[Step], first: usize| steps[first..].iter().filter(|step| matches!(step,
        Step::ArrayCall { array, .. } if matches!(steps[*array], Step::ArrayOpen(_)))).count();
    let saved_writes = saved_writes_for(&analyzer.steps, 0)
        + rescued.as_ref().map_or(0, |arm| saved_writes_for(&arm.steps, arm.guard + 1));
    let (wasm, release_plan) = emit::lower(&analyzer.fields, &analyzer.steps, &prefix, &parts, binary, release_global_markers,
        rescued.as_ref(), &aot_string_methods)?;

    let runtime_dynamic_imports = usize::from(string_import) + usize::from(!array_sites.is_empty());
    let backend = if runtime_dynamic_imports == 0 { "static-aot" } else { "aot-with-vm" };
    let mut proof = json!({
            "schema": "returning-operation-aot-v1", "execution_backend": backend,
            "returning_encoding_abi": 1, "rack_binary": binary, "boundary_contracts": boundary_contracts,
            "prepared_sha256": prepared_sha256, "interpreted_ireps": analyzer.used,
            "direct_calls": analyzer.calls, "dynamic_sites": dynamic_sites, "array_sites": array_sites, "array_origins": array_origins,
            "host_calls": all_steps().filter(|step| matches!(step, Step::Write(_))).count(),
            "runtime_dynamic_imports": runtime_dynamic_imports, "provider_ruby_bodies": provider_ruby_bodies,
            "request_dependent_dispatch": request_dependent_dispatch,
            "runtime_ruby_frames": 0, "runtime_ruby_bodies": 0, "runtime_vm_metadata_bytes": 0,
            "saved_state_writes": saved_writes, "request_replay": false, "entry_fallback": false,
            "request_execution_used": false, "request_profiles_used": false,
            "request_observations_used": false, "reference_outputs_used": false,
        });
    proof["core_admission"] = json!({
        "operation_dependencies": dependencies.iter().map(|(owner, selector)| format!("{owner}#{selector}")).collect::<Vec<_>>(),
        "open_string_dispatch": string_import,
    });
    proof[app_key] = app_value;
    if !aot_string_methods.is_empty() {
        proof["aot_string_methods"] = json!(aot_string_methods);
        proof["aot_string_method_abi"] = json!(2);
    }
    if let Some(arm) = rescued {
        proof["rescue_site"] = json!({"site": arm.guard, "class": arm.class});
    }
    Ok(Output { wasm, proof, release_plan })
}

fn collect_arrays(steps: &[Step], first: usize, offset: usize, sites: &mut BTreeMap<usize, String>,
                  origins: &mut BTreeMap<usize, u64>) {
    for (id, step) in steps.iter().enumerate().skip(first) {
        match step {
            Step::ArrayCall { name, .. } => { sites.insert(offset + id, name.clone()); }
            Step::ArrayOpen(origin) => {
                sites.insert(offset + id, "open".into());
                origins.insert(offset + id, *origin);
            }
            _ => {}
        }
    }
}

fn pin(document: &str, source: &[u8]) -> Result<J, String> {
    let contract: J = serde_json::from_str(document).map_err(|e| e.to_string())?;
    if contract["sha256"] != format!("{:x}", Sha256::digest(source)) {
        return Err("returning boundary source changed".into());
    }
    Ok(contract)
}

fn relation(world: &World, value: &J) -> Result<J, String> {
    match value {
        J::Null => Ok(J::Null),
        J::Array(rows) => rows.iter().map(|v| relation(world, v)).collect(),
        J::String(name) if world.classes.contains_key(name) => Ok(value.clone()),
        _ => world.names.get(&value.as_u64().ok_or("ancestor ID")?)
            .map(|name| json!(name)).ok_or("unknown ancestor".into()),
    }
}

fn same_ancestry(world: &World, baseline: &World, owner: &str) -> Result<(), String> {
    let current = world.classes.get(owner).ok_or("missing class")?;
    let original = baseline.classes.get(owner).ok_or("missing reference class")?;
    for key in ["super", "includes", "prepends"] {
        if relation(world, &current[key])? != relation(baseline, &original[key])? {
            return Err(format!("returning ancestry changed: {owner}"));
        }
    }
    for key in ["undefined_methods", "removed_native_methods"] {
        if current[key].as_array().into_iter().flatten().any(|v| !original[key].as_array().is_some_and(|a| a.contains(v))) {
            return Err(format!("returning method removal: {owner}"));
        }
    }
    Ok(())
}

fn const_identity(world: &World, value: &J) -> Result<J, String> {
    if value.get("ref").is_none() {
        return Ok(value.clone());
    }
    match world.decode(value)? {
        Value::Class(name) => Ok(json!(["class", name])),
        _ => Err("unsupported returning adapter constant".into()),
    }
}

fn visibility<'a>(world: &'a World, key: &str) -> &'a str {
    world.snapshot["method_visibility"][key].as_str().unwrap_or("public")
}

fn admit_boundary(world: &mut World, baseline: &World, binary: bool) -> Result<Vec<J>, String> {
    let rack = pin(include_str!("contracts/rack_boundary.json"), include_bytes!("contracts/rack_boundary.rb"))?;
    let mut facts = vec![];
    if binary {
        facts.push(json!({"extension": rack["schema"], "source": rack["source"], "sha256": rack["sha256"]}));
    }
    if !world.snapshot["methods"]["Host::Rack::Errors#close"].is_null()
        && baseline.snapshot["methods"]["Host::Rack::Errors#close"].is_null()
    {
        facts.push(json!({"owner": "Host::Rack::Errors", "selector": "close", "extension": "zero-argument nil/no effects"}));
    }
    for &owner in ADAPTERS {
        same_ancestry(world, baseline, owner)?;
        if matches!(owner, "Host::Stdio" | "SingletonClass:Host::Stdio") {
            continue;
        }
        let original = &baseline.classes[owner]["constants"];
        let current = &world.classes[owner]["constants"];
        let count = |value: &J| value.as_object().map_or(0, |v| v.len());
        if count(current) != count(original) + usize::from(binary && owner == "Host::Rack") {
            return Err(format!("returning adapter constant set changed: {owner}"));
        }
        for (name, expected) in original.as_object().into_iter().flatten() {
            if current.get(name).is_none()
                || const_identity(world, &current[name])? != const_identity(baseline, expected)? {
                return Err(format!("returning adapter constant rebound: {owner}::{name}"));
            }
        }
    }
    for (owner, name, expected) in [
        ("Host", "Stdio", "Host::Stdio"),
        ("Object", "Array", "Array"), ("Object", "Hash", "Hash"), ("Object", "String", "String"),
        ("Object", "Integer", "Integer"), ("Object", "ArgumentError", "ArgumentError"),
        ("Object", "TypeError", "TypeError"), ("Object", "RangeError", "RangeError"), ("Object", "Host", "Host"),
    ] {
        let binding = world.constant(owner, name, false)?.ok_or("returning constant missing")?;
        if world.decode(&binding)? != Value::Class(expected.into()) {
            return Err(format!("returning constant rebound: {owner}::{name}"));
        }
    }

    if binary {
        let binding = world.constant("Host::Rack", "Boundary", false)?.ok_or("returning constant missing")?;
        if world.decode(&binding)? != Value::Class("Host::Rack::Boundary".into()) {
            return Err("returning constant rebound: Host::Rack::Boundary".into());
        }
    }
    Ok(facts)
}

// The String provider can select methods from request data. Until the
// candidate effects are established, keep its original sealed core contract.
fn admit_open_dispatch(
    world: &mut World, baseline: &World, contracts: &mut Contracts, facts: &mut Vec<J>,
) -> Result<(), String> {
    let encoding = pin(include_str!("contracts/encoding_profile.json"), include_bytes!("../compiler/ruby/host/core-profile.rb"))?;
    let mut owners: HashSet<String> = ["Class", "Module", "Enumerator", "NilClass", "TrueClass", "FalseClass",
        "Object", "Kernel", "Array", "Hash", "String", "Integer", "Enumerable", "Comparable"]
        .into_iter().map(str::to_owned).collect();
    let core = world.snapshot["core_methods"].as_object().ok_or("core methods missing")?;
    let original_core = baseline.snapshot["core_methods"].as_object().ok_or("reference core methods missing")?;
    // Installing a Ruby profile body removes the corresponding core entry.
    // Require an exact method body and dispatch check below for each replacement.
    let profile = encoding["methods"].as_object().ok_or("encoding profile methods")?;
    let missing: Vec<_> = original_core.keys().filter(|key| {
        !core.contains_key(*key) && !(profile.contains_key(*key) && world.snapshot["methods"][*key].is_u64())
    }).collect();
    // File.join and the pattern helper postdate the baseline. Permit only
    // the complete source families and verify each pinned body below.
    let file_join = ["SingletonClass:File#join", "SingletonClass:File#__join_paths", "SingletonClass:File#__join_path_end"];
    let joins = file_join.iter().all(|key| core.contains_key(*key));
    let added: Vec<_> = core.keys().filter(|key| {
        !original_core.contains_key(*key) && key.as_str() != "SingletonClass:Hash#__pattern_values"
            && !(joins && file_join.contains(&key.as_str()))
    }).collect();
    if !missing.is_empty() || !added.is_empty() {
        return Err(format!("returning core method set changed (missing {missing:?}, added {added:?})"));
    }
    let variants = World::new(serde_json::from_str(include_str!("contracts/returning_core_variants.json"))
        .map_err(|e| format!("invalid returning core contract: {e}"))?)?;
    let mut variant_contracts = Contracts::new(variants.clone());
    let sources = World::new(serde_json::from_str(include_str!("contracts/core_source_variants.json"))
        .map_err(|e| format!("invalid core source contract: {e}"))?)?;
    let mut source_contracts = Contracts::new(sources.clone());
    for (key, id) in core {
        let (owner, _) = key.split_once('#').ok_or("core method key")?;
        owners.insert(owner.into());
        let current = id.as_u64().ok_or("core method ID")?;
        if !original_core.contains_key(key) {
            let expected = sources.snapshot["core_methods"][key].as_u64().ok_or("missing pinned core addition")?;
            if visibility(world, key) != "public" || world.snapshot["methods"].get(key).is_some() {
                return Err(format!("returning core addition rebound: {key}"));
            }
            source_contracts.body(world, current, expected)
                .map_err(|e| format!("returning core addition changed: {key}: {e}"))?;
            facts.push(json!({"extension": "returning core body variant", "method": key}));
            continue;
        }
        let original = original_core[key].as_u64().ok_or("reference core method name")?;
        if let Err(error) = contracts.body(world, current, original) {
            // Source builds can use the original, unlinked helper bodies.
            // Compare the complete pinned child/fixed-call graph in either case.
            let source = match key.as_str() {
                "String#__string_set" | "String#__string_sets" | "String#__string_translate" => {
                    let name = format!("__core_ruby_{}", key.trim_start_matches("String#__"));
                    let fixed = &world.snapshot["core_fixed_definitions"][&name];
                    let reference = &sources.snapshot["core_fixed_definitions"][&name];
                    if fixed["id"] == current && fixed["name"] == name && fixed["owner"] == "String"
                        && reference["name"] == name && reference["owner"] == "String"
                    { reference["id"].as_u64() } else { None }
                }
                _ => sources.snapshot["core_methods"][key].as_u64(),
            };
            if !source.is_some_and(|id| source_contracts.body(world, current, id).is_ok()) {
                let variant = variants.snapshot["core_methods"][key].as_u64().ok_or(error)?;
                variant_contracts.body(world, current, variant).map_err(|e| format!("{key}: {e}"))?;
            }
            facts.push(json!({"extension": "returning core body variant", "method": key}));
        }
    }
    owners.extend(owners.iter().filter(|name| !name.starts_with("SingletonClass:"))
        .map(|name| format!("SingletonClass:{name}")).collect::<Vec<_>>());
    for owner in owners.iter().filter(|name| world.classes.contains_key(*name)) {
        // The baseline predates Encoding.name_list and Hash.__pattern_values.
        // Check both directions of the attachment, parent and mixins.
        let attachment = match owner.as_str() {
            "SingletonClass:Encoding" => Some("Encoding"),
            "SingletonClass:Hash" if core.contains_key("SingletonClass:Hash#__pattern_values") => Some("Hash"),
            _ => None,
        };
        if let Some(attached) = attachment.filter(|_| !baseline.classes.contains_key(owner)) {
            let class = &world.classes[owner];
            if class["singleton_of"] != attached || world.classes[attached]["singleton_class"] != *owner
                || relation(world, &class["super"])? != "SingletonClass:Object"
                || ["includes", "prepends", "undefined_methods", "removed_native_methods"].iter()
                    .any(|key| !class[*key].is_null())
            {
                return Err(format!("returning singleton ancestry changed: {owner}"));
            }
        } else {
            same_ancestry(world, baseline, owner)?;
        }
    }
    // Runtime selectors can reach aliases and closures through these owners.
    let mut protected = owners.clone();
    for owner in owners.iter().map(String::as_str).chain(ADAPTERS.iter().copied())
        .chain(["Host::Rack::Boundary", "Proc"])
        .filter(|&owner| world.classes.contains_key(owner))
    {
        protected.extend(world.ancestors(owner)?);
    }
    for (table, label) in [("method_closures", "closure"), ("method_native_aliases", "native alias")] {
        let rows = &world.snapshot[table];
        if !rows.is_null() {
            for key in rows.as_object().ok_or("invalid returning dispatch metadata")?.keys() {
                let (owner, _) = key.split_once('#').ok_or("invalid returning dispatch key")?;
                if protected.contains(owner) {
                    return Err(format!("returning protected method {label}: {key}"));
                }
            }
        }
    }
    for (key, actual) in world.snapshot["methods"].as_object().ok_or("method table")? {
        let (owner, _) = key.split_once('#').ok_or("method key")?;
        if !owners.contains(owner) || core.get(key) == Some(actual) {
            continue;
        }
        if !profile.contains_key(key) || visibility(world, key) != "public" {
            return Err(format!("returning core result class changed: {key}"));
        }
        let record = world.records.get(&actual.as_u64().ok_or("profile ID")?).ok_or("profile record missing")?;
        if !record["children"].as_array().is_some_and(Vec::is_empty)
            || !encoding["methods"][key].as_object().is_some_and(|fields| fields.iter().all(|(k,v)| record[k] == *v)) {
            return Err("returning encoding profile changed".into());
        }
        facts.push(json!({"extension": "encoding profile", "source": encoding["source"], "sha256": encoding["sha256"]}));
    }
    for table in [&*world, baseline] {
        for key in table.snapshot["method_visibility"].as_object().into_iter().flatten().map(|(key, _)| key) {
            if !profile.contains_key(key) && key.split_once('#').is_some_and(|(name, _)| owners.contains(name))
                && visibility(world, key) != visibility(baseline, key) {
                return Err(format!("returning core visibility changed: {key}"));
            }
        }
    }
    for key in profile.keys() {
        let Some(id) = world.snapshot["methods"][key].as_u64() else { continue };
        if world.snapshot["core_methods"][key] == id { continue; }
        let (owner, name) = key.split_once('#').ok_or("encoding method key")?;
        let (rid, closure, entry) = world.lookup(owner, name, false, false, true, None)?
            .ok_or("missing encoding profile dispatch")?;
        if !closure.is_null() || entry != *key || rid != id {
            return Err("returning encoding profile dispatch changed".into());
        }
    }
    Ok(())
}

fn operation_dependencies<'a>(
    steps: impl Iterator<Item = &'a Step>, saved_proc: bool,
) -> BTreeSet<(&'a str, &'a str)> {
    // The emitted adapter decodes the Rack fields and assembles the Rack
    // response directly. The source-pinned adapter reads hashes and appends
    // headers and body chunks, including String#+ coercion of each chunk.
    let mut dependencies = BTreeSet::from([
        ("Array", "<<"), ("Array", "close"), ("Class", "new"), ("Hash", "[]"),
        ("Hash", "default"), ("Hash", "delete"), ("Object", "raise"), ("String", "__to_str"),
    ]);
    if saved_proc { dependencies.insert(("Proc", "call")); }
    for step in steps {
        match step {
            Step::ArraySize(_, selector) | Step::ArrayCall { name: selector, .. } => {
                dependencies.insert(("Array", selector.as_str()));
            }
            Step::ArrayAt(..) => { dependencies.insert(("Array", "[]")); }
            Step::ScalarText(_) => { dependencies.extend([("Integer", "to_s"), ("NilClass", "to_s")]); }
            Step::ByteSize(_) => { dependencies.insert(("String", "bytesize")); }
            Step::Concat(..) => { dependencies.insert(("String", "+")); }
            Step::Write(_) => {
                dependencies.extend([
                    ("SingletonClass:Host::Stdio", "write"),
                    ("SingletonClass:Host::Stdio", "__wit_write"),
                ]);
            }
            Step::Send(..) => { dependencies.extend([("String", "public_send"), ("String", "upcase")]); }
            Step::ArrayNew(_) | Step::ArrayOpen(_) => {}
        }
    }
    dependencies
}

#[derive(Clone, PartialEq)]
enum Text {
    Literal(Rc<[u8]>),
    Field(Rc<[u8]>),
    Step(usize),
}
#[derive(Clone)]
enum Atom {
    Nil,
    Boolean,
    RescueMatch,
    Raised(usize),
    Integer(i64),
    Saved(u64),
    SavedArray(u64),
    Class(Rc<str>),
    Env,
    Text(Text),
    Array(usize, Rc<[Atom]>),
    Scalar(usize),
    Hash(Rc<[(Rc<[u8]>, Atom)]>),
}

struct FixedCall {
    rid: u64,
    owner: String,
    closure: Option<u64>,
}
impl Atom {
    fn bytes(&self) -> Result<Text, String> {
        match self {
            Self::Text(value) => Ok(value.clone()),
            _ => Err("returning String required".into()),
        }
    }

    fn literal(&self) -> Result<Rc<[u8]>, String> {
        match self {
            Self::Text(Text::Literal(value)) => Ok(value.clone()),
            _ => Err("returning static String required".into()),
        }
    }
}
#[derive(PartialEq)]
enum ScalarArg {
    Literal(i64),
    Step(usize),
}
#[derive(PartialEq)]
enum Step {
    ArrayNew(Vec<i64>),
    ArrayOpen(u64),
    ArrayCall { array: usize, name: String, arg: ScalarArg },
    ArraySize(usize, String),
    ArrayAt(usize, i64),
    ScalarText(usize),
    ByteSize(Text),
    Concat(Text, Text),
    Write(Text),
    Send(Text, Text),
}
impl Step {
    fn operands(&self) -> impl Iterator<Item = &Text> {
        match self {
            Self::Concat(left, right) | Self::Send(left, right) => [Some(left), Some(right)],
            Self::Write(value) | Self::ByteSize(value) => [Some(value), None],
            _ => [None, None],
        }.into_iter().flatten()
    }
}

/// Establish that every String VM call selects its method from request data.
/// Steps are in execution order, so references point to already computed facts.
fn request_selected_dispatches(steps: &[Step]) -> bool {
    let mut depends_on_request = Vec::with_capacity(steps.len());
    for step in steps {
        let from_request = |value: &Text| match value {
            Text::Field(_) => true,
            Text::Literal(_) => false,
            Text::Step(id) => depends_on_request[*id],
        };
        let dependent = match step {
            Step::Send(_, selector) if !from_request(selector) => return false,
            Step::Send(..) => true,
            Step::Concat(left, right) => from_request(left) || from_request(right),
            Step::ByteSize(value) => from_request(value),
            Step::ScalarText(id) => depends_on_request[*id],
            _ => false,
        };
        depends_on_request.push(dependent);
    }
    true
}

struct Analyzer {
    world: World,
    arrays: BTreeMap<usize, usize>,
    saved_arrays: BTreeMap<u64, usize>,
    next_array: usize,
    steps: Vec<Step>,
    fields: BTreeSet<Rc<[u8]>>,
    active: Vec<u64>,
    used: BTreeSet<u64>,
    calls: Vec<J>,
    visits: usize,
    protected: Vec<bool>,
    guard: Option<usize>,
    raised: Option<usize>,
    rescued_path: bool,
    caught_class: Option<String>,
    scoped_constants: bool,
}
impl Analyzer {
    fn new(world: World, rescued_path: bool) -> Self {
        Self {
            world, steps: vec![], fields: BTreeSet::new(), active: vec![],
            arrays: BTreeMap::new(), saved_arrays: BTreeMap::new(), next_array: 0,
            used: BTreeSet::new(), calls: vec![], visits: 0, protected: vec![],
            guard: None, raised: None, rescued_path, caught_class: None, scoped_constants: false,
        }
    }

    fn saved(&self, value: &J) -> Result<Atom, String> {
        if value.is_null() { return Ok(Atom::Nil); }
        if value.is_boolean() { return Ok(Atom::Boolean); }
        if let Some(n) = value.as_i64() { return Ok(Atom::Integer(n)); }
        let (id, object) = self.world.saved_reference(value)?;
        if object["kind"] == "ClassRef" {
            let name = object["name"].as_str().filter(|name| self.world.classes.contains_key(*name))
                .ok_or("returning captured class")?;
            return Ok(Atom::Class(name.into()));
        }
        if object["kind"] == "Array" {
            if object.get("class").is_some_and(|class| class != "Array") || !object["singleton_class"].is_null()
                || !object["elements"].as_array().is_some_and(|items| items.iter().all(|n|
                    n.is_null() || n.as_i64().is_some_and(|n| Self::integer_tag(n).is_ok()))) {
                return Err("returning saved Array needs ordinary integer elements".into());
            }
            return Ok(Atom::SavedArray(id));
        }
        if object["kind"] != "String" {
            return Ok(Atom::Saved(id));
        }
        if object.get("class").is_some_and(|class| class != "String")
            || !object["singleton_class"].is_null()
            || object.get("string_mode").is_some_and(|mode| mode != "utf8") {
            return Err("returning saved String encoding or class changed".into());
        }
        Ok(Atom::Text(Text::Literal(unhex(object["bytes"].as_str().ok_or("saved String bytes")?)?.into())))
    }

    fn constant(&mut self, owner: &str, name: &str, expected: &str) -> Result<Atom, String> {
        let raw = self.world.constant(owner, name, owner != "Object")?.ok_or("returning class constant")?;
        if self.world.decode(&raw)? != Value::Class(expected.into()) {
            return Err("returning class constant changed".into());
        }
        Ok(Atom::Class(expected.into()))
    }

    fn scoped_class(&mut self, rid: u64, name: &str, qualified: Option<&str>) -> Result<Atom, String> {
        let Value::Class(class) = self.world.resolve_constant(rid, name, qualified)? else {
            return Err(format!("returning scoped constant must be a class or module: {name}"));
        };
        self.scoped_constants = true;
        Ok(Atom::Class(class))
    }

    fn array(&mut self, items: &[Atom]) -> Atom {
        let id = self.next_array;
        self.next_array += 1;
        Atom::Array(id, items.into())
    }

    fn integer_tag(n: i64) -> Result<i64, String> {
        if !(-(1_i64 << 60)..(1_i64 << 60)).contains(&n) {
            return Err("returning Array integer outside VM Fixnum range".into());
        }
        Ok((n << 3) | 1)
    }

    fn array_call(&mut self, receiver: &Atom, name: &str, args: &[Atom]) -> Result<Atom, String> {
        if self.protected.iter().any(|covered| *covered) {
            return Err("returning Array operation inside rescue protection".into());
        }
        let array = match receiver {
            Atom::SavedArray(id) => *self.saved_arrays.entry(*id).or_insert_with(|| {
                let step = self.steps.len();
                self.steps.push(Step::ArrayOpen(*id));
                step
            }),
            Atom::Array(id, items) => {
                if let Some(&step) = self.arrays.get(id) { step } else {
                    let values = items.iter().map(|v| match v {
                        Atom::Nil => Ok(0),
                        Atom::Integer(n) => Self::integer_tag(*n),
                        _ => Err("returning mutable Array needs Integer or nil elements".into()),
                    }).collect::<Result<_, _>>()?;
                    let step = self.steps.len();
                    self.steps.push(Step::ArrayNew(values));
                    self.arrays.insert(*id, step);
                    step
                }
            }
            _ => unreachable!(),
        };
        let id = self.steps.len();
        let (step, result) = match (name, args) {
            ("length" | "size", []) => (Step::ArraySize(array, name.into()), Atom::Scalar(id)),
            ("[]", [Atom::Integer(index)]) => (Step::ArrayAt(array, *index), Atom::Scalar(id)),
            ("push" | "<<", [value]) => {
                let arg = match value {
                    Atom::Scalar(id) => ScalarArg::Step(*id),
                    Atom::Integer(n) => ScalarArg::Literal(Self::integer_tag(*n)?),
                    Atom::Nil => ScalarArg::Literal(0),
                    _ => return Err("returning Array append needs Integer or nil".into()),
                };
                (Step::ArrayCall { array, name: name.into(), arg }, receiver.clone())
            }
            ("clear", []) => (Step::ArrayCall { array, name: name.into(), arg: ScalarArg::Literal(0) }, receiver.clone()),
            ("pop" | "shift", []) => (Step::ArrayCall { array, name: name.into(), arg: ScalarArg::Literal(0) }, Atom::Scalar(id)),
            _ => return Err(format!("unsupported returning Array call: {name}")),
        };
        self.steps.push(step);
        Ok(result)
    }

    fn fixed_dispatch(&mut self, owner: &str, name: &str) -> Result<FixedCall, String> {
        let (rid, closure, entry) = self.world.lookup(owner, name, false, false, false, None)?
            .ok_or("returning fixed dispatch missing")?;
        let (defining_owner, _) = entry.split_once('#').ok_or("returning method owner")?;
        for ancestor in self.world.ancestors(owner)? {
            let key = format!("{ancestor}#{name}");
            if !self.world.snapshot["method_closures"][&key].is_null()
                && self.world.snapshot["methods"][&key].as_u64().is_none()
            {
                return Err(format!("returning method closure without body: {key}"));
            }
            if ["includes", "prepends"].iter().any(|key| {
                self.world.classes[&ancestor][key].as_array().is_some_and(|row| !row.is_empty())
            }) {
                return Err("returning receiver mixins".into());
            }
            if ancestor == defining_owner { break; }
        }
        let closure = if closure.is_null() {
            None
        } else {
            let (id, body) = self.world.closure(&closure, rid)?;
            if body["strict"] != true || body["orphan"] == true {
                return Err(format!("returning method requires an ordinary saved closure: {entry}"));
            }
            Some(id)
        };
        Ok(FixedCall { rid, owner: defining_owner.to_owned(), closure })
    }

    fn send(&mut self, receiver: Atom, name: &str, args: &[Atom]) -> Result<Atom, String> {
        if self.steps.len() >= 4094 { return Err("returning operation limit".into()); }
        let step = match (&receiver, name, args) {
            (Atom::Array(..) | Atom::SavedArray(_), _, _) => return self.array_call(&receiver, name, args),
            (Atom::Scalar(id), "to_s", []) => Step::ScalarText(*id),
            (Atom::Raised(id), "message", []) => return Ok(Atom::Text(Text::Step(*id))),
            (Atom::Saved(id), "call", _) if self.world.objects[id]["kind"] == "Closure" => {
                let closure = &self.world.objects[id];
                if closure["strict"] != true || !closure["singleton_class"].is_null()
                    || closure.get("class").is_some_and(|c| c != "Proc") {
                    return Err("returning Proc needs an ordinary saved lambda".into());
                }
                let rid = closure["irep"].as_u64().ok_or("returning Proc body")?;
                let saved_self = self.saved(&closure["self"])?;
                self.calls.push(json!({"closure_object": id, "irep": rid, "selector": "call"}));
                return self.execute(rid, saved_self, args, Some(*id));
            }
            (Atom::Saved(id), _, _) => {
                let object = &self.world.objects[id];
                let class = object["class"].as_str().ok_or("returning instance class missing")?.to_owned();
                if object["kind"] != "Instance" || !object["singleton_class"].is_null() {
                    return Err("returning receiver is not a fixed instance".into());
                }
                let FixedCall { rid, owner, closure } = self.fixed_dispatch(&class, name)?;
                let mut call = json!({"receiver_object": id, "class": class, "owner": owner, "selector": name, "irep": rid});
                if let Some(id) = closure { call["method_closure"] = json!(id); }
                self.calls.push(call);
                return self.execute(rid, receiver, args, closure);
            }
            (Atom::Env, "[]", [key]) => {
                let key = key.literal()?;
                if std::str::from_utf8(&key).is_err() || key.starts_with(b"rack.") || *key == *b"CHIBURU_URL_SCHEME" {
                    return Err("returning derived or invalid Rack field".into());
                }
                self.fields.insert(key.clone());
                return Ok(Atom::Text(Text::Field(key)));
            }
            (Atom::Class(owner), "write", [value]) if owner.as_ref() == "Host::Stdio" => Step::Write(value.bytes()?),
            (Atom::Class(class), _, _) => {
                let dispatch = self.world.owner(&Value::Class(class.clone()), &Default::default())?;
                // Keep ordinary Class and Module intrinsics outside this direct-call path.
                let FixedCall { rid, owner, closure } = self.fixed_dispatch(&dispatch, name)?;
                if self.world.classes[&owner]["singleton_of"].as_str().is_none() {
                    return Err("returning class dispatch requires a singleton method".into());
                }
                let mut call = json!({"receiver_class": class, "owner": owner, "selector": name, "irep": rid});
                if let Some(id) = closure { call["method_closure"] = json!(id); }
                self.calls.push(call);
                return self.execute(rid, receiver, args, closure);
            }
            (Atom::Text(text), "bytesize", []) => Step::ByteSize(text.clone()),
            (Atom::Text(left), "+", [right]) => Step::Concat(left.clone(), right.bytes()?),
            (Atom::Text(left @ Text::Step(_)), "public_send", [selector]) => Step::Send(left.clone(), selector.bytes()?),
            _ => return Err(format!("unsupported returning call: {name}")),
        };
        let result = match step {
            Step::Write(_) => Atom::Nil,
            Step::ByteSize(_) => Atom::Scalar(self.steps.len()),
            _ => Atom::Text(Text::Step(self.steps.len())),
        };
        if self.protected.iter().any(|covered| *covered) {
            if !matches!(step, Step::Send(..)) {
                return Err("returning operation inside rescue protection needs a Ruby result".into());
            }
            let id = self.steps.len();
            if self.guard.replace(id).is_some() {
                return Err("returning multiple protected VM calls".into());
            }
            if self.rescued_path { self.raised = Some(id); }
        }
        self.steps.push(step);
        Ok(result)
    }

    fn execute(&mut self, rid: u64, receiver: Atom, args: &[Atom], closure: Option<u64>) -> Result<Atom, String> {
        if self.active.len() >= 32 || self.active.contains(&rid) {
            return Err("returning recursive call".into());
        }
        let record: Record = serde_json::from_value((**self.world.records.get(&rid).ok_or("returning record missing")?).clone())
            .map_err(|e| e.to_string())?;
        if record.catch_handlers.iter().any(|handler| handler.kind != 0)
            || record.catch_handlers.len() > 1 || record.nregs > 4096 || record.nregs <= args.len() {
            return Err("returning ensure, multiple handlers, or register layout".into());
        }
        self.active.push(rid);
        self.protected.push(false);
        self.used.insert(rid);
        let result = self.instructions(record, receiver, args, closure);
        self.protected.pop();
        self.active.pop();
        result.map_err(|e| format!("irep {rid}: {e}"))
    }

    fn instructions(&mut self, record: Record, receiver: Atom, args: &[Atom], closure: Option<u64>) -> Result<Atom, String> {
        let mut reg = vec![Atom::Nil; record.nregs];
        reg[0] = receiver.clone();
        reg[1..1 + args.len()].clone_from_slice(args);
        let flow = Flow::decode(&record);
        if !flow.valid { return Err("returning invalid control flow".into()); }
        let mut pc = 0;
        let mut pending = None;
        let mut rescue_register = None;
        while let Some(ins) = record.instructions.get(pc) {
            *self.protected.last_mut().unwrap() = !flow.protection[pc].is_empty();
            self.visits += 1;
            if self.visits > 200_000 || ins.core_fixed.is_some() || ins.core_operation.is_some() || ins.aot_jump_target.is_some() {
                return Err("returning unsupported instruction metadata or analysis limit".into());
            }
            if ins.op == Enter {
                if *ins.args != [(args.len() as i64) << 18] { return Err("returning argument convention".into()); }
                pc += 1;
                continue;
            }
            if ins.op == Jump {
                let dest = flow.targets[pc].ok_or("returning jump target")?;
                if dest <= pc { return Err("returning backward jump".into()); }
                pc = dest;
                continue;
            }
            match ins.op {
                ReturnSelf => return Ok(receiver),
                ReturnNil => return Ok(Atom::Nil),
                ReturnTrue | ReturnFalse => return Ok(Atom::Boolean),
                _ => {}
            }
            let arg = |i| ins.args.get(i).copied().ok_or("missing returning operand");
            let index = |i| usize::try_from(arg(i)?).map_err(|_| "negative returning operand");
            let a = index(0)?;
            let get = |i| reg.get(i).cloned().ok_or("returning register index");
            let span = |start: usize, len: usize| start.checked_add(len).and_then(|end| reg.get(start..end)).ok_or("returning register span");
            let symbol = || record.symbols.get(index(1)?).map(String::as_str).ok_or("returning symbol index");
            let mut output = a;
            let result = match ins.op {
                Exception => Atom::Raised(pending.take().ok_or("returning missing rescued exception")?),
                Rescue => {
                    let (Atom::Raised(id), Atom::Class(class)) = (get(a)?, get(index(1)?)?) else {
                        return Err("returning rescue operands".into());
                    };
                    if self.guard != Some(id) || self.caught_class.replace(class.to_string()).is_some() {
                        return Err("returning multiple rescue clauses".into());
                    }
                    rescue_register = Some(a as i64);
                    output = index(1)?;
                    Atom::RescueMatch
                }
                JumpIf if matches!(get(a)?, Atom::RescueMatch) => {
                    let dest = flow.targets[pc].ok_or("returning rescue target")?;
                    let miss = record.instructions.get(pc + 1).ok_or("returning rescue rethrow edge")?;
                    let rethrow = if miss.op == Jump && miss.aot_jump_target.is_none() {
                        flow.targets[pc + 1].and_then(|k| record.instructions.get(k))
                    } else { Some(miss) };
                    if dest <= pc || !rethrow.is_some_and(|row| row.op == RaiseIf && row.args.first().copied() == rescue_register) {
                        return Err("returning rescue must directly rethrow a nonmatching exception".into());
                    }
                    pc = dest;
                    continue;
                }
                Return => return Ok(get(a)?),
                Move => get(index(1)?)?,
                LoadSelf => receiver.clone(),
                LoadNil => Atom::Nil,
                LoadTrue | LoadFalse => Atom::Boolean,
                LoadIM1 => Atom::Integer(-1),
                LoadI8 => Atom::Integer(arg(1)?),
                LoadI16 | LoadI32 => {
                    let high = u16::try_from(arg(1)?).map_err(|_| "returning integer operand")? as i16;
                    let value = if ins.op == LoadI32 {
                        i64::from(high) * 65536 + i64::from(u16::try_from(arg(2)?).map_err(|_| "returning integer operand")?)
                    } else { i64::from(high) };
                    Atom::Integer(value)
                }
                LoadINeg => Atom::Integer(arg(1)?.checked_neg().ok_or("returning integer overflow")?),
                LoadI0 | LoadI1 | LoadI2 | LoadI3 | LoadI4 | LoadI5 | LoadI6 | LoadI7 =>
                    Atom::Integer(ins.op.as_str().as_bytes()[6] as i64 - i64::from(b'0')),
                StringLiteral => {
                    let pool = record.pool.get(index(1)?).filter(|p| p["type"] == 0).ok_or("returning String pool")?;
                    Atom::Text(Text::Literal(unhex(pool["bytes"].as_str().ok_or("returning pool bytes")?)?.into()))
                }
                GetGlobal => {
                    let key = symbol()?;
                    let name = key.strip_prefix('$').unwrap_or("");
                    if !name.as_bytes().first().is_some_and(|c| c.is_ascii_alphabetic() || *c == b'_')
                        || !name.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_') {
                        return Err("returning special global".into());
                    }
                    let value = self.saved(&self.world.snapshot["global_variables"][key])?;
                    if !matches!(value, Atom::SavedArray(_)) { return Err("returning global needs a saved Array".into()); }
                    value
                }
                GetUpvar => {
                    let captured = &self.world.objects[&closure.ok_or("returning missing captured environment")?];
                    let value = self.world.saved_capture(captured, index(1)? as u64, index(2)? as u64)?
                        .ok_or("returning captured slot")?;
                    self.saved(value)?
                }
                GetIvar => {
                    let ivars = match &receiver {
                        Atom::Saved(id) => &self.world.objects[id]["ivars"],
                        Atom::Class(name) => &self.world.classes[name.as_ref()]["ivars"],
                        _ => return Err("returning ivar receiver".into()),
                    };
                    self.saved(&ivars[symbol()?])?
                }
                GetConstant => {
                    let name = symbol()?;
                    if name != "Host" && !(self.rescued_path &&
                        self.world.classes.get(name).is_some_and(|class| class["builtin"] == true) &&
                        self.world.ancestors(name)?.iter().any(|ancestor| ancestor == "Exception")) {
                        self.scoped_class(record.id, name, None)?
                    } else {
                        let nesting = self.world.snapshot["irep_nesting"][record.id.to_string()].as_array();
                        if nesting.is_some_and(|row| row.len() > 1 || row.iter().any(|name| name.as_str().is_none_or(|n| n.contains("::")))) {
                            return Err("returning nested constant scope".into());
                        }
                        let class = match &receiver {
                            Atom::Saved(id) => self.world.objects[id]["class"].as_str().ok_or("returning scope class")?,
                            Atom::Class(name) => name,
                            _ => return Err("returning constant scope receiver".into()),
                        };
                        for scope in nesting.into_iter().flatten().filter_map(J::as_str)
                            .chain(self.world.ancestors(class)?.iter().map(String::as_str).take_while(|name| *name != "Object")) {
                            if scope != "Object" && self.world.classes.get(scope).is_none_or(|c| c["constants"].get(name).is_some()) {
                                return Err("returning lexical constant shadow".into());
                            }
                        }
                        self.constant("Object", name, name)?
                    }
                }
                GetQualifiedConstant => match get(a)? {
                    Atom::Class(owner) if owner.as_ref() == "Host" && symbol()? == "Stdio" =>
                        self.constant("Host", "Stdio", "Host::Stdio")?,
                    Atom::Class(owner) => self.scoped_class(record.id, symbol()?, Some(&owner))?,
                    _ => return Err("returning unsupported qualified constant".into()),
                },
                Send | SendZero | SendSelf | SendSelfZero => {
                    let n = if matches!(ins.op, Send | SendSelf) { index(2)? } else { 0 };
                    if n >= 15 { return Err("returning packed arguments".into()); }
                    let target = if matches!(ins.op, SendSelf | SendSelfZero) { receiver.clone() } else { get(a)? };
                    self.send(target, symbol()?, span(a.checked_add(1).ok_or("returning argument register")?, n)?)?
                }
                GetIndex | Add => {
                    let name = if ins.op == Add { "+" } else { "[]" };
                    self.send(get(a)?, name, span(a.checked_add(1).ok_or("returning argument register")?, 1)?)?
                }
                GetIndexZero => self.send(get(index(1)?)?, "[]", &[Atom::Integer(0)])?,
                Array => self.array(span(a, index(1)?)?),
                Array2 => self.array(span(index(1)?, index(2)?)?),
                Hash => {
                    let mut pairs: indexmap::IndexMap<_, _> = indexmap::IndexMap::new();
                    for pair in span(a, index(1)?.checked_mul(2).ok_or("returning Hash count")?)?.chunks_exact(2) {
                        pairs.insert(pair[0].literal()?, pair[1].clone());
                    }
                    Atom::Hash(pairs.into_iter().collect::<Vec<_>>().into())
                }
                _ => return Err(format!("unsupported returning instruction: {}", ins.op.as_str())),
            };
            if let Some(id) = self.raised {
                let Some(handler) = flow.protection[pc].last().map(|i| &record.catch_handlers[*i]) else {
                    return Ok(Atom::Nil);
                };
                if pending.replace(id).is_some() { return Err("returning pending exception overwritten".into()); }
                self.raised = None;
                pc = flow.indices[&handler.target];
                continue;
            }
            *reg.get_mut(output).ok_or("returning result register")? = result;
            pc += 1;
        }
        Err("missing returning return".into())
    }

    fn response(&self, response: Atom) -> Result<(Vec<u8>, Vec<Text>), String> {
        let Atom::Array(tuple_id, tuple) = response else { return Err("returning response tuple".into()); };
        let [Atom::Integer(status), Atom::Hash(headers), Atom::Array(body_id, body)] = tuple.as_ref() else {
            return Err("returning response layout".into());
        };
        if self.arrays.contains_key(&tuple_id) || self.arrays.contains_key(body_id) {
            return Err("returning mutable Array used as a structural Rack response".into());
        }
        if !(100..=599).contains(status) || headers.len() > 4096 {
            return Err("returning response status or header limit".into());
        }
        let mut prefix = (*status as u32).to_le_bytes().to_vec();
        prefix.extend((headers.len() as u32).to_le_bytes());
        let mut field_count = 0u32;
        for (name, value) in headers.iter() {
            std::str::from_utf8(name).map_err(|_| "returning response header name")?;
            if self.world.repeated_header_fields {
                if let Atom::Array(id, values) = value {
                    if self.arrays.contains_key(id) { return Err("returning mutable header Array".into()); }
                    for part in values.iter() {
                        if field_count == 4096 { return Err("returning response header limit".into()); }
                        emit::push_bytes(&mut prefix, name)?;
                        emit::push_bytes(&mut prefix, &part.literal()?)?;
                        field_count += 1;
                    }
                    continue;
                }
            }
            if field_count == 4096 { return Err("returning response header limit".into()); }
            field_count += 1;
            emit::push_bytes(&mut prefix, name)?;
            let value = if let Atom::Array(id, values) = value {
                if self.arrays.contains_key(id) { return Err("returning mutable header Array".into()); }
                let mut joined = Vec::new();
                for part in values.iter() {
                    let literal = part.literal()?;
                    if joined.len() + literal.len() + 1 > LIMIT { return Err("returning header size".into()); }
                    joined.extend_from_slice(&literal);
                    joined.push(b'\n');
                }
                joined.pop();
                joined.into()
            } else {
                value.literal()?
            };
            emit::push_bytes(&mut prefix, &value)?;
        }
        prefix[4..8].copy_from_slice(&field_count.to_le_bytes());
        let parts = body.iter().map(Atom::bytes).collect::<Result<Vec<_>, _>>()?;
        if !self.fields.is_empty() && parts.iter().any(|p| matches!(p, Text::Literal(bytes) if !bytes.is_ascii())) {
            return Err("returning mix of non-ASCII literal and Rack fields".into());
        }
        Ok((prefix, parts))
    }

    fn check_uses(&self, parts: &[Text]) -> Result<Vec<usize>, String> {
        let mut uses = vec![0; self.steps.len()];
        for item in self.steps.iter().flat_map(Step::operands).chain(parts.iter()) {
            if let Text::Step(id) = item { uses[*id] += 1; }
        }
        let dynamic = |value: &Text| matches!(value, Text::Step(id) if matches!(self.steps[*id], Step::Send(..)));
        let mut sites = vec![];
        for (id, step) in self.steps.iter().enumerate() {
            if step.operands().any(|p| matches!(p, Text::Literal(bytes) if !bytes.is_ascii())) {
                return Err("returning non-ASCII operation literal".into());
            }
            match step {
                Step::Send(Text::Step(receiver), selector) => {
                    if !matches!(self.steps[*receiver], Step::Concat(..)) || uses[*receiver] != 1 {
                        return Err("returning dynamic receiver aliases or escapes".into());
                    }
                    if dynamic(selector) { return Err("returning unchecked dynamic selector".into()); }
                    sites.push(id);
                }
                Step::ArrayOpen(_) | Step::ArrayCall { .. } => sites.push(id),
                Step::Send(..) => return Err("returning dynamic receiver is not fresh".into()),
                Step::Concat(left, _) | Step::Write(left) | Step::ByteSize(left) if dynamic(left) =>
                    return Err("returning unchecked dynamic receiver or Host argument".into()),
                _ => {}
            }
        }
        Ok(sites)
    }
}
