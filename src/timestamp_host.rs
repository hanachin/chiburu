//! Source-checked clock, timezone and opt-in date-format WIT operations.
use crate::{
    builtins::Failure,
    expr::{self, Types},
    host::{self, Invocation},
    machine::Machine,
    timestamp_lower::{FORMAT_OWNER, OWNER},
    value::Value,
};
use serde_json::{json, Value as J};
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, path::PathBuf, sync::OnceLock};

const HOST: &str = "host";
const TRIAL: &str = "diagnostic419";
const MODULE: &str = "chiburu:timestamp/timestamp@0.2.0+typed-buffer-core-v2+a53afd73c1df7f5855100251";

macro_rules! reference {
    ($path:literal) => { include_bytes!(concat!("../compiler/ruby/", $path)).as_slice() };
}

type Sources = BTreeMap<String, String>;

fn digest(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn pinned_sources() -> Result<&'static Sources, String> {
    static SOURCES: OnceLock<Result<Sources, String>> = OnceLock::new();
    SOURCES.get_or_init(|| {
        let mut sources = host::source_contract()?.clone();
        let files = [
            ("timestamp.wit", reference!("host/timestamp.wit")),
            ("generated/timestamp.json", include_bytes!("contracts/timestamp.json").as_slice()),
            ("timestamp-service.mjs", reference!("host/timestamp-service.mjs")),
        ];
        let actual: Sources = files.into_iter().map(|(name, bytes)| (format!("{HOST}/{name}"), digest(bytes))).collect();
        let timestamp: Sources = serde_json::from_str(include_str!("contracts/timestamp_sources.json"))
            .map_err(|error| error.to_string())?;
        if actual != timestamp {
            return Err("typed timestamp Host source contract changed".into());
        }
        sources.extend(actual);
        Ok(sources)
    }).as_ref().map_err(Clone::clone)
}

struct Trial {
    sources: Sources,
    operation: J,
}

fn trial_enabled() -> bool {
    std::env::var_os("CHIBURU_DATE_TRIAL").is_some_and(|value| value == "1")
}

fn date_trial() -> Result<&'static Trial, String> {
    static TRIAL_CONTRACT: OnceLock<Result<Trial, String>> = OnceLock::new();
    TRIAL_CONTRACT.get_or_init(|| {
        let directory = std::env::var_os("CHIBURU_DATE_TRIAL_DIR").map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(TRIAL));
        let mut sources = Sources::new();
        let mut read = |name: &str| {
            let bytes = std::fs::read(directory.join(name))
                .map_err(|error| format!("date trial needs {name}: {error}"))?;
            sources.insert(format!("{TRIAL}/{name}"), digest(&bytes));
            Ok::<_, String>(bytes)
        };
        let wit = read("date-format.wit")?;
        let catalog: J = serde_json::from_slice(&read("date-format.json")?)
            .map_err(|error| format!("date trial catalog: {error}"))?;
        read("date-format-service.mjs")?;
        let [operation] = catalog["operations"].as_array().map(Vec::as_slice)
            .ok_or("date trial operation catalog")? else {
            return Err("date trial requires one format operation".into());
        };
        if !valid_trial(&catalog, operation, &digest(&wit)) {
            return Err("date trial WIT/catalog layout changed".into());
        }
        Ok(Trial { sources, operation: operation.clone() })
    }).as_ref().map_err(Clone::clone)
}

fn valid_trial(catalog: &J, operation: &J, wit_digest: &str) -> bool {
    let Some(package) = catalog["package"].as_str() else { return false };
    let Some(version) = catalog["version"].as_str() else { return false };
    let Some(abi) = catalog["abi_id"].as_str() else { return false };
    let Ok(mut schema) = serde_json::from_value::<serde_json::Map<String, J>>(catalog.clone()) else {
        return false;
    };
    schema.shift_remove("abi_id");
    schema.shift_remove("operations");
    let Ok(schema) = serde_json::to_vec(&schema) else { return false };
    if abi != &digest(&schema)[..24] || catalog["source_sha256"] != wit_digest
        || catalog["profile"] != "typed-buffer-core-v2"
        || operation["module"] != format!("{package}/date-format@{version}+typed-buffer-core-v2+{abi}")
        || operation["class"] != FORMAT_OWNER || operation["name"] != "format"
        || operation["ruby_name"] != "format" || operation["interface"] != "date-format"
        || operation["result"] != json!({"kind":"result","args":[{"kind":"string"},{"kind":"string"}]})
        || catalog["interfaces"]["date-format"]["operations"]["format"]["params"] != operation["params"]
        || catalog["interfaces"]["date-format"]["operations"]["format"]["result"] != operation["result"]
    {
        return false;
    }
    let Some(params) = operation["params"].as_object() else { return false };
    let fields: Vec<_> = params.values().collect();
    let [instant, offset, style] = fields.as_slice() else { return false };
    let Some(instant_fields) = instant["fields"].as_object() else { return false };
    instant["kind"] == "record" && instant_fields.keys().map(String::as_str).eq(["seconds", "nanoseconds"])
        && instant["fields"]["seconds"] == json!({"kind":"s64"})
        && instant["fields"]["nanoseconds"] == json!({"kind":"u32"})
        && **offset == json!({"kind":"s32"})
        && matches!(style["kind"].as_str(), Some("s32" | "u32"))
}

