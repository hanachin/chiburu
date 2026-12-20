//! Normalize the path-dependent part of a certified Regexp source site.
use serde_json::{Map, Value as Json};

const TOKEN: &str = "5f5f76657269666965645f736f757263655f746f6b656e5f5f";
const SELECTOR: &str = "__verified_regexp_literal__";

pub(crate) fn normalize<'a>(
    record: &Json,
    registry: Option<(&'a Json, &'a Json)>,
) -> Result<(Json, Vec<&'a Json>), &'static str> {
    normalize_sites(record, registry, |_| false)
}

// The caller must still certify the enclosing method and the options of
// every site. In particular, a dynamic pattern cannot certify a fixed one.
pub(crate) fn normalize_sites<'a>(
    record: &Json,
    registry: Option<(&'a Json, &'a Json)>,
    interpolated: impl Fn(usize) -> bool,
) -> Result<(Json, Vec<&'a Json>), &'static str> {
    let mut value = if registry.is_some() {
        let mut fields = Map::new();
        for key in [
            "nlocals",
            "nregs",
            "rlen",
            "clen",
            "instructions",
            "catch_handlers",
            "pool",
            "symbols",
        ] {
            let field = record.get(key).ok_or("missing source identity field")?;
            fields.insert(key.into(), field.clone());
        }
        Json::Object(fields)
    } else {
        record.clone()
    };
    let symbols = record["symbols"]
        .as_array()
        .ok_or("source identity symbols")?;
    let mut registrations = Vec::new();
    for (index, symbol) in symbols.iter().enumerate() {
        let Some(name) = symbol.as_str() else {
            return Err("source identity symbol");
        };
        let Some(token) = name
            .strip_prefix("__chiburu_regexp_literal_")
            .and_then(|name| name.strip_suffix("__"))
            .filter(|token| {
                token.len() == 16
                    && token
                        .bytes()
                        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            })
        else {
            continue;
        };
        if let Some((sites, paths)) = registry {
            let site = registration(record, index, name, token, sites, paths)?;
            if !site["interpolated"].is_null() && !site["interpolated"].is_boolean()
                || site["interpolated"].as_bool().unwrap_or(false) != interpolated(registrations.len())
            {
                return Err("Regexp source identity registration changed");
            }
            registrations.push(site);
        }
        let hex: String = token.bytes().map(|byte| format!("{byte:02x}")).collect();
        let pool = value["pool"].as_array_mut().ok_or("source identity pool")?;
        let mut entries = pool.iter_mut().filter(|entry| {
            entry.as_object().is_some_and(|fields| fields.len() == 2)
                && entry["type"] == 0
                && entry["bytes"] == hex
        });
        let entry = entries
            .next()
            .ok_or("Regexp source identity token pool changed")?;
        if entries.next().is_some() {
            return Err("Regexp source identity token pool changed");
        }
        entry["bytes"] = TOKEN.into();
        value["symbols"][index] = SELECTOR.into();
    }
    if let Some(children) = value.get_mut("children").filter(|_| registry.is_none()) {
        for child in children.as_array_mut().ok_or("source identity children")? {
            *child = normalize(child, None)?.0;
        }
    }
    Ok((value, registrations))
}

fn registration<'a>(
    record: &Json,
    index: usize,
    name: &str,
    token: &str,
    sites: &'a Json,
    paths: &Json,
) -> Result<&'a Json, &'static str> {
    let rid = record["id"].as_u64().ok_or("source identity record id")?;
    let mut matches = sites
        .as_array()
        .into_iter()
        .flatten()
        .filter(|site| site["irep"].as_u64() == Some(rid) && site["synthetic_name"] == name);
    let site = matches
        .next()
        .ok_or("Regexp source identity has no unique registration")?;
    if matches.next().is_some() {
        return Err("Regexp source identity has no unique registration");
    }
    let pc = site["pc"].as_u64();
    let instruction = record["instructions"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|instruction| pc.is_some() && instruction["pc"].as_u64() == pc);
    if site["kind"] != "regexp_literal"
        || site["token"] != token
        || !site["source_path"].is_string()
        || paths[rid.to_string()] != site["source_path"]
        || !instruction.is_some_and(|instruction| {
            instruction["op"] == "SSEND"
                && matches!(instruction["args"].as_array().map(Vec::as_slice),
                Some([_, selector, arity]) if *selector == index && *arity == 3)
        })
    {
        return Err("Regexp source identity registration changed");
    }
    Ok(site)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn rack_source() -> (Json, Json, Json) {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
        let read = |path: &str| {
            serde_json::from_slice::<Json>(&std::fs::read(root.join(path)).unwrap()).unwrap()
        };
        let fixture = read("validation/fixtures/rack-source-registration.json");
        let snapshot = crate::input::program_input(json!({
            "ireps": [fixture["record"]],
            "source_loader": {
                "query_sites": fixture["sites"],
                "record_paths": fixture["paths"]
            }
        })).unwrap();
        (
            snapshot["ireps"][0].clone(),
            snapshot["source_query_sites"].clone(),
            snapshot["source_record_paths"].clone(),
        )
    }

    #[test]
    fn normalizes_registered_and_pinned_regexp_literals() {
        let (record, sites, paths) = rack_source();
        let (actual, registrations) = normalize(&record, Some((&sites, &paths))).unwrap();
        assert_eq!(registrations.len(), 5);
        let reference = json!({"symbols": record["symbols"], "pool": record["pool"]});
        let (expected, _) = normalize(&reference, None).unwrap();
        for field in ["pool", "symbols"] {
            assert_ne!(record[field], actual[field]);
            assert_eq!(actual[field], expected[field]);
        }
        let parent = json!({"symbols": [], "pool": [], "children": [reference]});
        assert_eq!(normalize(&parent, None).unwrap().0["children"][0], expected);
    }

    #[test]
    fn rejects_changed_source_registrations_and_token_pool() {
        let (mut record, sites, paths) = rack_source();
        let index = sites
            .as_array()
            .unwrap()
            .iter()
            .position(|row| row["kind"] == "regexp_literal" && row["irep"] == record["id"])
            .unwrap();
        for (field, replacement) in [
            ("pc", json!(-1)),
            ("source_path", json!("wrong.rb")),
            ("interpolated", json!(true)),
            ("token", json!("bad")),
        ] {
            let mut changed = sites.clone();
            changed[index][field] = replacement;
            assert_eq!(
                normalize(&record, Some((&changed, &paths))).unwrap_err(),
                "Regexp source identity registration changed"
            );
        }
        let mut duplicate = sites.clone();
        duplicate.as_array_mut().unwrap().push(sites[index].clone());
        assert_eq!(
            normalize(&record, Some((&duplicate, &paths))).unwrap_err(),
            "Regexp source identity has no unique registration"
        );
        let hex: String = sites[index]["token"]
            .as_str()
            .unwrap()
            .bytes()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        record["pool"]
            .as_array_mut()
            .unwrap()
            .push(json!({"type": 0, "bytes": hex}));
        assert_eq!(
            normalize(&record, Some((&sites, &paths))).unwrap_err(),
            "Regexp source identity token pool changed"
        );
    }
}
