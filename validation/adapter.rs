//! Test adapter. Fixture inputs construct programs; no expected result is imported.
mod fixtures;
use chiburu_analysis::{machine::Machine, world::World};
use serde_json::Value as J;
use sha2::{Digest, Sha256};
use std::io::{self, BufRead, Write};
fn canonical(v: &J) -> String {
    let raw = match v {
        J::Array(a) => format!(
            "[{}]",
            a.iter().map(canonical).collect::<Vec<_>>().join(",")
        ),
        J::Object(o) => {
            let mut keys: Vec<_> = o.keys().collect();
            keys.sort();
            format!(
                "{{{}}}",
                keys.iter()
                    .map(|k| format!(
                        "{}:{}",
                        canonical(&J::String(k.to_string())),
                        canonical(&o[*k])
                    ))
                    .collect::<Vec<_>>()
                    .join(",")
            )
        }
        _ => v.to_string(),
    };
    let mut out = String::new();
    for c in raw.chars() {
        if c.is_ascii() {
            out.push(c)
        } else {
            for n in c.encode_utf16(&mut [0; 2]) {
                out.push_str(&format!("\\u{n:04x}"))
            }
        }
    }
    out
}
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let path = std::env::args()
        .nth(1)
        .ok_or("usage: contract-adapter SNAPSHOT < corpus.jsonl")?;
    let mut snapshot: J = serde_json::from_reader(std::fs::File::open(path)?)?;
    if snapshot.get("snapshot").is_some() {
        snapshot = snapshot["snapshot"].take()
    }
    let base = Machine::new(World::new(snapshot)?)?;
    let mut output = io::BufWriter::new(io::stdout().lock());
    for line in io::stdin().lock().lines() {
        let row: J = serde_json::from_str(&line?)?;
        let observation = fixtures::execute(&base, &row)
            .unwrap_or_else(|e| serde_json::json!({"adapter_error":format!("{e:?}")}));
        let sha = chiburu_analysis::value::hex(&Sha256::digest(canonical(&row).as_bytes()));
        let response = serde_json::json!({"version":row["version"],"id":row["id"],"input_sha256":sha,"observation":observation});
        serde_json::to_writer(&mut output, &response)?;
        writeln!(output)?;
    }
    Ok(())
}
