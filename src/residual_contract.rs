//! Pin the native String and Array routines used by residual adapters.
use sha2::{Digest, Sha256};
use std::sync::OnceLock;

const SOURCES: &[(&str, &str, &str)] = &[
    ("scalar_runtime.wat", include_str!("scalar_runtime.wat"),
     "0916952d329317b005a7ef26a288cabb868b5d9eae195049e1f6805ef43389fd"),
    ("request_body.wat", include_str!("request_body.wat"),
     "c6b21ccfec4d7323297ca66aa00fd589549dd345141784dbb3a944c69d8a81af"),
    ("lazy_input.wat", include_str!("lazy_input.wat"),
     "7f0a1c1ea6a4e10b6e5521be1d1c1d90dd5ef6ace9d220aa790195b93c79e8eb"),
    ("array_runtime.wat", include_str!("array_runtime.wat"),
     "ef95b2746e4073bff6c8d17f11b4ce114a1429f929ff379153a82fdf5bac73db"),
    ("array_equality.wat", include_str!("array_equality.wat"),
     "6c35525c16217b438eaaae002553376f4a25b7b501599026437c9c724566d02e"),
    ("array_edits.wat", include_str!("array_edits.wat"),
     "487e00c6ac44c4dc69897c744005bf161a0c728c01848ab7b4e5a96c028aa053"),
    ("array_slices.wat", include_str!("array_slices.wat"),
     "a7961738ef08cfd30ddfee18bfb1e968d1e7f2c81c0e9f53f76e0c0ffcd2d259"),
    ("array_prefix.wat", include_str!("array_prefix.wat"),
     "9c1ccf58c9fe5ba413f02b08bb5bebe4fd310e672bb553aa2fa0c781af772445"),
    ("runtime_hashes.wat", include_str!("runtime_hashes.wat"),
     "c226e1d24db33f5204cb89b258725671df03adae20e2d8cfa590f308aee3743d"),
    ("runtime_hash_merge.wat", include_str!("runtime_hash_merge.wat"),
     "0b6974ed4de932903b1310cda0a9ceff0efb8b802a2bde6e7049f057cb667980"),
    ("runtime_hash_edits.wat", include_str!("runtime_hash_edits.wat"),
     "b7a309ded0c8726d24d3b65f74147b15ca4bad2a3160379a066aca424eaaf280"),
    ("string_join.wat", include_str!("string_join.wat"),
     "e81cccab19dde69fe788e0539d0e3eeb34bfd96a0169b1a9b3bd7c3dffec5cb1"),
    ("concat_encoding.wat", include_str!("concat_encoding.wat"),
     "0dcfeea5d6ef5273d851d51d12c6219052a4834b812aff1fc92831350c5a18a2"),
    ("string_encoding_error.wat", include_str!("string_encoding_error.wat"),
     "744791a41e8f4b0636ae7c0d17d96db71fe6de31dec7c57fdb0009ca5bb70181"),
    ("wit_output_array.wat", include_str!("wit_output_array.wat"),
     "86ca3d4f7380a3cefce8f87560ae5a228b6ef31a3c28e638138c2e10f520e7e0"),
    ("wit_output_hash.wat", include_str!("wit_output_hash.wat"),
     "861f4ead7c9b6893e81fdef8252c1f9df69d2e586f484240a69f180bdc2da1ea"),
    ("wit_output_hash_join.wat", include_str!("wit_output_hash_join.wat"),
     "2e4b05cc36078c72e028682e4eb5d21f77875314a5ab9dc0f28239e01ea0d7dd"),
    ("wit_value_lower.wat", include_str!("wit_value_lower.wat"),
     "3519b19830ac1ae4097bdb39711a8095fcde54b50050850fc3cf2346ac2ce970"),
    ("string_case.wat", include_str!("string_case.wat"),
     "7dd717dd3955e081d3d276da269386b07c10223020e948d3e487fcde4997fcbc"),
    ("utf8_encode.wat", include_str!("utf8_encode.wat"),
     "b5800751f945e96df7f5951f91a13f706120e5666c0ca40fa1145d9bd0b22551"),
    ("string_replace_storage.wat", include_str!("string_replace_storage.wat"),
     "74b968f6043c2ac42735220ae894b299e4b55170d7a41eab617fc4fb6e79bd53"),
    ("string_replace.wat", include_str!("string_replace.wat"),
     "e2686f7295d7e2853c00b9a28b9d1051698511955c04e5671fc1755348b42edc"),
    ("contracts/string_case_tables.json", include_str!("contracts/string_case_tables.json"),
     "38027d3800fcd27e69ad9f874b1fac68a63f89e1d81fd99c753efa8de7de8a29"),
];

fn check(sources: &[(&str, &str, &str)]) -> Result<(), String> {
    for &(name, source, expected) in sources {
        if format!("{:x}", Sha256::digest(source.as_bytes())) != expected {
            return Err(format!("residual runtime source changed: {name}"));
        }
    }
    Ok(())
}

pub(crate) fn verify() -> Result<(), String> {
    static VERIFIED: OnceLock<Result<(), String>> = OnceLock::new();
    VERIFIED.get_or_init(|| check(SOURCES)).clone()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn verifies_embedded_sources_and_refuses_changed_runtime() {
        verify().unwrap();
        let (name, source, expected) = SOURCES[0];
        let changed = format!("{source}\n");
        assert_eq!(
            check(&[(name, &changed, expected)]),
            Err(format!("residual runtime source changed: {name}"))
        );
    }
}
