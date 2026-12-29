//! Admit initialized program data. Observation annotations never enter analysis.
use serde_json::{Map, Value as J};

/// Prepare the modern capture path whose initialized core and loader already
/// satisfy preparation. Legacy RITE grafts and source imports are separate.
pub fn captured_program(mut raw: J) -> Result<J, String> {
    let snapshot = raw
        .get_mut("snapshot")
        .filter(|value| value.is_object())
        .map(J::take)
        .ok_or("capture snapshot must be an object")?;
    if snapshot["mrbc_format"] != "RITE0400" {
        return Err("capture must include RITE0400 metadata".into());
    }
    let bytes = decode_rite(raw["rite"].as_str().ok_or("invalid RITE0400 base64")?)?;
    validate_rite_envelope(&bytes)?;
    if let Some(digest) = snapshot["source_loader"].get("bundle_digest") {
        use sha2::{Digest, Sha256};
        let actual = format!("{:x}", Sha256::digest(&bytes));
        if digest.as_str() != Some(actual.as_str()) {
            return Err("capture RITE0400 bundle digest mismatch".into());
        }
    }
    if std::env::var_os("CHIBURU_CORE_SEMANTIC_UPGRADE").is_some_and(|v| v == "1") {
        return Err("capture requests a core semantic upgrade".into());
    }
    let named = "Regexp#named_captures";
    if !snapshot["core_methods"][named].is_u64() && !snapshot["methods"][named].is_u64() {
        return Err("capture needs a legacy Regexp core graft".into());
    }
    let has_entries = |value: &J| !value.is_null() && !value.as_array().is_some_and(Vec::is_empty);
    if has_entries(&snapshot["source_loader"]["autoloads"])
        || has_entries(&snapshot["constant_autoloads"])
    {
        return Err("capture needs autoload preparation".into());
    }
    validate_environment_sites(&snapshot)?;
    if has_entries(&snapshot["source_loader"]["environment_sites"]) {
        return Err("capture needs environment reachability proof".into());
    }
    Ok(snapshot)
}

// Decode canonical RFC 4648 base64, including padding and unused-bit checks.
fn decode_rite(input: &str) -> Result<Vec<u8>, String> {
    let invalid = || "invalid RITE0400 base64".to_string();
    let data = input.as_bytes();
    if data.is_empty() || data.len() % 4 != 0 {
        return Err(invalid());
    }
    let value = |b: u8| -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    };
    let mut out = Vec::with_capacity(data.len() / 4 * 3);
    for (i, q) in data.chunks_exact(4).enumerate() {
        let a = value(q[0]).ok_or_else(invalid)?;
        let b = value(q[1]).ok_or_else(invalid)?;
        let last = i + 1 == data.len() / 4;
        let c = if q[2] == b'=' {
            if !last || q[3] != b'=' || b & 15 != 0 {
                return Err(invalid());
            }
            None
        } else {
            Some(value(q[2]).ok_or_else(invalid)?)
        };
        let d = if q[3] == b'=' {
            if !last || c.is_some_and(|v| v & 3 != 0) {
                return Err(invalid());
            }
            None
        } else {
            Some(value(q[3]).ok_or_else(invalid)?)
        };
        out.push((a << 2) | (b >> 4));
        if let Some(c) = c {
            out.push((b << 4) | (c >> 2));
            if let Some(d) = d {
                out.push((c << 6) | d);
            }
        }
    }
    Ok(out)
}

