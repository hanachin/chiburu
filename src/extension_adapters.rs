//! Bind a live extension wrapper only when request analysis reaches its call.
use crate::{
    arrays::returning, builtins::Failure, expr::{self, PureOp, Types},
    machine::{Machine, Step}, value::Value,
};

pub(crate) fn hexdigest(
    m: &mut Machine, receiver: &Value, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    const ENTRY: &str = "SingletonClass:OpenSSL::Digest::SHA256#hexdigest";
    let Value::Class(class) = receiver else { return Ok(None) };
    if class.as_ref() != "OpenSSL::Digest::SHA256" { return Ok(None); }
    let Some(expected) = m.world.snapshot["extension_adapters"][ENTRY].as_u64() else {
        return Ok(None);
    };
    let owner = m.world.owner(receiver, &m.state)?;
    let Some((rid, _, entry)) = m.world.lookup(&owner, "hexdigest", implicit, false, false, None)?
        else { return Ok(None) };
    if entry != ENTRY || rid != expected { return Ok(None); }
    let [input] = args else { return Err(crate::exceptions::wrong_arguments(args.len(), "1")); };
    if expr::types(input) == Some(Types::OPTIONAL_BYTES) {
        return Ok(Some(Step::Refine { value: input.clone(), nil_test: true }));
    }
    if *input == Value::Nil {
        return Err(Failure::Ruby(Value::error_with_message("TypeError", Value::text("no implicit conversion of nil into String"))));
    }
    if expr::types(input) != Some(Types::BYTES) {
        return Err("OpenSSL::Digest::SHA256.hexdigest requires a proven String".into());
    }
    let digest = m.expressions.borrow_mut().apply(PureOp::Sha256Hex, vec![input.clone()], Types::BYTES);
    returning(m, digest, destination)
}

// FIPS 180-4, sections 4.2.2 and 5.3.3. The helper loads little-endian
// words from a single immutable data segment, separate from the working state.
pub(crate) fn sha256_table() -> Vec<u8> {
    const WORDS: [u32; 72] = [
        0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
        0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
        0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
        0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
        0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
        0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
        0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
        0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2,
        0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19,
    ];
    WORDS.into_iter().flat_map(u32::to_le_bytes).collect()
}