pub fn source_contract(imports: &[(String, String)]) -> Result<Sources, String> {
    let mut sources = Sources::new();
    if imports.iter().any(|(module, _)| module == MODULE) {
        sources.extend(pinned_sources()?.clone());
    }
    if trial_enabled() && imports.iter().any(|(module, name)| {
        name == "format" && module.split_once('/').is_some_and(|(_, tail)| tail.starts_with("date-format@"))
    }) {
        let trial = date_trial()?;
        if imports.iter().any(|(module, name)| name == "format" && trial.operation["module"] == *module) {
            sources.extend(pinned_sources()?.clone());
            sources.extend(trial.sources.clone());
        }
    }
    Ok(sources)
}

pub(crate) fn prepare(
    m: &mut Machine,
    receiver: &Value,
    owner: &str,
    selector: &str,
    args: &[Value],
    implicit: bool,
    block: &Value,
    destination: usize,
) -> Result<Option<Invocation>, Failure> {
    let operation = match (owner, selector) {
        (OWNER, "__wit_now") => "now",
        (OWNER, "__wit_local_epoch") => "local-epoch",
        (OWNER, "__wit_local_offset") => "local-offset",
        (OWNER, "__wit_local_dst") => "local-dst",
        (FORMAT_OWNER, "__wit_format") if trial_enabled() => "format",
        _ => return Ok(None),
    };
    let dispatch = m.world.owner(receiver, &m.state)?;
    if m.world.lookup(&dispatch, selector, true, true, false, None)?.is_some() {
        return Ok(None);
    }
    let arity = match operation { "now" => 0, "format" => 3, "local-epoch" => 6, _ => 1 };
    if !implicit || *block != Value::Nil || args.len() != arity {
        return Err("typed timestamp primitive arity/visibility".into());
    }
    invoke(m, owner, operation, args, destination).map(Some)
}

pub(crate) fn invoke(
    m: &mut Machine,
    owner: &str,
    operation: &str,
    args: &[Value],
    destination: usize,
) -> Result<Invocation, Failure> {
    pinned_sources()?;
    let op = if operation == "format" {
        &date_trial()?.operation
    } else {
        static CATALOG: OnceLock<J> = OnceLock::new();
        let catalog = CATALOG.get_or_init(|| serde_json::from_str(include_str!("contracts/timestamp.json"))
            .expect("embedded timestamp catalog"));
        catalog["operations"].as_array().and_then(|ops| ops.iter().find(|op| op["name"] == operation))
            .ok_or("timestamp operation missing")?
    };
    let params = op["params"].as_object().ok_or("timestamp parameter schema")?;
    let mut input = Vec::new();
    if let [instant, offset, style] = args {
        if !matches!(offset, Value::Integer(_)) || !matches!(style, Value::Integer(_))
            || !offset.small().is_ok_and(|n| (-86_399..=86_399).contains(&n))
            || !style.small().is_ok_and(|n| (0..8).contains(&n))
        {
            return Err("date trial offset/style".into());
        }
        // Resolve initialized objects using the same identity-aware projection
        // as ordinary Ruby collections before checking the exact record fields.
        let instant = m.materialize(instant)?;
        let object = m.state.object(&instant).map_err(|_| "date trial needs instant record")?;
        if object.kind != "Hash" || object.pairs.len() != 2 {
            return Err("date trial instant fields".into());
        }
        let pairs = object.pairs.clone();
        let schema = params.values().next().ok_or("date trial instant schema")?;
        let mut fields = BTreeMap::new();
        for (key, value) in pairs {
            let key = m.materialize(&key)?;
            let name = m.expressions.borrow().literal_bytes(&key).ok_or("date trial instant fields")?;
            let value = m.resolve(&value);
            if expr::types(&value) != Some(Types::INT) || fields.insert(name, value).is_some() {
                return Err("date trial instant fields".into());
            }
        }
        for field in ["seconds", "nanoseconds"] {
            let value = fields.get(field.as_bytes()).ok_or("date trial instant fields")?;
            host::argument(m, &schema["fields"][field], value, &mut input)?;
        }
        for (schema, value) in params.values().skip(1).zip([offset, style]) {
            host::argument(m, schema, value, &mut input)?;
        }
    } else {
        for (schema, value) in params.values().zip(args) {
            host::argument(m, schema, value, &mut input)?;
        }
    }
    host::invocation(m, owner, op, input, destination)
}