// Check the container envelope, not the internal IREP instructions or its
// correspondence to the separately supplied snapshot.
fn validate_rite_envelope(bytes: &[u8]) -> Result<(), String> {
    let invalid = || "invalid RITE0400 section envelope".to_string();
    if bytes.len() < 20
        || &bytes[..8] != b"RITE0400"
        || &bytes[12..20] != b"MATZ0000"
        || u32::from_be_bytes(bytes[8..12].try_into().unwrap()) as usize != bytes.len()
    {
        return Err(invalid());
    }
    let mut pos = 20;
    let mut last = 0;
    let mut ended = false;
    while pos < bytes.len() {
        if bytes.len() - pos < 8 {
            return Err(invalid());
        }
        let name = &bytes[pos..pos + 4];
        let size = u32::from_be_bytes(bytes[pos + 4..pos + 8].try_into().unwrap()) as usize;
        if size < 8 || size > bytes.len() - pos {
            return Err(invalid());
        }
        let order = match name {
            b"IREP" if size >= 28 && &bytes[pos + 8..pos + 12] == b"0400" => 1,
            b"DBG\0" if size >= 10 => 2,
            b"LVAR" if size >= 12 => 3,
            b"END\0" if size == 8 && pos + size == bytes.len() => 4,
            _ => return Err(invalid()),
        };
        if order <= last || (last == 0 && order != 1) {
            return Err(invalid());
        }
        if order == 4 {
            ended = true;
        }
        last = order;
        pos += size;
    }
    if !ended {
        return Err(invalid());
    }
    Ok(())
}

// Mirror the saved-RITE inventory checks in GuestEnvironmentReachabilityGuard.
// A valid inventory alone is not a proof that request execution cannot use ENV.
fn validate_environment_sites(snapshot: &J) -> Result<(), String> {
    use std::collections::{BTreeMap, BTreeSet};
    let sites = &snapshot["source_loader"]["environment_sites"];
    if sites.is_null() || sites.as_array().is_some_and(Vec::is_empty) {
        return Ok(());
    }
    let invalid = || "guest ENV source metadata is invalid".to_string();
    let sites = sites.as_array().ok_or_else(invalid)?;
    let paths = snapshot["source_loader"]["record_paths"].as_object().ok_or_else(invalid)?;
    let records = snapshot["ireps"].as_array().ok_or_else(invalid)?;
    let mut inventory = BTreeSet::new();
    let mut record_by_id = BTreeMap::new();
    for record in records {
        let id = record["id"].as_u64().ok_or_else(invalid)?;
        if record_by_id.insert(id, record).is_some() { return Err(invalid()); }
        let instructions = record["instructions"].as_array().ok_or_else(invalid)?;
        let symbols = record["symbols"].as_array().ok_or_else(invalid)?;
        for ins in instructions {
            if ins["op"] != "GETCONST" { continue; }
            let index = ins["args"].as_array().and_then(|a| a.get(1)).and_then(J::as_u64)
                .and_then(|n| usize::try_from(n).ok()).ok_or_else(invalid)?;
            let symbol = symbols.get(index).ok_or_else(invalid)?;
            if symbol == "ENV" {
                let pc = ins["pc"].as_u64().ok_or_else(invalid)?;
                if !inventory.insert((id, pc)) { return Err(invalid()); }
            }
        }
    }
    let mut seen = BTreeSet::new();
    for site in sites {
        let id = site["irep"].as_u64().ok_or_else(invalid)?;
        let pc = site["pc"].as_u64().ok_or_else(invalid)?;
        let path = site["source_path"].as_str().ok_or_else(invalid)?;
        if !record_by_id.contains_key(&id) || paths.get(&id.to_string()).and_then(J::as_str) != Some(path)
            || !seen.insert((id, pc)) { return Err(invalid()); }
    }
    if seen != inventory { return Err(invalid()); }
    Ok(())
}

