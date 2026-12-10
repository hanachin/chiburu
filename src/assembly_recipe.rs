//! Versioned recipe for replaying native assembly, not a portable lowering IR.
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Recipe {
    pub schema: Schema,
    pub stage: Stage,
    pub compaction: Compaction,
    pub wat_sha256: String,
    pub wasm_sha256: String,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub release_global_markers: bool,
}
#[derive(Debug, Serialize, Deserialize)]
pub enum Schema {
    #[serde(rename = "native-assembly-recipe-v1")]
    V1,
    #[serde(rename = "native-assembly-recipe-v2")]
    V2,
}
#[derive(Debug, Serialize, Deserialize)]
pub enum Stage { #[serde(rename = "post-text-optimization")] PostTextOptimization }
#[derive(Debug, Serialize, Deserialize)]
pub enum Compaction {
    #[serde(rename = "assembly")]
    Assembly,
    #[serde(rename = "assembly-and-generated")]
    AssemblyAndGenerated,
    #[serde(rename = "assembly-and-generated-unpacked")]
    AssemblyAndGeneratedUnpacked,
}

fn digest(bytes: &[u8]) -> String { format!("{:x}", Sha256::digest(bytes)) }

impl Recipe {
    pub fn new(wat: &str, wasm: &[u8]) -> Self {
        Self::from_digest(digest(wat.as_bytes()), wat.len() > 16 * 1024 * 1024, wasm)
    }
    pub fn from_digest(wat_sha256: String, large: bool, wasm: &[u8]) -> Self {
        let compaction = if large { Compaction::AssemblyAndGeneratedUnpacked } else { Compaction::Assembly };
        Self { schema: Schema::V1, stage: Stage::PostTextOptimization,
            compaction, wat_sha256, wasm_sha256: digest(wasm), release_global_markers: false }
    }
    pub fn assemble(&self, wat: String) -> Result<Vec<u8>, String> {
        if digest(wat.as_bytes()) != self.wat_sha256 { return Err("recipe WAT digest mismatch".into()); }
        let (_, wasm, _) = match self.schema {
            Schema::V1 => crate::function_locals::assemble(wat, false, self.release_global_markers)?,
            Schema::V2 => crate::function_locals::assemble_application(wat, false, self.release_global_markers)?,
        };
        let wasm = match self.compaction {
            Compaction::Assembly => wasm,
            Compaction::AssemblyAndGenerated => crate::wasm_compact::generated::optimize(wasm)?.0,
            Compaction::AssemblyAndGeneratedUnpacked =>
                crate::wasm_compact::generated::optimize_with_packing(wasm, false)?.0,
        };
        if digest(&wasm) != self.wasm_sha256 { return Err("recipe Wasm digest mismatch".into()); }
        Ok(wasm)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn replay_preserves_module_and_rejects_changed_input() {
        let wat = r#"(module (import "host" "effect" (func $effect (param i32))) (memory (export "memory") 1) (data (i32.const 0) "abc") (func (export "run") (param $x i32) (result i32) (if (result i32) (local.get $x) (then (call $effect (local.get $x)) (i32.load8_u (i32.const 0))) (else (i32.const 7)))))"#;
        let (_, expected, _) = crate::function_locals::assemble(wat.to_owned(), false, false).unwrap();
        let recipe = Recipe::new(wat, &expected);
        let decoded: Recipe = serde_json::from_slice(&serde_json::to_vec(&recipe).unwrap()).unwrap();
        assert_eq!(decoded.assemble(wat.to_owned()).unwrap(), expected);
        assert!(decoded.assemble(format!("{wat} ")).is_err());
        assert!(serde_json::from_str::<Recipe>(r#"{"schema":"unknown"}"#).is_err());
    }

    #[test]
    fn application_recipe_replays_verified_generation() {
        let wat = r#"(module
            (import "host" "effect" (func $effect (param i32) (result i32)))
            (global $heap (mut i32) (i32.const 1000))
            (global $used (mut i32) (i32.const 0))
            (global $temporary (mut i32) (i32.const 0))
            (func (export "wit_call") (param $value i32) (result i32 i32 i32)
                (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
                (global.set $used (i32.const 1))
                (global.set $temporary (call $effect (local.get $value)))
                (i32.const 0) (global.get $heap) (local.get $value)))"#;
        let (_, legacy, _) = crate::function_locals::assemble(wat.to_owned(), false, true).unwrap();
        let (_, marked, _) = crate::function_locals::assemble_application(wat.to_owned(), false, true).unwrap();
        use crate::wasm_compact::release_globals;
        assert!(release_globals::verify(&legacy).unwrap_err().contains("unexpected mutable Wasm globals"));
        assert_eq!(release_globals::verify(&marked).unwrap(), ["heap", "used"]);

        let mut recipe = Recipe::new(wat, &marked);
        recipe.schema = Schema::V2;
        recipe.release_global_markers = true;
        let decoded: Recipe = serde_json::from_slice(&serde_json::to_vec(&recipe).unwrap()).unwrap();
        assert_eq!(decoded.assemble(wat.to_owned()).unwrap(), marked);
    }
}