pub fn program_input(mut raw: J) -> Result<J, String> {
    let mut snapshot = raw.get_mut("snapshot").map(J::take).unwrap_or(raw);
    let object = snapshot
        .as_object_mut()
        .ok_or("program snapshot must be an object")?;
    let mut out = Map::new();
    for key in [
        "builtin_semantics",
        "mrbc_format",
        "root_app_id",
        "string_export",
        "optional_request_fields",
        "request_field_names",
        "required_request_fields",
        "request_fields_utf8",
        "main_object_id",
        "classes",
        "methods",
        "objects",
        "ireps",
        "method_native_aliases",
        "extension_adapters",
        "extension_methods",
        "method_closures",
        "core_methods",
        "method_visibility",
        "irep_nesting",
        "irep_owners",
        "scalar_constants",
        "global_variables",
        "core_fixed_definitions",
        "symbols",
        "method_definition_names",
        "edit_records",
        "loaded_features",
    ] {
        if let Some(v) = object.shift_remove(key) {
            out.insert(key.into(), v);
        }
    }
    let autoloads = if let Some(rows) = object.get("constant_autoloads") {
        rows.clone()
    } else {
        let loader = &snapshot["source_loader"];
        let rows = loader["autoloads"].as_array().into_iter().flatten().map(|row| {
            serde_json::json!({
                "owner": row["owner"], "name": row["name"], "feature": row["feature"],
                "resolution": row["resolution"],
                "feature_state": row["path"].as_str().map(|path| &loader["states"][path]),
            })
        });
        J::Array(rows.collect())
    };
    out.insert("constant_autoloads".into(), autoloads);
    let query = snapshot
        .get("source_query_sites")
        .unwrap_or(&snapshot["source_loader"]["query_sites"]);
    let mut queries = vec![];
    let mut paths = Map::new();
    for row in query.as_array().into_iter().flatten() {
        let mut admitted = Map::new();
        for key in [
            "kind",
            "constant",
            "method",
            "instance_variable",
            "receiver_kind",
            "synthetic_name",
            "token",
            "source_path",
            "original_sha256",
            "start_offset",
            "end_offset",
            "encoding",
            "options",
            "interpolated",
            "irep",
            "pc",
        ] {
            if let Some(value) = row.get(key) {
                admitted.insert(key.into(), value.clone());
            }
        }
        if let Some(rid) = row["irep"].as_u64() {
            let rid = rid.to_string();
            let source = snapshot
                .get("source_record_paths")
                .unwrap_or(&snapshot["source_loader"]["record_paths"]);
            if let Some(path) = source.get(&rid) {
                paths.insert(rid, path.clone());
            }
        }
        queries.push(J::Object(admitted));
    }
    out.insert("source_query_sites".into(), J::Array(queries));
    out.insert("source_record_paths".into(), J::Object(paths));
    Ok(J::Object(out))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    // The instructions and symbols are an excerpt of diagnostic365's pinned
    // prepared snapshot; paths and unrelated records are intentionally omitted.
    fn fixture() -> J {
        json!({
            "mrbc_format": "RITE0400",
            "core_methods": {"Regexp#named_captures": 953},
            "source_loader": {"environment_sites": [], "record_paths": {"2": "fixture.rb"}},
            "ireps": [{"id": 2, "symbols": ["Inline365", "Chiburu", "new", "run"],
                "instructions": [{"pc": 10, "op": "GETCONST", "args": [1, 1]},
                                 {"pc": 13, "op": "GETCONST", "args": [2, 0]}]}]
        })
    }

    #[test]
    fn pinned_snapshot_has_no_environment_sites() {
        assert!(validate_environment_sites(&fixture()).is_ok());
    }

    #[test]
    fn environment_inventory_must_match_every_instruction_and_path() {
        let mut snapshot = fixture();
        let record = snapshot["ireps"].as_array_mut().unwrap().iter_mut()
            .find(|r| r["id"] == 2).unwrap();
        record["symbols"][0] = json!("ENV");
        record["symbols"][1] = json!("ENV");
        let sites: Vec<J> = record["instructions"].as_array().unwrap().iter()
            .filter(|i| i["op"] == "GETCONST")
            .map(|i| json!({"irep": 2, "pc": i["pc"], "source_path": "fixture.rb"})).collect();
        snapshot["source_loader"]["environment_sites"] = json!(sites);
        assert!(validate_environment_sites(&snapshot).is_ok());
        let mut bad = snapshot.clone();
        bad["source_loader"]["environment_sites"].as_array_mut().unwrap().pop();
        assert!(validate_environment_sites(&bad).is_err());
        let mut bad = snapshot.clone();
        bad["source_loader"]["environment_sites"][0]["source_path"] = json!("wrong.rb");
        assert!(validate_environment_sites(&bad).is_err());
        let duplicate = snapshot["source_loader"]["environment_sites"][0].clone();
        snapshot["source_loader"]["environment_sites"].as_array_mut().unwrap().push(duplicate);
        assert!(validate_environment_sites(&snapshot).is_err());
    }
}
